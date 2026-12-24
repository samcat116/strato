//! Frames a byte stream on a vsock connection so that its end can be told from
//! a connection that was cut off.
//!
//! Firecracker does not carry a half-closed connection across vsock, so
//! neither side can say "that was all" by closing its half. Each direction is
//! therefore a series of chunks: a big-endian `u32` length and that many
//! bytes. A length of zero is the end of that direction, and the other one
//! goes on. A connection that closes without it was cut off.
//!
//! A length of `u32::MAX` is a probe: it has no bytes, means nothing to the
//! reader, and may come between chunks or after the end. See [`probe`].

use std::io::{self, Read, Write};

/// Most bytes sent in one chunk. A reader takes chunks of any length.
pub const MAX_CHUNK_BYTES: usize = 32 * 1024;

const HEADER_BYTES: usize = 4;
const PROBE: u32 = u32::MAX;

/// Fails, now or on one of the next calls, if the other side has closed the
/// connection.
///
/// Reading can't tell the guest that while its receive buffer is full:
/// Firecracker finds out that the host closed only once it has passed on
/// everything the host sent before.
pub fn probe(mut inner: impl Write) -> io::Result<()> {
    inner.write_all(&PROBE.to_be_bytes())
}

/// Sends one direction of a framed stream.
pub struct ChunkWriter<W> {
    inner: W,
    buffer: Vec<u8>,
}

impl<W: Write> ChunkWriter<W> {
    pub fn new(inner: W) -> Self {
        Self {
            inner,
            buffer: Vec::with_capacity(HEADER_BYTES + MAX_CHUNK_BYTES),
        }
    }

    /// Send the end of this direction. Only a [`probe`] may follow it.
    pub fn finish(mut self) -> io::Result<()> {
        self.inner.write_all(&[0; HEADER_BYTES])?;
        self.inner.flush()
    }
}

impl<W: Write> Write for ChunkWriter<W> {
    /// Sends one chunk, whole. An empty `bytes` sends nothing: only
    /// [`ChunkWriter::finish`] ends the stream.
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let chunk = &bytes[..bytes.len().min(MAX_CHUNK_BYTES)];
        if chunk.is_empty() {
            return Ok(0);
        }
        self.buffer.clear();
        self.buffer
            .extend_from_slice(&(chunk.len() as u32).to_be_bytes());
        self.buffer.extend_from_slice(chunk);
        self.inner.write_all(&self.buffer)?;
        Ok(chunk.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

/// Receives one direction of a framed stream.
///
/// `read` returns zero at the end of the stream, and an `UnexpectedEof` error
/// if the connection closed before it.
pub struct ChunkReader<R> {
    inner: R,
    /// Bytes of the current chunk not read yet.
    remaining: usize,
    ended: bool,
}

impl<R: Read> ChunkReader<R> {
    pub fn new(inner: R) -> Self {
        Self {
            inner,
            remaining: 0,
            ended: false,
        }
    }

    pub fn into_inner(self) -> R {
        self.inner
    }
}

impl<R: Read> Read for ChunkReader<R> {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if self.ended || buffer.is_empty() {
            return Ok(0);
        }
        while self.remaining == 0 {
            let mut header = [0; HEADER_BYTES];
            self.inner.read_exact(&mut header)?;
            match u32::from_be_bytes(header) {
                0 => {
                    self.ended = true;
                    return Ok(0);
                }
                PROBE => {}
                length => self.remaining = length as usize,
            }
        }
        let wanted = buffer.len().min(self.remaining);
        let count = self.inner.read(&mut buffer[..wanted])?;
        if count == 0 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        self.remaining -= count;
        Ok(count)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_through_chunks_and_an_end() {
        let bytes: Vec<u8> = (0..100_000).map(|n| n as u8).collect();
        let mut wire = Vec::new();
        let mut writer = ChunkWriter::new(&mut wire);
        writer.write_all(&bytes).unwrap();
        writer.finish().unwrap();
        wire.extend_from_slice(b"left alone");

        let mut reader = ChunkReader::new(wire.as_slice());
        let mut received = Vec::new();
        reader.read_to_end(&mut received).unwrap();
        assert_eq!(received, bytes);
        assert_eq!(reader.read(&mut [0; 1]).unwrap(), 0);
        assert_eq!(reader.into_inner(), b"left alone");
    }

    #[test]
    fn has_the_shape_the_host_expects() {
        let mut wire = Vec::new();
        let mut writer = ChunkWriter::new(&mut wire);
        writer.write_all(b"hi").unwrap();
        writer.write_all(b"").unwrap();
        writer.finish().unwrap();
        probe(&mut wire).unwrap();
        assert_eq!(wire, b"\0\0\0\x02hi\0\0\0\0\xff\xff\xff\xff");
    }

    #[test]
    fn a_probe_is_not_part_of_the_stream() {
        let wire = b"\xff\xff\xff\xff\0\0\0\x02hi\xff\xff\xff\xff\0\0\0\0";
        let mut received = Vec::new();
        ChunkReader::new(&wire[..])
            .read_to_end(&mut received)
            .unwrap();
        assert_eq!(received, b"hi");
    }

    #[test]
    fn a_stream_without_its_end_is_an_error() {
        for wire in [&b""[..], b"\0\0", b"\0\0\0\x02h", b"\0\0\0\x02hi"] {
            let mut received = Vec::new();
            let error = ChunkReader::new(wire)
                .read_to_end(&mut received)
                .unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::UnexpectedEof, "{wire:?}");
        }
    }
}
