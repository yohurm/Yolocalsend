//! Bounded bidirectional managed streams bridged through a C ABI and an
//! `AsyncRead`/`AsyncWrite` adapter for the nearby direct HTTP client.
//!
//! Native platforms (Apple Network.framework, Android managed sockets) create
//! one stream, push received bytes with `yolocalsend_nearby_stream_push`, and
//! drain outgoing bytes with `yolocalsend_nearby_stream_pop`. Each direction is
//! bounded to 64 KiB so a slow consumer applies backpressure instead of
//! buffering an unbounded file transfer.

use std::collections::{HashMap, VecDeque};
use std::io;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard};
use std::task::{Context, Poll, Waker};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use uuid::Uuid;

/// Maximum number of buffered bytes per direction.
pub(crate) const MAX_MANAGED_BUFFER_BYTES: usize = 64 * 1024;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

struct QueueState {
    inbound: VecDeque<u8>,
    outbound: VecDeque<u8>,
    read_waker: Option<Waker>,
    write_waker: Option<Waker>,
    freed: bool,
}

struct ManagedStream {
    state: Mutex<QueueState>,
    connection_started: AtomicBool,
}

impl ManagedStream {
    fn new() -> Self {
        Self {
            state: Mutex::new(QueueState {
                inbound: VecDeque::new(),
                outbound: VecDeque::new(),
                read_waker: None,
                write_waker: None,
                freed: false,
            }),
            connection_started: AtomicBool::new(false),
        }
    }

    /// Native -> Rust. Returns how many bytes were accepted; a short count
    /// means the inbound buffer is full and the caller must retry later.
    fn push(&self, data: &[u8]) -> usize {
        let mut state = lock(&self.state);
        if state.freed {
            return 0;
        }
        let available = MAX_MANAGED_BUFFER_BYTES.saturating_sub(state.inbound.len());
        let take = data.len().min(available);
        if take > 0 {
            state.inbound.extend(&data[..take]);
            if let Some(waker) = state.read_waker.take() {
                waker.wake();
            }
        }
        take
    }

    /// Rust -> native. Returns at most `max` bytes from the outbound queue.
    fn pop(&self, max: usize) -> Vec<u8> {
        if max == 0 {
            return Vec::new();
        }
        let mut state = lock(&self.state);
        if state.freed || state.outbound.is_empty() {
            return Vec::new();
        }
        let take = state.outbound.len().min(max);
        let bytes: Vec<u8> = state.outbound.drain(..take).collect();
        if let Some(waker) = state.write_waker.take() {
            waker.wake();
        }
        bytes
    }

    fn free(&self) {
        let (read_waker, write_waker) = {
            let mut state = lock(&self.state);
            state.freed = true;
            state.inbound.clear();
            state.outbound.clear();
            (state.read_waker.take(), state.write_waker.take())
        };
        if let Some(waker) = read_waker {
            waker.wake();
        }
        if let Some(waker) = write_waker {
            waker.wake();
        }
    }

    fn new_io(self: &Arc<Self>) -> Option<ManagedStreamIo> {
        // A managed stream represents exactly one connection. Core opens a
        // fresh connection for every direct HTTP request; native attaches a
        // fresh stream id for the next connection.
        if self
            .connection_started
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return None;
        }
        Some(ManagedStreamIo {
            stream: self.clone(),
        })
    }
}

struct ManagedStreams {
    streams: Mutex<HashMap<u64, Arc<ManagedStream>>>,
}

static MANAGED_STREAMS: LazyLock<ManagedStreams> = LazyLock::new(|| ManagedStreams {
    streams: Mutex::new(HashMap::new()),
});

impl ManagedStreams {
    fn create(&self) -> u64 {
        let mut streams = lock(&self.streams);
        loop {
            let id = Uuid::new_v4().as_u128() as u64;
            if id != 0 && !streams.contains_key(&id) {
                streams.insert(id, Arc::new(ManagedStream::new()));
                return id;
            }
        }
    }

    fn get(&self, id: u64) -> Option<Arc<ManagedStream>> {
        lock(&self.streams).get(&id).cloned()
    }

    fn contains(&self, id: u64) -> bool {
        lock(&self.streams).contains_key(&id)
    }

    fn push(&self, id: u64, data: &[u8]) -> usize {
        match self.get(id) {
            Some(stream) => stream.push(data),
            None => 0,
        }
    }

    fn pop(&self, id: u64, max: usize) -> Vec<u8> {
        match self.get(id) {
            Some(stream) => stream.pop(max),
            None => Vec::new(),
        }
    }

    fn free(&self, id: u64) {
        let stream = lock(&self.streams).remove(&id);
        if let Some(stream) = stream {
            stream.free();
        }
    }

    fn take_io(&self, id: u64) -> Option<ManagedStreamIo> {
        self.get(id)?.new_io()
    }

    /// Frees every live stream (used by a full runtime reset / server stop).
    /// Returns how many streams were dropped.
    fn clear(&self) -> usize {
        let streams: Vec<Arc<ManagedStream>> = {
            let mut map = lock(&self.streams);
            map.drain().map(|(_, stream)| stream).collect()
        };
        let count = streams.len();
        for stream in streams {
            stream.free();
        }
        count
    }
}

/// Async stream adapter consumed by `DirectHttpClient`.
pub(crate) struct ManagedStreamIo {
    stream: Arc<ManagedStream>,
}

impl AsyncRead for ManagedStreamIo {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let mut state = lock(&self.stream.state);
        if state.freed {
            return Poll::Ready(Ok(()));
        }
        if state.inbound.is_empty() {
            state.read_waker = Some(cx.waker().clone());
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

impl AsyncWrite for ManagedStreamIo {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let mut state = lock(&self.stream.state);
        if state.freed {
            return Poll::Ready(Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "managed stream is closed",
            )));
        }
        if buf.is_empty() {
            return Poll::Ready(Ok(0));
        }
        let available = MAX_MANAGED_BUFFER_BYTES.saturating_sub(state.outbound.len());
        if available == 0 {
            state.write_waker = Some(cx.waker().clone());
            return Poll::Pending;
        }
        let take = buf.len().min(available);
        state.outbound.extend(&buf[..take]);
        Poll::Ready(Ok(take))
    }

    fn poll_flush(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }

    fn poll_shutdown(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

pub(crate) fn create_managed_stream() -> u64 {
    MANAGED_STREAMS.create()
}

pub(crate) fn managed_stream_exists(id: u64) -> bool {
    MANAGED_STREAMS.contains(id)
}

pub(crate) fn push_managed_stream(id: u64, data: &[u8]) -> usize {
    MANAGED_STREAMS.push(id, data)
}

pub(crate) fn pop_managed_stream(id: u64, max: usize) -> Vec<u8> {
    MANAGED_STREAMS.pop(id, max)
}

pub(crate) fn free_managed_stream(id: u64) {
    MANAGED_STREAMS.free(id);
}

/// Frees all managed streams and returns how many were removed. Native callers
/// holding old ids observe short pushes and empty pops afterwards.
pub(crate) fn clear_managed_streams() -> usize {
    MANAGED_STREAMS.clear()
}

pub(crate) fn take_managed_stream_io(id: u64) -> Option<ManagedStreamIo> {
    MANAGED_STREAMS.take_io(id)
}

/// Creates a managed stream queue and returns its non-zero opaque id.
///
/// The caller must eventually release it with
/// [`yolocalsend_nearby_stream_free`]. Returns `0` only if the process cannot
/// allocate a unique id.
#[unsafe(no_mangle)]
pub extern "C" fn yolocalsend_nearby_stream_create() -> u64 {
    create_managed_stream()
}

/// Pushes native bytes into the Rust read side of a managed stream.
///
/// Returns the number of bytes accepted. A value smaller than `len` (including
/// `0`) means the 64 KiB inbound budget is full, the stream is unknown, or it
/// has already been freed; the caller retains ownership of the remaining
/// bytes and may retry after Rust drains the queue.
///
/// # Safety
///
/// `ptr` must point to at least `len` readable bytes for the duration of the
/// call. It may be null only when `len == 0`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn yolocalsend_nearby_stream_push(
    id: u64,
    ptr: *const u8,
    len: usize,
) -> usize {
    if len == 0 || ptr.is_null() {
        return 0;
    }
    // SAFETY: guaranteed by the caller contract above.
    let data = unsafe { std::slice::from_raw_parts(ptr, len) };
    push_managed_stream(id, data)
}

/// Pops bytes written by Rust from a managed stream into `buf`.
///
/// Returns the number of bytes copied (`0` when no bytes are queued, the
/// stream is unknown or freed, or `cap == 0`). The caller owns `buf`.
///
/// # Safety
///
/// `buf` must point to at least `cap` writable bytes for the duration of the
/// call. It may be null only when `cap == 0`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn yolocalsend_nearby_stream_pop(id: u64, buf: *mut u8, cap: usize) -> usize {
    if cap == 0 || buf.is_null() {
        return 0;
    }
    let bytes = pop_managed_stream(id, cap);
    if bytes.is_empty() {
        return 0;
    }
    // SAFETY: `buf` has capacity `cap >= bytes.len()` by the caller contract.
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), buf, bytes.len());
    }
    bytes.len()
}

/// Frees a managed stream, discarding queued bytes and waking any pending
/// Rust reader/writer. Unknown ids are ignored.
#[unsafe(no_mangle)]
pub extern "C" fn yolocalsend_nearby_stream_free(id: u64) {
    free_managed_stream(id);
}
