//! Binary media frames: a 13-byte `>BdI` header then the payload (JPEG for
//! kind 1), sent client -> brain after a `media.frame.meta` text event.
//!
//! `>BdI` is big-endian: `kind: u8` (1 byte), `ts: f64` (8 bytes),
//! `seq: u32` (4 bytes).

/// The kind of a JPEG screen frame, client -> brain.
pub const FRAME_KIND: u8 = 1;

/// Size of the `>BdI` header in bytes.
pub const HEADER_BYTES: usize = 13;

/// The header of one binary media frame: `>BdI` — kind, ts, seq.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MediaHeader {
    /// `1` = JPEG screen frame ([`FRAME_KIND`]); any other kind is ignored by
    /// the brain.
    pub kind: u8,
    /// Epoch seconds; `0.0` lets the `media.frame.meta` `ts` (or now) win.
    pub ts: f64,
    /// The client's frame sequence number.
    pub seq: u32,
}

impl MediaHeader {
    /// A screen-frame header (kind [`FRAME_KIND`]).
    pub fn frame(ts: f64, seq: u32) -> Self {
        Self {
            kind: FRAME_KIND,
            ts,
            seq,
        }
    }

    /// The 13 header bytes, big-endian (`>BdI`).
    pub fn to_bytes(self) -> [u8; HEADER_BYTES] {
        let mut out = [0u8; HEADER_BYTES];
        out[0] = self.kind;
        out[1..9].copy_from_slice(&self.ts.to_be_bytes());
        out[9..13].copy_from_slice(&self.seq.to_be_bytes());
        out
    }

    /// Read a header off the front of a binary message: `(header, payload)`.
    pub fn from_bytes(bytes: &[u8]) -> Result<(Self, &[u8]), MediaError> {
        if bytes.len() < HEADER_BYTES {
            return Err(MediaError::TooShort { len: bytes.len() });
        }
        let mut ts = [0u8; 8];
        ts.copy_from_slice(&bytes[1..9]);
        let mut seq = [0u8; 4];
        seq.copy_from_slice(&bytes[9..13]);
        Ok((
            Self {
                kind: bytes[0],
                ts: f64::from_be_bytes(ts),
                seq: u32::from_be_bytes(seq),
            },
            &bytes[HEADER_BYTES..],
        ))
    }

    /// Header bytes followed by `payload`: one binary WebSocket message.
    pub fn encode(self, payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(HEADER_BYTES + payload.len());
        out.extend_from_slice(&self.to_bytes());
        out.extend_from_slice(payload);
        out
    }
}

/// Why a binary message is not a media frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MediaError {
    /// The message is shorter than the 13-byte `>BdI` header.
    TooShort {
        /// The message's length in bytes.
        len: usize,
    },
}

impl std::fmt::Display for MediaError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            MediaError::TooShort { len } => {
                write!(
                    f,
                    "media message is {len} bytes; the >BdI header needs {HEADER_BYTES}"
                )
            }
        }
    }
}

impl std::error::Error for MediaError {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn header_lays_out_as_kind_then_be_double_then_be_u32() {
        let header = MediaHeader::frame(0.0, 1);
        assert_eq!(
            header.to_bytes(),
            [0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x01],
            "kind 1, ts 0.0, seq 1"
        );

        let header = MediaHeader {
            kind: 7,
            ts: 1.5,
            seq: 0x0102_0304,
        };
        let bytes = header.to_bytes();
        assert_eq!(bytes[0], 7);
        assert_eq!(&bytes[1..9], &1.5f64.to_be_bytes());
        assert_eq!(&bytes[9..13], &[1, 2, 3, 4]);
    }

    #[test]
    fn header_round_trips_and_keeps_the_payload() {
        let header = MediaHeader::frame(1_734_500_000.25, 42);
        let message = header.encode(b"jpeg");
        assert_eq!(message.len(), HEADER_BYTES + 4);
        let (parsed, payload) = MediaHeader::from_bytes(&message).unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(parsed, header);
        assert_eq!(payload, b"jpeg");
    }

    #[test]
    fn a_short_message_is_refused() {
        assert_eq!(
            MediaHeader::from_bytes(&[1, 2, 3]),
            Err(MediaError::TooShort { len: 3 })
        );
        assert_eq!(
            MediaHeader::from_bytes(&[0u8; HEADER_BYTES - 1]).err(),
            Some(MediaError::TooShort { len: 12 })
        );
        let empty = MediaHeader::from_bytes(&[0u8; HEADER_BYTES]).unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(empty.1.len(), 0);
        assert_eq!(
            empty.0,
            MediaHeader {
                kind: 0,
                ts: 0.0,
                seq: 0
            }
        );
    }
}
