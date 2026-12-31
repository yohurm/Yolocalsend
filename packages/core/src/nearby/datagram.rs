//! Reliable framed byte stream over unordered, lossy Wi-Fi Aware messages.
//!
//! Every fragment carries a 14 byte header: type (1), format version (1),
//! random stream id (8) and sequence number (4), all multi-byte fields in
//! network byte order. Each direction uses independent sequence numbers from
//! zero. At most [`MAX_IN_FLIGHT`] fragments may be unacknowledged, the
//! timeout starts at [`RETRANSMIT_BASE_MS`] and doubles per retransmission,
//! and a fragment is retransmitted at most [`MAX_RETRANSMITS`] times.

use std::collections::{BTreeMap, VecDeque};

pub const DATAGRAM_HEADER_LEN: usize = 14;
pub const DATAGRAM_VERSION: u8 = 1;
pub const KIND_DATA: u8 = 1;
pub const KIND_ACK: u8 = 2;
pub const KIND_CLOSE: u8 = 3;
pub const INITIAL_MAX_FRAME: usize = 64;
pub const MAX_IN_FLIGHT: usize = 4;
pub const MAX_REASSEMBLY_BYTES: usize = 65536;
pub const RETRANSMIT_BASE_MS: u64 = 500;
pub const MAX_RETRANSMITS: u32 = 3;

/// Largest total frame size the protocol can negotiate (the Aware
/// `maxMessageSize` ceiling is a `u16`).
pub const MAX_FRAME_BYTES: usize = 65535;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StreamEvent {
    Data(Vec<u8>),
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum DatagramError {
    #[error("datagram frame is truncated")]
    Truncated,
    #[error("unsupported datagram version")]
    UnsupportedVersion,
    #[error("datagram frame exceeds the negotiated frame limit")]
    FrameTooLarge,
    #[error("invalid datagram frame")]
    InvalidFrame,
    #[error("too many unacknowledged datagrams in flight")]
    TooManyInFlight,
    #[error("datagram reassembly buffer overflow")]
    BufferOverflow,
    #[error("datagram stream is closed")]
    Closed,
}

struct OutgoingFrame {
    seq: u32,
    payload: Vec<u8>,
    sent_at_ms: Option<u64>,
    retransmits: u32,
    rto_ms: u64,
}

pub struct DatagramStream {
    local_stream_id: u64,
    peer_stream_id: Option<u64>,
    peer_max_frame: Option<usize>,
    next_seq: u32,
    expected_recv_seq: u32,
    in_flight: VecDeque<OutgoingFrame>,
    reassembly: BTreeMap<u32, Vec<u8>>,
    reassembly_bytes: usize,
    ack_pending: bool,
    close_pending: bool,
    closed: bool,
}

impl DatagramStream {
    pub fn new(local_stream_id: u64, now_ms: u64) -> Self {
        Self::with_peer_limit(local_stream_id, None, now_ms)
    }

    pub fn with_peer_limit(
        local_stream_id: u64,
        peer_max_frame: Option<usize>,
        now_ms: u64,
    ) -> Self {
        // Timers are driven exclusively by the caller supplied monotonic clock.
        let _ = now_ms;
        let mut stream = Self {
            local_stream_id,
            peer_stream_id: None,
            peer_max_frame: None,
            next_seq: 0,
            expected_recv_seq: 0,
            in_flight: VecDeque::new(),
            reassembly: BTreeMap::new(),
            reassembly_bytes: 0,
            ack_pending: false,
            close_pending: false,
            closed: false,
        };
        stream.set_peer_limit(peer_max_frame);
        stream
    }

    /// Sets the peer's advertised maximum total frame size. The effective
    /// frame size is the smaller of the local and peer limits; a missing peer
    /// limit keeps the initial conservative 64 byte frame. A limit that cannot
    /// hold the header and at least one payload byte closes the channel.
    pub fn set_peer_limit(&mut self, peer_max_frame: Option<usize>) {
        self.peer_max_frame = peer_max_frame;
        if self.max_total_frame() < DATAGRAM_HEADER_LEN + 1 {
            self.fail_close();
        }
    }

    /// Queues data for transmission. The data is split into fragments of the
    /// negotiated payload size. Refuses atomically with
    /// [`DatagramError::TooManyInFlight`] when it would require more than the
    /// four unacknowledged fragments allowed in flight.
    pub fn queue_data(&mut self, data: &[u8]) -> Result<(), DatagramError> {
        if self.closed {
            return Err(DatagramError::Closed);
        }
        if data.is_empty() {
            return Ok(());
        }
        let max_payload = self.max_payload();
        if max_payload == 0 {
            self.fail_close();
            return Err(DatagramError::Closed);
        }
        let chunk_count = data.len().div_ceil(max_payload);
        if self.in_flight.len() + chunk_count > MAX_IN_FLIGHT {
            return Err(DatagramError::TooManyInFlight);
        }
        for chunk in data.chunks(max_payload) {
            let seq = self.next_seq;
            self.next_seq = self.next_seq.wrapping_add(1);
            self.in_flight.push_back(OutgoingFrame {
                seq,
                payload: chunk.to_vec(),
                sent_at_ms: None,
                retransmits: 0,
                rto_ms: RETRANSMIT_BASE_MS,
            });
        }
        Ok(())
    }

    /// Returns the next frame to transmit, if any. Calling this repeatedly at
    /// the same `now_ms` is idempotent: a data frame is only returned on its
    /// first transmission or once its retransmission timer has expired.
    pub fn poll_outgoing(&mut self, now_ms: u64) -> Option<Vec<u8>> {
        if self.close_pending {
            self.close_pending = false;
            return Some(Self::build_frame(
                KIND_CLOSE,
                self.local_stream_id,
                self.next_seq,
                &[],
            ));
        }
        if self.closed {
            return None;
        }
        if self.ack_pending {
            self.ack_pending = false;
            return Some(Self::build_frame(
                KIND_ACK,
                self.local_stream_id,
                self.expected_recv_seq,
                &[],
            ));
        }

        let mut timed_out_index = None;
        for (index, frame) in self.in_flight.iter().enumerate() {
            if let Some(sent_at) = frame.sent_at_ms {
                if now_ms >= sent_at.saturating_add(frame.rto_ms) {
                    timed_out_index = Some(index);
                    break;
                }
            }
        }
        if let Some(index) = timed_out_index {
            let exhausted = self
                .in_flight
                .get(index)
                .is_some_and(|frame| frame.retransmits >= MAX_RETRANSMITS);
            if exhausted {
                self.fail_close();
                return None;
            }
            let frame = self.in_flight.get_mut(index)?;
            frame.retransmits += 1;
            frame.sent_at_ms = Some(now_ms);
            frame.rto_ms = frame.rto_ms.saturating_mul(2);
            return Some(Self::build_frame(
                KIND_DATA,
                self.local_stream_id,
                frame.seq,
                &frame.payload,
            ));
        }

        let frame = self
            .in_flight
            .iter_mut()
            .find(|frame| frame.sent_at_ms.is_none())?;
        frame.sent_at_ms = Some(now_ms);
        Some(Self::build_frame(
            KIND_DATA,
            self.local_stream_id,
            frame.seq,
            &frame.payload,
        ))
    }

    /// Earliest retransmission deadline of an in-flight fragment.
    pub fn next_deadline_ms(&self) -> Option<u64> {
        if self.closed {
            return None;
        }
        self.in_flight
            .iter()
            .filter_map(|frame| {
                frame
                    .sent_at_ms
                    .map(|sent_at| sent_at.saturating_add(frame.rto_ms))
            })
            .min()
    }

    pub fn is_closed(&self) -> bool {
        self.closed
    }

    /// Gracefully closes the stream. The next [`Self::poll_outgoing`] call
    /// returns a single close frame, and all buffered state is released.
    pub fn close(&mut self) {
        self.in_flight.clear();
        self.reassembly.clear();
        self.reassembly_bytes = 0;
        self.ack_pending = false;
        if !self.closed {
            self.closed = true;
            self.close_pending = true;
        }
    }

    /// Handles one received fragment. In-order data is returned as
    /// [`StreamEvent::Data`] events, out-of-order data is buffered up to the
    /// 64 KiB reassembly limit, duplicates are only acknowledged, and a close
    /// frame yields [`StreamEvent::Closed`]. Any protocol violation closes the
    /// stream and releases its buffers.
    pub fn handle_incoming(
        &mut self,
        frame: &[u8],
        _now_ms: u64,
    ) -> Result<Vec<StreamEvent>, DatagramError> {
        if self.closed {
            return Err(DatagramError::Closed);
        }
        let result = self.process_incoming(frame);
        if result.is_err() {
            self.fail_close();
        }
        result
    }

    fn process_incoming(&mut self, frame: &[u8]) -> Result<Vec<StreamEvent>, DatagramError> {
        if frame.len() < DATAGRAM_HEADER_LEN {
            return Err(DatagramError::Truncated);
        }
        let kind = frame[0];
        let version = frame[1];
        if version != DATAGRAM_VERSION {
            return Err(DatagramError::UnsupportedVersion);
        }
        if frame.len() > self.max_total_frame() {
            return Err(DatagramError::FrameTooLarge);
        }
        let stream_id = u64::from_be_bytes(
            frame[2..10]
                .try_into()
                .expect("header slices always have fixed length"),
        );
        let seq = u32::from_be_bytes(
            frame[10..14]
                .try_into()
                .expect("header slices always have fixed length"),
        );
        let payload = &frame[DATAGRAM_HEADER_LEN..];

        match self.peer_stream_id {
            Some(expected) if expected != stream_id => return Err(DatagramError::InvalidFrame),
            Some(_) => {}
            None => self.peer_stream_id = Some(stream_id),
        }

        match kind {
            KIND_ACK => {
                if !payload.is_empty() {
                    return Err(DatagramError::InvalidFrame);
                }
                if seq > self.next_seq {
                    return Err(DatagramError::InvalidFrame);
                }
                while self.in_flight.front().is_some_and(|f| f.seq < seq) {
                    self.in_flight.pop_front();
                }
                Ok(Vec::new())
            }
            KIND_CLOSE => {
                if !payload.is_empty() {
                    return Err(DatagramError::InvalidFrame);
                }
                self.closed = true;
                self.close_pending = false;
                self.ack_pending = false;
                self.in_flight.clear();
                self.reassembly.clear();
                self.reassembly_bytes = 0;
                Ok(vec![StreamEvent::Closed])
            }
            KIND_DATA => {
                if payload.is_empty() {
                    return Err(DatagramError::InvalidFrame);
                }
                let mut events = Vec::new();
                if seq < self.expected_recv_seq {
                    // Already delivered: acknowledge again, never re-deliver.
                    self.ack_pending = true;
                    return Ok(events);
                }
                if seq == self.expected_recv_seq {
                    events.push(StreamEvent::Data(payload.to_vec()));
                    self.expected_recv_seq = self.expected_recv_seq.wrapping_add(1);
                    while let Some(buffered) = self.reassembly.remove(&self.expected_recv_seq) {
                        self.reassembly_bytes =
                            self.reassembly_bytes.saturating_sub(buffered.len());
                        events.push(StreamEvent::Data(buffered));
                        self.expected_recv_seq = self.expected_recv_seq.wrapping_add(1);
                    }
                    self.ack_pending = true;
                    return Ok(events);
                }

                // Out-of-order fragment ahead of the next expected sequence.
                if self.reassembly.contains_key(&seq) {
                    self.ack_pending = true;
                    return Ok(events);
                }
                let new_total = self.reassembly_bytes.saturating_add(payload.len());
                if new_total > MAX_REASSEMBLY_BYTES {
                    return Err(DatagramError::BufferOverflow);
                }
                self.reassembly.insert(seq, payload.to_vec());
                self.reassembly_bytes = new_total;
                self.ack_pending = true;
                Ok(events)
            }
            _ => Err(DatagramError::InvalidFrame),
        }
    }

    fn max_total_frame(&self) -> usize {
        match self.peer_max_frame {
            Some(peer_limit) => peer_limit.min(MAX_FRAME_BYTES),
            None => INITIAL_MAX_FRAME,
        }
    }

    fn max_payload(&self) -> usize {
        self.max_total_frame().saturating_sub(DATAGRAM_HEADER_LEN)
    }

    fn fail_close(&mut self) {
        self.closed = true;
        self.close_pending = false;
        self.ack_pending = false;
        self.in_flight.clear();
        self.reassembly.clear();
        self.reassembly_bytes = 0;
    }

    fn build_frame(kind: u8, stream_id: u64, seq: u32, payload: &[u8]) -> Vec<u8> {
        let mut frame = Vec::with_capacity(DATAGRAM_HEADER_LEN + payload.len());
        frame.push(kind);
        frame.push(DATAGRAM_VERSION);
        frame.extend_from_slice(&stream_id.to_be_bytes());
        frame.extend_from_slice(&seq.to_be_bytes());
        frame.extend_from_slice(payload);
        frame
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn data_frame(stream_id: u64, seq: u32, payload: &[u8]) -> Vec<u8> {
        DatagramStream::build_frame(KIND_DATA, stream_id, seq, payload)
    }

    fn header(frame: &[u8]) -> (u8, u8, u64, u32) {
        (
            frame[0],
            frame[1],
            u64::from_be_bytes(frame[2..10].try_into().unwrap()),
            u32::from_be_bytes(frame[10..14].try_into().unwrap()),
        )
    }

    fn payload(frame: &[u8]) -> &[u8] {
        &frame[DATAGRAM_HEADER_LEN..]
    }

    #[test]
    fn header_layout_is_big_endian_and_initial_limit_is_64() {
        let mut sender = DatagramStream::new(0x0102_0304_0506_0708, 0);
        sender.queue_data(b"hello").unwrap();
        let frame = sender.poll_outgoing(0).unwrap();
        assert_eq!(header(&frame), (KIND_DATA, 1, 0x0102_0304_0506_0708, 0));
        assert_eq!(payload(&frame), b"hello");
        assert_eq!(frame.len(), 14 + 5);
        assert_eq!(&frame[..14], &[1, 1, 1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0, 0]);
    }

    #[test]
    fn queue_data_chunks_by_negotiated_payload_size() {
        let mut stream = DatagramStream::new(7, 0);
        // 64 total frame - 14 header = 50 payload bytes per fragment.
        let data = vec![0xABu8; 201];
        assert_eq!(
            stream.queue_data(&data),
            Err(DatagramError::TooManyInFlight)
        );
        assert_eq!(stream.queue_data(&[0xABu8; 100]), Ok(()));
        let first = stream.poll_outgoing(0).unwrap();
        let second = stream.poll_outgoing(0).unwrap();
        assert_eq!(payload(&first).len(), 50);
        assert_eq!(payload(&second).len(), 50);
        assert_eq!(header(&first).3, 0);
        assert_eq!(header(&second).3, 1);
        // Repeated polling at the same time must not emit the same frame again.
        assert_eq!(stream.poll_outgoing(0), None);
    }

    #[test]
    fn peer_limit_smaller_than_local_shrinks_payload_and_invalid_limit_closes() {
        let mut stream = DatagramStream::with_peer_limit(1, Some(32), 0);
        assert!(!stream.is_closed());
        stream.queue_data(&[1u8; 40]).unwrap();
        let f1 = stream.poll_outgoing(0).unwrap();
        let f2 = stream.poll_outgoing(0).unwrap();
        let f3 = stream.poll_outgoing(0).unwrap();
        assert_eq!(payload(&f1).len(), 18);
        assert_eq!(payload(&f2).len(), 18);
        assert_eq!(payload(&f3).len(), 4);
        assert!(f1.len() <= 32);

        // A larger advertised peer limit is honored up to the protocol
        // ceiling (65535 total frame bytes).
        let mut larger = DatagramStream::with_peer_limit(1, Some(512), 0);
        larger.queue_data(&[1u8; 100]).unwrap();
        let f = larger.poll_outgoing(0).unwrap();
        assert_eq!(payload(&f).len(), 100);
        assert_eq!(f.len(), 114);

        let mut too_small = DatagramStream::with_peer_limit(1, Some(14), 0);
        assert!(too_small.is_closed());
        assert_eq!(too_small.queue_data(b"x"), Err(DatagramError::Closed));

        let mut lowered = DatagramStream::new(1, 0);
        lowered.set_peer_limit(Some(15));
        assert!(!lowered.is_closed());
        lowered.queue_data(b"ab").unwrap();
        let f = lowered.poll_outgoing(0).unwrap();
        assert_eq!(payload(&f), b"a");
        let f2 = lowered.poll_outgoing(0).unwrap();
        assert_eq!(payload(&f2), b"b");

        let mut broken = DatagramStream::new(1, 0);
        broken.set_peer_limit(Some(10));
        assert!(broken.is_closed());
        assert_eq!(broken.poll_outgoing(0), None);
    }

    #[test]
    fn in_order_delivery_and_cumulative_ack() {
        let mut sender = DatagramStream::new(11, 0);
        let mut receiver = DatagramStream::new(22, 0);

        sender.queue_data(b"abc").unwrap();
        let f0 = sender.poll_outgoing(0).unwrap();
        assert_eq!(
            receiver.handle_incoming(&f0, 0).unwrap(),
            vec![StreamEvent::Data(b"abc".to_vec())]
        );
        let ack = receiver.poll_outgoing(0).unwrap();
        assert_eq!(header(&ack), (KIND_ACK, 1, 22, 1));
        assert!(payload(&ack).is_empty());
        assert_eq!(receiver.poll_outgoing(0), None, "ack is emitted once");

        // Sender accepts the ack and unlocks its window.
        assert!(sender.handle_incoming(&ack, 1).unwrap().is_empty());
        assert_eq!(sender.next_deadline_ms(), None);
    }

    #[test]
    fn out_of_order_and_duplicate_fragments_deliver_in_order() {
        let mut receiver = DatagramStream::new(5, 0);
        let f0 = data_frame(9, 0, b"zero");
        let f1 = data_frame(9, 1, b"one");
        let f2 = data_frame(9, 2, b"two");

        assert!(receiver.handle_incoming(&f2, 0).unwrap().is_empty());
        assert!(receiver.handle_incoming(&f1, 0).unwrap().is_empty());
        // Duplicate of a buffered out-of-order frame is only acknowledged.
        assert!(receiver.handle_incoming(&f1, 0).unwrap().is_empty());

        let events = receiver.handle_incoming(&f0, 0).unwrap();
        assert_eq!(
            events,
            vec![
                StreamEvent::Data(b"zero".to_vec()),
                StreamEvent::Data(b"one".to_vec()),
                StreamEvent::Data(b"two".to_vec()),
            ]
        );
        let ack = receiver.poll_outgoing(0).unwrap();
        assert_eq!(header(&ack), (KIND_ACK, 1, 5, 3));

        // A duplicate of an already delivered frame is acknowledged but not
        // delivered again.
        assert!(receiver.handle_incoming(&f1, 0).unwrap().is_empty());
        let ack = receiver.poll_outgoing(0).unwrap();
        assert_eq!(header(&ack), (KIND_ACK, 1, 5, 3));
    }

    #[test]
    fn out_of_order_buffer_overflow_closes_stream() {
        let mut receiver = DatagramStream::new(1, 0);
        // Skip sequence 0 and buffer 50 byte payloads far ahead. 1310 frames
        // fit in 64 KiB; the 1311th exceeds the reassembly limit.
        for seq in 1..=1310u32 {
            let frame = data_frame(2, seq, &[0x5Au8; 50]);
            assert!(receiver.handle_incoming(&frame, 0).unwrap().is_empty());
        }
        assert!(!receiver.is_closed());
        let overflow = data_frame(2, 1311, &[0x5Au8; 50]);
        assert_eq!(
            receiver.handle_incoming(&overflow, 0),
            Err(DatagramError::BufferOverflow)
        );
        assert!(receiver.is_closed());
        assert_eq!(
            receiver.handle_incoming(&data_frame(2, 0, b"x"), 0),
            Err(DatagramError::Closed)
        );
    }

    #[test]
    fn duplicate_out_of_order_frames_do_not_double_count_buffer() {
        let mut receiver = DatagramStream::new(1, 0);
        for _ in 0..2000 {
            let frame = data_frame(2, 5, &[7u8; 50]);
            assert!(receiver.handle_incoming(&frame, 0).unwrap().is_empty());
        }
        // Still within 64 KiB because only one copy of sequence 5 is stored.
        assert!(!receiver.is_closed());
    }

    #[test]
    fn over_four_unacknowledged_is_rejected_and_ack_drives_window() {
        let mut sender = DatagramStream::new(1, 0);
        let mut receiver = DatagramStream::new(2, 0);

        for i in 0..4u8 {
            sender.queue_data(&[i; 10]).unwrap();
        }
        assert_eq!(
            sender.queue_data(b"fifth"),
            Err(DatagramError::TooManyInFlight)
        );

        let mut frames = Vec::new();
        for _ in 0..4 {
            frames.push(sender.poll_outgoing(0).unwrap());
        }
        assert_eq!(sender.poll_outgoing(0), None);
        assert_eq!(
            frames.iter().map(|f| header(f).3).collect::<Vec<_>>(),
            vec![0, 1, 2, 3]
        );

        // Deliver first two frames and return a cumulative ack for sequence 2.
        receiver.handle_incoming(&frames[0], 0).unwrap();
        receiver.handle_incoming(&frames[1], 0).unwrap();
        let ack = receiver.poll_outgoing(0).unwrap();
        assert_eq!(header(&ack), (KIND_ACK, 1, 2, 2));
        sender.handle_incoming(&ack, 1).unwrap();

        sender.queue_data(b"fifth").unwrap();
        let fifth = sender.poll_outgoing(2).unwrap();
        assert_eq!(header(&fifth).3, 4);
        assert_eq!(payload(&fifth), b"fifth");
        // Frames 2, 3, 4 are still unacknowledged: one slot left.
        assert_eq!(sender.queue_data(b"sixth"), Ok(()));
        assert_eq!(
            sender.queue_data(b"seventh"),
            Err(DatagramError::TooManyInFlight)
        );
    }

    #[test]
    fn retransmits_at_500_1000_2000ms_then_gives_up_and_closes() {
        let mut sender = DatagramStream::new(1, 0);
        sender.queue_data(b"lost").unwrap();

        let initial = sender.poll_outgoing(0).unwrap();
        assert_eq!(header(&initial).3, 0);
        assert_eq!(sender.next_deadline_ms(), Some(500));
        // Idempotent at the same timestamp.
        assert_eq!(sender.poll_outgoing(0), None);
        assert_eq!(sender.poll_outgoing(499), None);

        let r1 = sender.poll_outgoing(500).unwrap();
        assert_eq!(r1, initial);
        assert_eq!(sender.next_deadline_ms(), Some(1500));
        assert_eq!(sender.poll_outgoing(500), None);
        assert_eq!(sender.poll_outgoing(1499), None);

        let r2 = sender.poll_outgoing(1500).unwrap();
        assert_eq!(r2, initial);
        assert_eq!(sender.next_deadline_ms(), Some(3500));
        assert_eq!(sender.poll_outgoing(3499), None);

        let r3 = sender.poll_outgoing(3500).unwrap();
        assert_eq!(r3, initial);
        assert_eq!(sender.next_deadline_ms(), Some(7500));
        assert!(!sender.is_closed());
        assert_eq!(sender.poll_outgoing(7499), None);

        // Fourth timeout with retransmissions exhausted: abandon and close.
        assert_eq!(sender.poll_outgoing(7500), None);
        assert!(sender.is_closed());
        assert_eq!(sender.next_deadline_ms(), None);
        assert_eq!(sender.queue_data(b"more"), Err(DatagramError::Closed));
        assert_eq!(sender.poll_outgoing(10_000), None);
    }

    #[test]
    fn incoming_frame_limits_and_protocol_errors() {
        // Truncated header.
        let mut s = DatagramStream::new(1, 0);
        assert_eq!(
            s.handle_incoming(&[1u8; 13], 0),
            Err(DatagramError::Truncated)
        );
        assert!(s.is_closed(), "protocol errors close the stream");

        // Bad version.
        let mut s = DatagramStream::new(1, 0);
        let mut bad_version = data_frame(2, 0, b"x");
        bad_version[1] = 2;
        assert_eq!(
            s.handle_incoming(&bad_version, 0),
            Err(DatagramError::UnsupportedVersion)
        );
        assert!(s.is_closed());

        // Oversized frame (>64 bytes).
        let mut s = DatagramStream::new(1, 0);
        let oversized = data_frame(2, 0, &[0u8; 51]);
        assert_eq!(
            s.handle_incoming(&oversized, 0),
            Err(DatagramError::FrameTooLarge)
        );
        assert!(s.is_closed());

        // Unknown kind.
        let mut s = DatagramStream::new(1, 0);
        let unknown = DatagramStream::build_frame(9, 2, 0, b"x");
        assert_eq!(
            s.handle_incoming(&unknown, 0),
            Err(DatagramError::InvalidFrame)
        );

        // Empty data payload.
        let mut s = DatagramStream::new(1, 0);
        assert_eq!(
            s.handle_incoming(&data_frame(2, 0, &[]), 0),
            Err(DatagramError::InvalidFrame)
        );

        // Ack with a payload is malformed.
        let mut s = DatagramStream::new(1, 0);
        let bad_ack = DatagramStream::build_frame(KIND_ACK, 2, 0, b"x");
        assert_eq!(
            s.handle_incoming(&bad_ack, 0),
            Err(DatagramError::InvalidFrame)
        );

        // Ack beyond any sequence ever queued is rejected.
        let mut s = DatagramStream::new(1, 0);
        let bad_ack = DatagramStream::build_frame(KIND_ACK, 2, 1, &[]);
        assert_eq!(
            s.handle_incoming(&bad_ack, 0),
            Err(DatagramError::InvalidFrame)
        );
    }

    #[test]
    fn peer_stream_id_is_locked_after_first_frame() {
        let mut receiver = DatagramStream::new(2, 0);
        assert!(receiver.handle_incoming(&data_frame(1, 0, b"a"), 0).is_ok());
        assert_eq!(
            receiver.handle_incoming(&data_frame(99, 1, b"b"), 0),
            Err(DatagramError::InvalidFrame)
        );
        assert!(receiver.is_closed());
    }

    #[test]
    fn remote_close_emits_closed_event_and_closes() {
        let mut receiver = DatagramStream::new(2, 0);
        let close = DatagramStream::build_frame(KIND_CLOSE, 1, 0, &[]);
        assert_eq!(
            receiver.handle_incoming(&close, 0).unwrap(),
            vec![StreamEvent::Closed]
        );
        assert!(receiver.is_closed());
        assert_eq!(
            receiver.handle_incoming(&data_frame(1, 0, b"x"), 0),
            Err(DatagramError::Closed)
        );
    }

    #[test]
    fn local_close_emits_one_close_frame_and_releases_state() {
        let mut stream = DatagramStream::new(7, 0);
        stream.queue_data(b"pending").unwrap();
        let _ = stream.poll_outgoing(0).unwrap();
        stream.close();
        assert!(stream.is_closed());
        assert_eq!(stream.queue_data(b"x"), Err(DatagramError::Closed));
        assert_eq!(stream.next_deadline_ms(), None);

        let close = stream.poll_outgoing(10).unwrap();
        assert_eq!(header(&close), (KIND_CLOSE, 1, 7, 1));
        assert!(payload(&close).is_empty());
        assert_eq!(stream.poll_outgoing(10), None);
        // Calling close twice does not emit another close frame.
        stream.close();
        assert_eq!(stream.poll_outgoing(20), None);
    }

    #[test]
    fn ack_rejects_invalid_payload_and_duplicate_handle_after_close() {
        let mut receiver = DatagramStream::new(2, 0);
        let close = DatagramStream::build_frame(KIND_CLOSE, 1, 0, &[]);
        assert_eq!(
            receiver.handle_incoming(&close, 0).unwrap(),
            vec![StreamEvent::Closed]
        );
        let dup_close = receiver.poll_outgoing(0);
        assert!(dup_close.is_none());
    }

    #[test]
    fn negotiated_message_size_controls_fragmentation_and_receive_limit() {
        // 1024 total bytes -> 1010 payload bytes per frame.
        let mut sender = DatagramStream::with_peer_limit(1, Some(1024), 0);
        let mut receiver = DatagramStream::with_peer_limit(2, Some(1024), 0);
        let data = vec![0x5Au8; 2500];
        sender.queue_data(&data).unwrap();
        let f0 = sender.poll_outgoing(0).unwrap();
        let f1 = sender.poll_outgoing(0).unwrap();
        let f2 = sender.poll_outgoing(0).unwrap();
        assert_eq!(payload(&f0).len(), 1010);
        assert_eq!(payload(&f1).len(), 1010);
        assert_eq!(payload(&f2).len(), 480);
        assert!(f0.len() <= 1024 && f1.len() <= 1024 && f2.len() <= 1024);
        let mut delivered = Vec::new();
        for frame in [&f0, &f1, &f2] {
            for event in receiver.handle_incoming(frame, 0).unwrap() {
                if let StreamEvent::Data(bytes) = event {
                    delivered.extend_from_slice(&bytes);
                }
            }
        }
        assert_eq!(delivered, data);

        // One byte above the negotiated limit is rejected.
        let mut strict = DatagramStream::with_peer_limit(3, Some(1024), 0);
        let max_ok = data_frame(4, 0, &[1u8; 1010]);
        assert!(strict.handle_incoming(&max_ok, 0).is_ok());
        let mut too_large = DatagramStream::with_peer_limit(3, Some(1024), 0);
        let over = data_frame(4, 0, &[1u8; 1011]);
        assert_eq!(
            too_large.handle_incoming(&over, 0),
            Err(DatagramError::FrameTooLarge)
        );

        // Values above the protocol ceiling are clamped to 65535 bytes.
        let mut clamped = DatagramStream::with_peer_limit(5, Some(100_000), 0);
        clamped.queue_data(&[7u8; 70_000]).unwrap();
        let f = clamped.poll_outgoing(0).unwrap();
        assert_eq!(f.len(), MAX_FRAME_BYTES);
        assert_eq!(payload(&f).len(), MAX_FRAME_BYTES - DATAGRAM_HEADER_LEN);
    }

    #[test]
    fn full_window_rejects_atomically_and_ack_releases_backpressure() {
        let mut sender = DatagramStream::with_peer_limit(1, Some(14 + 100), 0);
        let mut receiver = DatagramStream::with_peer_limit(2, Some(14 + 100), 0);

        // Fill all four in-flight slots with whole single-fragment messages.
        for i in 0..4u8 {
            sender.queue_data(&[i; 100]).unwrap();
        }
        // A multi-fragment message that does not fit is rejected without
        // partially consuming the remaining window (which is already zero).
        assert_eq!(
            sender.queue_data(&[9u8; 150]),
            Err(DatagramError::TooManyInFlight)
        );
        let frames: Vec<_> = (0..4).map(|_| sender.poll_outgoing(0).unwrap()).collect();
        assert_eq!(sender.poll_outgoing(0), None);

        // Even after one slot is acknowledged, a two-fragment message is
        // rejected atomically (one slot is not enough).
        let first_events = receiver.handle_incoming(&frames[0], 0).unwrap();
        assert_eq!(first_events, vec![StreamEvent::Data(vec![0u8; 100])]);
        let ack = receiver.poll_outgoing(0).unwrap();
        sender.handle_incoming(&ack, 1).unwrap();
        assert_eq!(
            sender.queue_data(&[9u8; 150]),
            Err(DatagramError::TooManyInFlight)
        );
        // A single fragment fits the freed slot.
        sender.queue_data(&[8u8; 100]).unwrap();
        let fifth = sender.poll_outgoing(2).unwrap();
        assert_eq!(header(&fifth).3, 4);
        assert_eq!(sender.queue_data(b"x"), Err(DatagramError::TooManyInFlight));
    }
}
