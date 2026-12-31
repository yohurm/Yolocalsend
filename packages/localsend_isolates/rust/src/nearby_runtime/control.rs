//! Byte-fed control sessions around the core nearby TLS channel.
//!
//! Native carriers (BLE GATT, Aware messages, Direct TCP, managed streams)
//! deliver and accept an ordered byte stream. Dart feeds inbound bytes through
//! `nearby_control_feed` and writes outbound bytes emitted as
//! `NearbyEngineEvent::ControlOutbound`. TLS runs inside the spawned Rust task;
//! after the handshake, framed `ControlEnvelope`s are exchanged with the core
//! sequence tracker and surfaced as JSON events.
//!
//! `aware` control sessions carry TLS bytes through the core reliable
//! `DatagramStream`: every native `nearby_control_feed` call is one complete
//! Aware message, outbound frames are emitted one message per
//! `ControlOutbound` event, and retransmission/acknowledgement timers are
//! driven by a background pump. Outbound TLS writes observe the four-frame
//! window (backpressure returns `Pending` from `poll_write`), while inbound
//! plaintext and stream-mode outbound queues are bounded.
//!
//! Stream-mode outbound bytes are tied to the protocol sequence number of the
//! control message that produced them: every chunk produced while a
//! `send_control` is in flight carries `seq = Some(seq)`, and the chunk holding
//! the message's final TLS byte carries `last = true` (a zero-byte `last`
//! boundary is emitted if that byte was already drained in an earlier chunk).
//! Dart writes the bytes to the native carrier and, once the carrier reports
//! write completion for the `last` chunk, calls `confirm_outbound_written`
//! (`nearby_control_outbound_written`), which records the receipt and emits
//! `NearbyEngineEvent::ControlOutboundWritten`. Aware frames are fragmented and
//! retransmitted inside `DatagramStream`, so they carry `seq = None,
//! last = false` and rely on the Aware carrier's own send acknowledgement.

use crate::api::nearby::NearbyEngineEvent;
use crate::nearby_runtime::{NearbyEngine, normalize_fingerprint};
use localsend::nearby::control::{ControlError, accept_control, connect_control};
use localsend::nearby::datagram::{
    DATAGRAM_HEADER_LEN, DatagramError, DatagramStream, INITIAL_MAX_FRAME, StreamEvent,
};
use localsend::nearby::wire::{AttemptId, ControlBody};
use std::collections::{BTreeSet, VecDeque};
use std::io;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard};
use std::task::{Context, Poll, Waker};
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::sync::{Notify, mpsc, oneshot};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

/// Upper bound for bytes fed by the native control carrier but not yet read by
/// the TLS task. Exceeding it closes the session instead of growing without
/// bound.
const MAX_INBOUND_BYTES: usize = 128 * 1024;
/// Upper bound for stream-mode TLS bytes waiting to be emitted as events.
const MAX_OUTBOUND_BYTES: usize = 64 * 1024;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(20);
const SEND_TIMEOUT: Duration = Duration::from_secs(5);
const COMMAND_CAPACITY: usize = 64;
/// Smallest valid Aware message: the 14 byte datagram header plus one byte.
const MIN_AWARE_FRAME: usize = DATAGRAM_HEADER_LEN + 1;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn now_mono_ms() -> u64 {
    static BASE: LazyLock<Instant> = LazyLock::new(Instant::now);
    BASE.elapsed().as_millis().min(u64::MAX as u128) as u64
}

struct FeedState {
    inbound: VecDeque<u8>,
    outbound: VecDeque<u8>,
    /// Absolute count of stream-mode outbound TLS bytes ever queued.
    outbound_total: u64,
    /// Absolute offset (exclusive) of the first byte currently in `outbound`.
    outbound_base: u64,
    /// Completion markers for control messages: `end` is the absolute offset
    /// just past the last outbound TLS byte of message `seq`.
    markers: VecDeque<OutboundMarker>,
    /// Protocol seq of the message currently being written by the control
    /// task, so intermediate chunks drained mid-send can still be tagged.
    outbound_active_seq: Option<u32>,
    /// Seqs whose `last = true` chunk has been emitted to subscribers.
    emitted_last: BTreeSet<u32>,
    datagram: Option<DatagramStream>,
    max_payload: usize,
    closed: bool,
    error: Option<&'static str>,
    forced_reason: Option<&'static str>,
    graceful: bool,
    reader_waker: Option<Waker>,
    writer_waker: Option<Waker>,
}

#[derive(Clone, Copy, Debug)]
struct OutboundMarker {
    end: u64,
    seq: u32,
}

/// One outbound chunk handed to the carrier, tagged with the control message
/// sequence it belongs to and whether it completes that message.
pub(crate) struct OutboundChunk {
    pub(crate) data: Vec<u8>,
    pub(crate) seq: Option<u32>,
    pub(crate) last: bool,
}

pub(crate) struct FeedShared {
    state: Mutex<FeedState>,
    notify: Notify,
    aware: bool,
}

fn datagram_error_code(error: DatagramError) -> &'static str {
    match error {
        DatagramError::BufferOverflow
        | DatagramError::FrameTooLarge
        | DatagramError::TooManyInFlight => "aware_overflow",
        DatagramError::Closed => "aware_stream_closed",
        DatagramError::Truncated
        | DatagramError::UnsupportedVersion
        | DatagramError::InvalidFrame => "aware_protocol_error",
    }
}

impl FeedShared {
    fn new_stream() -> Self {
        Self {
            state: Mutex::new(FeedState {
                inbound: VecDeque::new(),
                outbound: VecDeque::new(),
                outbound_total: 0,
                outbound_base: 0,
                markers: VecDeque::new(),
                outbound_active_seq: None,
                emitted_last: BTreeSet::new(),
                datagram: None,
                max_payload: 0,
                closed: false,
                error: None,
                forced_reason: None,
                graceful: false,
                reader_waker: None,
                writer_waker: None,
            }),
            notify: Notify::new(),
            aware: false,
        }
    }

    fn new_aware(local_stream_id: u64, effective_frame: usize, now_ms: u64) -> Self {
        let max_payload = effective_frame.saturating_sub(DATAGRAM_HEADER_LEN);
        let datagram =
            DatagramStream::with_peer_limit(local_stream_id, Some(effective_frame), now_ms);
        Self {
            state: Mutex::new(FeedState {
                inbound: VecDeque::new(),
                outbound: VecDeque::new(),
                outbound_total: 0,
                outbound_base: 0,
                markers: VecDeque::new(),
                outbound_active_seq: None,
                emitted_last: BTreeSet::new(),
                datagram: Some(datagram),
                max_payload,
                closed: false,
                error: None,
                forced_reason: None,
                graceful: false,
                reader_waker: None,
                writer_waker: None,
            }),
            notify: Notify::new(),
            aware: true,
        }
    }

    fn wake_reader(state: &mut FeedState) {
        if let Some(waker) = state.reader_waker.take() {
            waker.wake();
        }
    }

    fn wake_writer(state: &mut FeedState) {
        if let Some(waker) = state.writer_waker.take() {
            waker.wake();
        }
    }

    fn push(&self, data: &[u8]) -> Result<(), String> {
        let result = {
            let mut state = lock(&self.state);
            if state.closed || state.error.is_some() {
                return Err(state
                    .forced_reason
                    .or(state.error)
                    .unwrap_or("control_closed")
                    .to_string());
            }
            if state.datagram.is_none() {
                if state.inbound.len().saturating_add(data.len()) > MAX_INBOUND_BYTES {
                    state.error = Some("inbound_overflow");
                    state.inbound.clear();
                    Self::wake_reader(&mut state);
                    Self::wake_writer(&mut state);
                    Err("inbound_overflow".to_string())
                } else {
                    state.inbound.extend(data);
                    Self::wake_reader(&mut state);
                    Ok(())
                }
            } else {
                // Every Aware feed call is exactly one complete native message.
                let now = now_mono_ms();
                let result = {
                    let datagram = state.datagram.as_mut().expect("aware state has datagram");
                    datagram.handle_incoming(data, now)
                };
                match result {
                    Ok(events) => {
                        let mut overflow = false;
                        for event in events {
                            match event {
                                StreamEvent::Data(bytes) => {
                                    if state.inbound.len().saturating_add(bytes.len())
                                        > MAX_INBOUND_BYTES
                                    {
                                        overflow = true;
                                        break;
                                    }
                                    state.inbound.extend(bytes);
                                }
                                StreamEvent::Closed => {
                                    state.closed = true;
                                }
                            }
                        }
                        if overflow {
                            state.error = Some("backpressure");
                            state.inbound.clear();
                            if let Some(datagram) = state.datagram.as_mut() {
                                datagram.close();
                            }
                            Self::wake_reader(&mut state);
                            Self::wake_writer(&mut state);
                            Err("backpressure".to_string())
                        } else {
                            // Incoming ACKs can free the outbound window.
                            Self::wake_reader(&mut state);
                            Self::wake_writer(&mut state);
                            Ok(())
                        }
                    }
                    Err(error) => {
                        let code = datagram_error_code(error);
                        state.error = Some(code);
                        state.inbound.clear();
                        Self::wake_reader(&mut state);
                        Self::wake_writer(&mut state);
                        Err(code.to_string())
                    }
                }
            }
        };
        self.notify.notify_one();
        result
    }

    pub(crate) fn close(&self) {
        let mut state = lock(&self.state);
        state.closed = true;
        Self::wake_reader(&mut state);
        Self::wake_writer(&mut state);
        drop(state);
        self.notify.notify_one();
    }

    pub(crate) fn set_forced_close(&self, reason: &'static str) {
        let mut state = lock(&self.state);
        state.forced_reason = Some(reason);
        if state.error.is_none() {
            state.error = Some(reason);
        }
        state.closed = true;
        state.inbound.clear();
        Self::wake_reader(&mut state);
        Self::wake_writer(&mut state);
        drop(state);
        self.notify.notify_one();
    }

    fn failure_reason(&self) -> Option<&'static str> {
        let state = lock(&self.state);
        state.forced_reason.or(state.error)
    }

    fn is_closed(&self) -> bool {
        let state = lock(&self.state);
        state.closed || state.error.is_some() || state.forced_reason.is_some()
    }

    fn closed_reason(&self) -> String {
        if let Some(reason) = self.failure_reason() {
            return reason.to_string();
        }
        if self.aware {
            "aware_stream_closed".to_string()
        } else {
            "peer_closed".to_string()
        }
    }

    fn begin_outbound_message(&self, seq: u32) {
        let mut state = lock(&self.state);
        state.outbound_active_seq = Some(seq);
        drop(state);
        self.notify.notify_one();
    }

    /// Marks `seq` as completely handed to the TLS writer. The marker ends at
    /// the current outbound byte offset, so the pump emits the remaining bytes
    /// (or a zero-byte boundary if they were already drained) with `last=true`.
    fn finish_outbound_message(&self, seq: u32) {
        let mut state = lock(&self.state);
        let end = state.outbound_total;
        state.markers.push_back(OutboundMarker { end, seq });
        if state.outbound_active_seq == Some(seq) {
            state.outbound_active_seq = None;
        }
        drop(state);
        self.notify.notify_one();
    }

    fn abort_outbound_message(&self) {
        let mut state = lock(&self.state);
        state.outbound_active_seq = None;
        drop(state);
    }

    pub(crate) fn has_emitted_last(&self, seq: u32) -> bool {
        lock(&self.state).emitted_last.contains(&seq)
    }

    fn take_outbound(&self) -> Option<OutboundChunk> {
        let mut state = lock(&self.state);
        let base = state.outbound_base;
        // A message can finish after its last byte was already drained as an
        // intermediate chunk (pump ran mid-send): emit an ordered zero-byte
        // boundary carrying `seq` and `last = true`.
        if let Some(marker) = state.markers.front().copied() {
            if marker.end <= base {
                state.markers.pop_front();
                state.emitted_last.insert(marker.seq);
                return Some(OutboundChunk {
                    data: Vec::new(),
                    seq: Some(marker.seq),
                    last: true,
                });
            }
        }
        if state.outbound.is_empty() {
            return None;
        }
        let total = state.outbound_total;
        let mut seq = state.outbound_active_seq;
        let mut last = false;
        let mut end_target = total;
        if let Some(marker) = state.markers.front().copied() {
            if marker.end <= total {
                state.markers.pop_front();
                end_target = marker.end;
                seq = Some(marker.seq);
                last = true;
            }
        }
        let take = ((end_target.saturating_sub(base)) as usize).min(state.outbound.len());
        if take == 0 {
            return None;
        }
        let bytes: Vec<u8> = state.outbound.drain(..take).collect();
        state.outbound_base += take as u64;
        if last {
            if let Some(seq_value) = seq {
                state.emitted_last.insert(seq_value);
            }
        }
        Self::wake_writer(&mut state);
        Some(OutboundChunk {
            data: bytes,
            seq,
            last,
        })
    }

    fn poll_aware_outgoing(&self, now_ms: u64) -> Vec<Vec<u8>> {
        let mut state = lock(&self.state);
        let mut frames = Vec::new();
        let mut exhausted = false;
        if let Some(datagram) = state.datagram.as_mut() {
            for _ in 0..32 {
                match datagram.poll_outgoing(now_ms) {
                    Some(frame) => frames.push(frame),
                    None => break,
                }
            }
            if datagram.is_closed()
                && !state.closed
                && state.error.is_none()
                && state.forced_reason.is_none()
                && !state.graceful
            {
                exhausted = true;
            }
        }
        if exhausted {
            state.error = Some("aware_stream_closed");
            state.inbound.clear();
            Self::wake_reader(&mut state);
            Self::wake_writer(&mut state);
        }
        frames
    }

    fn aware_next_deadline(&self) -> Option<u64> {
        let state = lock(&self.state);
        if state.closed || state.error.is_some() || state.forced_reason.is_some() || state.graceful
        {
            return None;
        }
        state.datagram.as_ref()?.next_deadline_ms()
    }

    fn take_aware_close_frame(&self, now_ms: u64) -> Option<Vec<u8>> {
        let mut state = lock(&self.state);
        if state.forced_reason.is_some() || state.error.is_some() {
            return None;
        }
        let needs_close = state
            .datagram
            .as_ref()
            .is_some_and(|datagram| !datagram.is_closed());
        if needs_close {
            state.graceful = true;
        }
        let graceful = state.graceful;
        let datagram = state.datagram.as_mut()?;
        if needs_close {
            datagram.close();
        }
        if graceful {
            datagram.poll_outgoing(now_ms)
        } else {
            None
        }
    }

    async fn notified(&self) {
        self.notify.notified().await;
    }
}

struct ByteFeedIo {
    shared: Arc<FeedShared>,
    engine: Arc<NearbyEngine>,
    generation: u64,
    outbound_open: Arc<AtomicBool>,
}

impl AsyncRead for ByteFeedIo {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let mut state = lock(&self.shared.state);
        if let Some(error) = state.error {
            return Poll::Ready(Err(io::Error::new(io::ErrorKind::BrokenPipe, error)));
        }
        if state.inbound.is_empty() {
            if state.closed {
                return Poll::Ready(Ok(()));
            }
            state.reader_waker = Some(cx.waker().clone());
            return Poll::Pending;
        }
        let take = state.inbound.len().min(buf.remaining());
        if take == 0 {
            return Poll::Ready(Ok(()));
        }
        let bytes: Vec<u8> = state.inbound.drain(..take).collect();
        drop(state);
        buf.put_slice(&bytes);
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for ByteFeedIo {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        if !self.outbound_open.load(Ordering::SeqCst) || self.engine.generation() != self.generation
        {
            return Poll::Ready(Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "control session closed",
            )));
        }
        if buf.is_empty() {
            return Poll::Ready(Ok(0));
        }
        let result = {
            let mut state = lock(&self.shared.state);
            if let Some(reason) = state.forced_reason.or(state.error) {
                return Poll::Ready(Err(io::Error::new(io::ErrorKind::BrokenPipe, reason)));
            }
            if state.closed {
                return Poll::Ready(Err(io::Error::new(
                    io::ErrorKind::BrokenPipe,
                    "control session closed",
                )));
            }
            if state.datagram.is_some() {
                let max_payload = state.max_payload;
                if max_payload == 0 {
                    state.error = Some("aware_overflow");
                    return Poll::Ready(Err(io::Error::new(
                        io::ErrorKind::BrokenPipe,
                        "aware_overflow",
                    )));
                }
                let mut accepted = 0usize;
                let mut failed: Option<&'static str> = None;
                {
                    let datagram = state.datagram.as_mut().expect("aware state has datagram");
                    if datagram.is_closed() {
                        failed = Some("aware_stream_closed");
                    } else {
                        while accepted < buf.len() {
                            let end = (accepted + max_payload).min(buf.len());
                            match datagram.queue_data(&buf[accepted..end]) {
                                Ok(()) => accepted = end,
                                Err(DatagramError::TooManyInFlight) => break,
                                Err(error) => {
                                    failed = Some(match error {
                                        DatagramError::TooManyInFlight => "backpressure",
                                        other => datagram_error_code(other),
                                    });
                                    break;
                                }
                            }
                        }
                    }
                }
                if let Some(code) = failed {
                    state.error = Some(code);
                    FeedShared::wake_reader(&mut state);
                    FeedShared::wake_writer(&mut state);
                    return Poll::Ready(Err(io::Error::new(io::ErrorKind::BrokenPipe, code)));
                }
                if accepted == 0 {
                    state.writer_waker = Some(cx.waker().clone());
                    return Poll::Pending;
                }
                accepted
            } else {
                if state.outbound.len() >= MAX_OUTBOUND_BYTES {
                    state.writer_waker = Some(cx.waker().clone());
                    return Poll::Pending;
                }
                let available = MAX_OUTBOUND_BYTES - state.outbound.len();
                let take = buf.len().min(available);
                state.outbound.extend(&buf[..take]);
                state.outbound_total += take as u64;
                take
            }
        };
        self.shared.notify.notify_one();
        Poll::Ready(Ok(result))
    }

    fn poll_flush(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }

    fn poll_shutdown(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

enum ControlCommand {
    Send {
        message_json: String,
        reply: oneshot::Sender<Result<u32, String>>,
    },
}

pub(crate) struct ControlHandle {
    generation: u64,
    pub(crate) cancel: CancellationToken,
    pub(crate) feed: Arc<FeedShared>,
    commands: mpsc::Sender<ControlCommand>,
    handshaked: Arc<AtomicBool>,
}

pub(crate) fn create_control(
    engine: &Arc<NearbyEngine>,
    role: &str,
    kind: &str,
    expected_fingerprint: Option<String>,
    tls_client: bool,
    max_message_size: Option<u16>,
) -> Result<String, String> {
    validate_role(role)?;
    validate_kind(kind)?;
    let expected = expected_fingerprint
        .map(|value| normalize_fingerprint(&value))
        .transpose()?;

    let _lifecycle = engine.lifecycle_guard();
    let identity = engine.identity()?;
    let generation = engine.generation();
    let runtime =
        tokio::runtime::Handle::try_current().map_err(|_| "no_tokio_runtime".to_string())?;
    let control_id = format!("c-{}", Uuid::new_v4().simple());

    let aware = kind.trim().eq_ignore_ascii_case("aware");
    let now = now_mono_ms();
    let feed = if aware {
        let system_limit = match max_message_size {
            Some(limit) if (limit as usize) < MIN_AWARE_FRAME => {
                return Err("invalid_max_message_size".to_string());
            }
            Some(limit) => usize::from(limit),
            None => INITIAL_MAX_FRAME,
        };
        // Keep the conservative 64 byte initial total frame size; a smaller
        // system message limit is honored directly.
        let effective_frame = system_limit.min(INITIAL_MAX_FRAME);
        let mut stream_id = Uuid::new_v4().as_u128() as u64;
        while stream_id == 0 {
            stream_id = Uuid::new_v4().as_u128() as u64;
        }
        Arc::new(FeedShared::new_aware(stream_id, effective_frame, now))
    } else {
        Arc::new(FeedShared::new_stream())
    };
    let outbound_open = Arc::new(AtomicBool::new(true));
    let io = ByteFeedIo {
        shared: feed.clone(),
        engine: engine.clone(),
        generation,
        outbound_open: outbound_open.clone(),
    };
    let (commands, command_rx) = mpsc::channel(COMMAND_CAPACITY);
    let cancel = CancellationToken::new();
    let handshaked = Arc::new(AtomicBool::new(false));

    lock(&engine.controls).insert(
        control_id.clone(),
        ControlHandle {
            generation,
            cancel: cancel.clone(),
            feed: feed.clone(),
            commands,
            handshaked: handshaked.clone(),
        },
    );

    runtime.spawn(run_control(ControlTask {
        engine: engine.clone(),
        control_id: control_id.clone(),
        generation,
        identity,
        expected_fingerprint: expected,
        tls_client,
        io,
        feed: feed.clone(),
        outbound_open,
        command_rx,
        cancel: cancel.clone(),
        handshaked,
    }));
    runtime.spawn(run_control_pump(
        engine.clone(),
        control_id.clone(),
        generation,
        feed,
        cancel,
    ));
    Ok(control_id)
}

struct ControlTask {
    engine: Arc<NearbyEngine>,
    control_id: String,
    generation: u64,
    identity: crate::nearby_runtime::Identity,
    expected_fingerprint: Option<String>,
    tls_client: bool,
    io: ByteFeedIo,
    feed: Arc<FeedShared>,
    outbound_open: Arc<AtomicBool>,
    command_rx: mpsc::Receiver<ControlCommand>,
    cancel: CancellationToken,
    handshaked: Arc<AtomicBool>,
}

async fn run_control_pump(
    engine: Arc<NearbyEngine>,
    control_id: String,
    generation: u64,
    feed: Arc<FeedShared>,
    cancel: CancellationToken,
) {
    loop {
        if cancel.is_cancelled()
            || engine.generation() != generation
            || feed.failure_reason().is_some()
            || feed.is_closed()
        {
            break;
        }
        if feed.aware {
            let frames = feed.poll_aware_outgoing(now_mono_ms());
            for frame in frames {
                if cancel.is_cancelled() || engine.generation() != generation {
                    break;
                }
                engine.emit(NearbyEngineEvent::ControlOutbound {
                    control_id: control_id.clone(),
                    data: frame,
                    seq: None,
                    last: false,
                });
            }
            if feed.failure_reason().is_some() || feed.is_closed() {
                break;
            }
            let deadline = feed.aware_next_deadline();
            let sleep = async move {
                match deadline {
                    Some(deadline_ms) => {
                        let now = now_mono_ms();
                        let wait_ms = deadline_ms.saturating_sub(now).max(1);
                        tokio::time::sleep(Duration::from_millis(wait_ms)).await;
                    }
                    None => std::future::pending::<()>().await,
                }
            };
            tokio::select! {
                _ = cancel.cancelled() => break,
                _ = feed.notified() => {}
                _ = sleep => {}
            }
        } else {
            while let Some(chunk) = feed.take_outbound() {
                engine.emit(NearbyEngineEvent::ControlOutbound {
                    control_id: control_id.clone(),
                    data: chunk.data,
                    seq: chunk.seq,
                    last: chunk.last,
                });
            }
            if feed.failure_reason().is_some() || feed.is_closed() {
                break;
            }
            tokio::select! {
                _ = cancel.cancelled() => break,
                _ = feed.notified() => {}
            }
        }
    }
}

async fn run_control(task: ControlTask) {
    let ControlTask {
        engine,
        control_id,
        generation,
        identity,
        expected_fingerprint,
        tls_client,
        io,
        feed,
        outbound_open,
        mut command_rx,
        cancel,
        handshaked,
    } = task;

    let handshake_result = if tls_client {
        connect_control(
            io,
            &identity.cert,
            &identity.private_key,
            expected_fingerprint.clone(),
            HANDSHAKE_TIMEOUT,
        )
        .await
    } else {
        accept_control(io, &identity.cert, &identity.private_key, HANDSHAKE_TIMEOUT).await
    };

    let mut channel = match handshake_result {
        Ok(channel) => channel,
        Err(error) => {
            let reason = feed
                .failure_reason()
                .map(str::to_string)
                .unwrap_or_else(|| control_error_code(&error).to_string());
            finish_control(
                &engine,
                &control_id,
                generation,
                &feed,
                &outbound_open,
                &handshaked,
                reason,
            );
            return;
        }
    };

    let peer_fingerprint = channel.peer_fingerprint();
    if !tls_client
        && expected_fingerprint
            .as_deref()
            .is_some_and(|expected| !peer_fingerprint.eq_ignore_ascii_case(expected))
    {
        finish_control(
            &engine,
            &control_id,
            generation,
            &feed,
            &outbound_open,
            &handshaked,
            "fingerprint_mismatch".to_string(),
        );
        return;
    }

    handshaked.store(true, Ordering::SeqCst);
    engine.emit(NearbyEngineEvent::ControlHandshake {
        control_id: control_id.clone(),
        peer_fingerprint,
    });

    let reason = loop {
        tokio::select! {
            biased;
            _ = cancel.cancelled() => break feed
                .failure_reason()
                .map(str::to_string)
                .unwrap_or_else(|| "closed".to_string()),
            command = command_rx.recv() => {
                match command {
                    Some(ControlCommand::Send { message_json, reply }) => {
                        match parse_control_message(&message_json) {
                            Ok((body, attempt_id, path_epoch)) => {
                                // Reserve the protocol seq the frame is about to
                                // use so outbound byte chunks can be tagged with
                                // it (stream carriers only; Aware frames are
                                // fragmented/retransmitted in DatagramStream).
                                let seq = channel.next_send_seq();
                                let tracked = !feed.aware;
                                if tracked {
                                    feed.begin_outbound_message(seq);
                                }
                                match channel.send(body, attempt_id, path_epoch).await {
                                    Ok(envelope) => {
                                        match tokio::io::AsyncWriteExt::flush(&mut channel).await {
                                            Ok(()) => {
                                                if tracked {
                                                    feed.finish_outbound_message(envelope.seq);
                                                }
                                                let _ = reply.send(Ok(envelope.seq));
                                            }
                                            Err(error) => {
                                                if tracked {
                                                    feed.abort_outbound_message();
                                                }
                                                let code = feed
                                                    .failure_reason()
                                                    .map(str::to_string)
                                                    .unwrap_or_else(|| io_error_code(&error).to_string());
                                                let _ = reply.send(Err(code.clone()));
                                                break code;
                                            }
                                        }
                                    }
                                    Err(error) => {
                                        if tracked {
                                            feed.abort_outbound_message();
                                        }
                                        let code = feed
                                            .failure_reason()
                                            .map(str::to_string)
                                            .unwrap_or_else(|| control_error_code(&error).to_string());
                                        let _ = reply.send(Err(code.clone()));
                                        break code;
                                    }
                                }
                            }
                            Err(code) => {
                                let _ = reply.send(Err(code));
                            }
                        }
                    }
                    None => break feed
                        .failure_reason()
                        .map(str::to_string)
                        .unwrap_or_else(|| "closed".to_string()),
                }
            }
            incoming = channel.recv() => {
                match incoming {
                    Ok(Some(envelope)) => match serde_json::to_string(&envelope) {
                        Ok(envelope_json) => {
                            engine.emit(NearbyEngineEvent::ControlMessage {
                                control_id: control_id.clone(),
                                envelope_json,
                            });
                        }
                        Err(_) => break "protocol_error".to_string(),
                    },
                    Ok(None) => {
                        break feed.closed_reason();
                    }
                    Err(error) => {
                        break feed
                            .failure_reason()
                            .map(str::to_string)
                            .unwrap_or_else(|| control_error_code(&error).to_string());
                    }
                }
            }
        }
    };

    drop(channel);
    finish_control(
        &engine,
        &control_id,
        generation,
        &feed,
        &outbound_open,
        &handshaked,
        reason,
    );
}

fn finish_control(
    engine: &Arc<NearbyEngine>,
    control_id: &str,
    generation: u64,
    feed: &FeedShared,
    outbound_open: &AtomicBool,
    handshaked: &AtomicBool,
    reason: String,
) {
    if feed.aware
        && let Some(frame) = feed.take_aware_close_frame(now_mono_ms())
    {
        engine.emit(NearbyEngineEvent::ControlOutbound {
            control_id: control_id.to_string(),
            data: frame,
            seq: None,
            last: false,
        });
    }
    {
        let mut controls = lock(&engine.controls);
        if controls
            .get(control_id)
            .is_some_and(|handle| handle.generation == generation)
        {
            controls.remove(control_id);
        }
    }
    feed.close();
    outbound_open.store(false, Ordering::SeqCst);
    handshaked.store(false, Ordering::SeqCst);
    engine.emit(NearbyEngineEvent::ControlClosed {
        control_id: control_id.to_string(),
        reason,
    });
}

pub(crate) fn feed_control(
    engine: &Arc<NearbyEngine>,
    control_id: &str,
    data: &[u8],
) -> Result<(), String> {
    let feed = {
        let controls = lock(&engine.controls);
        controls
            .get(control_id)
            .map(|handle| handle.feed.clone())
            .ok_or_else(|| "unknown_control".to_string())?
    };
    feed.push(data)
}

pub(crate) async fn send_control(
    engine: &Arc<NearbyEngine>,
    control_id: &str,
    message_json: String,
) -> Result<u32, String> {
    let (commands, handshaked, cancel) = {
        let controls = lock(&engine.controls);
        let handle = controls
            .get(control_id)
            .ok_or_else(|| "unknown_control".to_string())?;
        (
            handle.commands.clone(),
            handle.handshaked.clone(),
            handle.cancel.clone(),
        )
    };
    if cancel.is_cancelled() {
        return Err("control_closed".to_string());
    }
    if !handshaked.load(Ordering::SeqCst) {
        return Err("handshake_incomplete".to_string());
    }
    let (reply_tx, reply_rx) = oneshot::channel();
    commands
        .send(ControlCommand::Send {
            message_json,
            reply: reply_tx,
        })
        .await
        .map_err(|_| "control_closed".to_string())?;
    match tokio::time::timeout(SEND_TIMEOUT, reply_rx).await {
        Ok(Ok(result)) => result,
        Ok(Err(_)) => Err("control_closed".to_string()),
        Err(_) => Err("control_send_timeout".to_string()),
    }
}

/// Records that Dart's carrier finished writing the final fragment of control
/// message `seq` and emits `ControlOutboundWritten`. Idempotent per seq.
pub(crate) fn confirm_outbound_written(
    engine: &Arc<NearbyEngine>,
    control_id: &str,
    seq: u32,
) -> Result<(), String> {
    engine.confirm_outbound_written(control_id, seq)
}

pub(crate) fn close_control(engine: &Arc<NearbyEngine>, control_id: &str) -> Result<(), String> {
    let handle = lock(&engine.controls).remove(control_id);
    if let Some(handle) = handle {
        handle.cancel.cancel();
        handle.feed.close();
    }
    Ok(())
}

fn validate_role(role: &str) -> Result<(), String> {
    match role.trim().to_ascii_lowercase().as_str() {
        "sender" | "receiver" => Ok(()),
        _ => Err("invalid_role".to_string()),
    }
}

fn validate_kind(kind: &str) -> Result<(), String> {
    match kind.trim().to_ascii_lowercase().as_str() {
        "gatt" | "aware" | "directcontrol" | "direct_control" | "managed" | "hotspot" => Ok(()),
        _ => Err("invalid_stream_kind".to_string()),
    }
}

fn parse_control_message(message_json: &str) -> Result<(ControlBody, String, u32), String> {
    let value: serde_json::Value =
        serde_json::from_str(message_json).map_err(|_| "invalid_message_json".to_string())?;
    let object = value
        .as_object()
        .ok_or_else(|| "invalid_message".to_string())?;
    if object
        .get("v")
        .is_some_and(|version| version.as_u64() != Some(1))
    {
        return Err("unsupported_version".to_string());
    }
    let attempt_id = object
        .get("attemptId")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "invalid_message".to_string())?
        .to_string();
    AttemptId::from_base64url(&attempt_id).map_err(|_| "invalid_attempt_id".to_string())?;
    let path_epoch_value = object
        .get("pathEpoch")
        .and_then(serde_json::Value::as_u64)
        .ok_or_else(|| "invalid_message".to_string())?;
    let path_epoch = u32::try_from(path_epoch_value).map_err(|_| "invalid_message".to_string())?;

    let mut body_object = object.clone();
    body_object.remove("attemptId");
    body_object.remove("pathEpoch");
    body_object.remove("v");
    body_object.remove("seq");
    let body: ControlBody = serde_json::from_value(serde_json::Value::Object(body_object))
        .map_err(|_| "invalid_message".to_string())?;
    Ok((body, attempt_id, path_epoch))
}

fn control_error_code(error: &ControlError) -> &'static str {
    match error {
        ControlError::Config(_) => "identity_error",
        ControlError::Tls(_) | ControlError::Handshake(_) => "handshake_failed",
        ControlError::HandshakeTimeout => "handshake_timeout",
        ControlError::FingerprintMismatch { .. } => "fingerprint_mismatch",
        ControlError::MissingPeerCertificate => "missing_client_certificate",
        ControlError::UnsupportedProtocol | ControlError::AlpnMismatch => "tls_policy_mismatch",
        ControlError::SequenceConflict { .. } => "sequence_conflict",
        ControlError::Wire(error) => match error {
            localsend::nearby::wire::WireError::FrameTooLarge => "frame_too_large",
            _ => "protocol_error",
        },
        ControlError::Io(error) => io_error_code(error),
        ControlError::Closed => "closed",
    }
}

fn io_error_code(error: &io::Error) -> &'static str {
    match error.kind() {
        io::ErrorKind::UnexpectedEof
        | io::ErrorKind::BrokenPipe
        | io::ErrorKind::ConnectionReset
        | io::ErrorKind::ConnectionAborted
        | io::ErrorKind::NotConnected => "connection_closed",
        _ => "io_error",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicBool;

    #[test]
    fn aware_retransmission_exhaustion_closes_with_stable_reason() {
        let feed = FeedShared::new_aware(7, 40, 0);
        {
            let mut state = lock(&feed.state);
            state
                .datagram
                .as_mut()
                .unwrap()
                .queue_data(b"payload")
                .unwrap();
        }
        assert_eq!(feed.poll_aware_outgoing(0).len(), 1);
        assert_eq!(feed.failure_reason(), None);
        assert_eq!(feed.poll_aware_outgoing(500).len(), 1);
        assert_eq!(feed.poll_aware_outgoing(1500).len(), 1);
        assert_eq!(feed.poll_aware_outgoing(3500).len(), 1);
        assert!(feed.poll_aware_outgoing(7500).is_empty());
        assert_eq!(feed.failure_reason(), Some("aware_stream_closed"));
        assert!(feed.is_closed());
    }

    #[test]
    fn aware_oversized_protocol_and_inbound_backpressure_errors() {
        let feed = FeedShared::new_aware(7, 40, 0);
        assert_eq!(feed.push(&[]).unwrap_err(), "aware_protocol_error");
        assert_eq!(feed.failure_reason(), Some("aware_protocol_error"));

        let feed = FeedShared::new_aware(7, 40, 0);
        let mut bad_version = vec![0u8; 40];
        bad_version[1] = 2;
        assert_eq!(feed.push(&bad_version).unwrap_err(), "aware_protocol_error");

        let feed = FeedShared::new_aware(7, 40, 0);
        let mut oversized = vec![0u8; 41];
        oversized[0] = 1;
        oversized[1] = 1;
        assert_eq!(feed.push(&oversized).unwrap_err(), "aware_overflow");

        let feed = FeedShared::new_aware(7, 40, 0);
        let payload = vec![0x5Au8; 26];
        let mut exceeded = None;
        for seq in 0..6000u32 {
            let mut frame = vec![1u8, 1u8];
            frame.extend_from_slice(&9u64.to_be_bytes());
            frame.extend_from_slice(&seq.to_be_bytes());
            frame.extend_from_slice(&payload);
            if let Err(error) = feed.push(&frame) {
                exceeded = Some(error);
                break;
            }
        }
        assert_eq!(exceeded.as_deref(), Some("backpressure"));

        let feed = FeedShared::new_aware(7, 40, 0);
        let mut close_frame = vec![3u8, 1u8];
        close_frame.extend_from_slice(&9u64.to_be_bytes());
        close_frame.extend_from_slice(&0u32.to_be_bytes());
        feed.push(&close_frame).expect("close frame");
        assert_eq!(feed.closed_reason(), "aware_stream_closed");
    }

    #[test]
    fn aware_outbound_window_applies_backpressure_and_resumes_on_ack() {
        let engine = Arc::new(NearbyEngine::new());
        let feed = Arc::new(FeedShared::new_aware(7, 40, 0));
        let outbound_open = Arc::new(AtomicBool::new(true));
        let mut io = ByteFeedIo {
            shared: feed.clone(),
            engine,
            generation: 0,
            outbound_open,
        };
        let mut cx = Context::from_waker(Waker::noop());
        let payload = vec![0xABu8; 200];
        let first = Pin::new(&mut io).poll_write(&mut cx, &payload);
        let Poll::Ready(Ok(accepted)) = first else {
            panic!("expected ready write, got {first:?}");
        };
        assert_eq!(accepted, 26 * 4, "window holds four frames");
        let second = Pin::new(&mut io).poll_write(&mut cx, &payload[accepted..]);
        assert!(matches!(second, Poll::Pending), "full window must pend");

        let frames = feed.poll_aware_outgoing(0);
        assert_eq!(frames.len(), 4);
        assert!(frames.iter().all(|frame| frame.len() <= 40));
        let mut receiver = DatagramStream::new(99, 0);
        for frame in &frames {
            receiver
                .handle_incoming(frame, 0)
                .expect("receiver handles frame");
        }
        let mut ack_frames = Vec::new();
        while let Some(frame) = receiver.poll_outgoing(0) {
            ack_frames.push(frame);
        }
        assert_eq!(ack_frames.len(), 1);
        for ack in &ack_frames {
            feed.push(ack).expect("deliver ack");
        }
        let resumed = Pin::new(&mut io).poll_write(&mut cx, &payload[accepted..]);
        let Poll::Ready(Ok(accepted_more)) = resumed else {
            panic!("expected resumed write");
        };
        assert!(accepted_more > 0);
    }

    #[test]
    fn stream_outbound_queue_is_bounded() {
        let engine = Arc::new(NearbyEngine::new());
        let feed = Arc::new(FeedShared::new_stream());
        let outbound_open = Arc::new(AtomicBool::new(true));
        let mut io = ByteFeedIo {
            shared: feed.clone(),
            engine,
            generation: 0,
            outbound_open,
        };
        let mut cx = Context::from_waker(Waker::noop());
        let big = vec![1u8; MAX_OUTBOUND_BYTES + 100];
        let Poll::Ready(Ok(accepted)) = Pin::new(&mut io).poll_write(&mut cx, &big) else {
            panic!("expected first write");
        };
        assert_eq!(accepted, MAX_OUTBOUND_BYTES);
        assert!(matches!(
            Pin::new(&mut io).poll_write(&mut cx, &big[accepted..]),
            Poll::Pending
        ));
        let drained = feed.take_outbound().expect("queued outbound");
        assert_eq!(drained.data.len(), MAX_OUTBOUND_BYTES);
        let Poll::Ready(Ok(accepted_more)) =
            Pin::new(&mut io).poll_write(&mut cx, &big[accepted..])
        else {
            panic!("expected resumed write");
        };
        assert_eq!(accepted_more, 100);
    }
}
