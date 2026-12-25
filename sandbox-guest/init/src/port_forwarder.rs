//! Connects the host to a TCP port inside the guest (STR-318).
//!
//! A vsock connection whose first request is `connect_port` is joined to a
//! server listening on the guest's loopback interface. After the
//! `port_connected` line, each direction is a framed stream of the server's
//! bytes (see [`crate::stream_framing`]). The host closes the connection when
//! both directions have ended, or earlier when it has lost interest.
//!
//! Plain threads only, because it also runs inside the initramfs.

use std::fs::File;
use std::io::{self, Read, Write};
use std::net::{Ipv4Addr, Ipv6Addr, Shutdown, SocketAddr, TcpStream};
use std::os::fd::{AsRawFd, OwnedFd};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use crate::protocol::{encode_line, PortFailure, Response};
use crate::stream_framing::{ChunkReader, ChunkWriter, PROBE};

/// Connections served at once. Each one costs two threads and two buffers, and
/// the guest may have very little memory.
pub const MAX_CONNECTIONS: usize = 128;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
const BUFFER_BYTES: usize = 16 * 1024;
/// How long a server may take nothing before the host is checked on.
const STALL: Duration = Duration::from_millis(if cfg!(test) { 100 } else { 10_000 });

/// Bounds the connections open at once.
#[derive(Debug, Default)]
pub struct PortConnections(AtomicUsize);

impl PortConnections {
    pub const fn new() -> Self {
        Self(AtomicUsize::new(0))
    }

    fn admit(&self) -> Option<Admission<'_>> {
        self.0
            .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |open| {
                (open < MAX_CONNECTIONS).then_some(open + 1)
            })
            .ok()
            .map(|_| Admission(self))
    }

    /// Serve a connection whose `connect_port` request has been read, until
    /// the host closes it.
    pub fn serve(
        &self,
        from_host: impl Read,
        to_host: OwnedFd,
        port: u16,
        nonce: String,
    ) -> io::Result<()> {
        let mut to_host = File::from(to_host);
        let (_admission, server) = match self.open(port) {
            Ok(opened) => opened,
            Err((reason, message)) => {
                let response = Response::PortUnavailable {
                    nonce,
                    reason,
                    message,
                };
                return to_host.write_all(encode_line(&response).as_bytes());
            }
        };
        to_host.write_all(encode_line(&Response::PortConnected { nonce }).as_bytes())?;
        let to_host = HostWriter::new(to_host);
        std::thread::scope(|scope| {
            std::thread::Builder::new()
                .name("port-reply".to_string())
                .spawn_scoped(scope, || pass_to_host(&server, &to_host))?;
            pass_to_server(ChunkReader::new(from_host), &server, &to_host);
            // The host is gone. This also ends the other direction.
            let _ = server.shutdown(Shutdown::Both);
            Ok(())
        })
    }

    fn open(&self, port: u16) -> Result<(Admission<'_>, TcpStream), (PortFailure, String)> {
        let admission = self.admit().ok_or_else(|| {
            (
                PortFailure::Busy,
                format!("{MAX_CONNECTIONS} connections are already open"),
            )
        })?;
        let server = connect_loopback(port).map_err(|error| {
            let reason = match error.kind() {
                io::ErrorKind::ConnectionRefused => PortFailure::Refused,
                _ => PortFailure::Failed,
            };
            (reason, format!("connect to port {port}: {error}"))
        })?;
        let _ = server.set_nodelay(true);
        server
            .set_write_timeout(Some(STALL))
            .map_err(|error| (PortFailure::Failed, error.to_string()))?;
        Ok((admission, server))
    }
}

struct Admission<'a>(&'a PortConnections);

impl Drop for Admission<'_> {
    fn drop(&mut self) {
        self.0 .0.fetch_sub(1, Ordering::SeqCst);
    }
}

/// The connection to the host. One thread writes the reply to it, and the
/// other one probes it.
struct HostWriter(Mutex<HostState>);

struct HostState {
    connection: File,
    /// The rest of a probe that did not fit. It has to go first.
    owed: &'static [u8],
}

impl HostWriter {
    fn new(connection: File) -> Self {
        Self(Mutex::new(HostState {
            connection,
            owed: &[],
        }))
    }

    fn lock(&self) -> MutexGuard<'_, HostState> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn cut_off(&self) {
        let host = self.lock();
        // SAFETY: shutdown(2) on a descriptor that `host` keeps open.
        unsafe { libc::shutdown(host.connection.as_raw_fd(), libc::SHUT_RDWR) };
    }

    /// Fails if the host is known to have left. Never waits: the host may be
    /// reading nothing until everything it sends has been taken.
    fn probe(&self) -> io::Result<()> {
        let Ok(mut host) = self.0.try_lock() else {
            // The other thread is writing, and that fails if the host left.
            return Ok(());
        };
        if host.owed.is_empty() {
            host.owed = &PROBE;
        }
        // SAFETY: send(2) from a live buffer to a descriptor that `host`
        // keeps open.
        let sent = unsafe {
            libc::send(
                host.connection.as_raw_fd(),
                host.owed.as_ptr().cast(),
                host.owed.len(),
                libc::MSG_DONTWAIT,
            )
        };
        if let Ok(sent) = usize::try_from(sent) {
            host.owed = &host.owed[sent..];
            return Ok(());
        }
        let error = io::Error::last_os_error();
        match error.kind() {
            io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted => Ok(()),
            _ => Err(error),
        }
    }
}

impl Write for &HostWriter {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.write_all(bytes)?;
        Ok(bytes.len())
    }

    fn write_all(&mut self, bytes: &[u8]) -> io::Result<()> {
        let mut host = self.lock();
        let owed = std::mem::take(&mut host.owed);
        host.connection.write_all(owed)?;
        host.connection.write_all(bytes)
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Servers told to listen on "localhost" often take only one address family,
/// so both are tried.
fn connect_loopback(port: u16) -> io::Result<TcpStream> {
    let v4 = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
    let v6 = SocketAddr::from((Ipv6Addr::LOCALHOST, port));
    TcpStream::connect_timeout(&v4, CONNECT_TIMEOUT).or_else(|v4_error| {
        // A guest without IPv6 fails the second attempt for a reason that says
        // nothing about the port, so the first error is the one to report.
        TcpStream::connect_timeout(&v6, CONNECT_TIMEOUT).map_err(|_| v4_error)
    })
}

/// Copy what the server sends, then its end. A server that resets the
/// connection sends no end, so the host is cut off instead and knows that
/// something is missing.
fn pass_to_host(server: &TcpStream, host: &HostWriter) {
    if copy_to_host(server, ChunkWriter::new(host)).is_err() {
        host.cut_off();
    }
}

fn copy_to_host(mut server: &TcpStream, mut host: ChunkWriter<&HostWriter>) -> io::Result<()> {
    let mut buffer = [0; BUFFER_BYTES];
    loop {
        match server.read(&mut buffer) {
            Ok(0) => return host.finish(),
            Ok(count) => host.write_all(&buffer[..count])?,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
}

/// Copy what the host sends, and its end, and return once the host is gone.
fn pass_to_server(mut from_host: ChunkReader<impl Read>, server: &TcpStream, to_host: &HostWriter) {
    let mut buffer = [0; BUFFER_BYTES];
    let mut taking = true;
    loop {
        match from_host.read(&mut buffer) {
            Ok(0) => break,
            // A server that stopped reading may still be answering, so what
            // it does not want is dropped and the connection stays.
            Ok(count) if taking => match send(server, &buffer[..count], to_host) {
                Ok(sent) => taking = sent,
                Err(_) => return,
            },
            Ok(_) => {}
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(_) => return,
        }
    }
    let _ = server.shutdown(Shutdown::Write);
    // Nothing may follow the end, so this waits for the host to close.
    let _ = from_host.into_inner().read(&mut buffer);
}

/// Send all of `bytes`, and say whether the server took them. Fails if the
/// host left while the server was taking nothing.
fn send(mut server: &TcpStream, mut bytes: &[u8], to_host: &HostWriter) -> io::Result<bool> {
    while !bytes.is_empty() {
        match server.write(bytes) {
            Ok(count) => bytes = &bytes[count..],
            Err(error) => match error.kind() {
                io::ErrorKind::Interrupted => {}
                io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut => to_host.probe()?,
                _ => return Ok(false),
            },
        }
    }
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::read_request_line;
    use std::io::{BufRead, BufReader};
    use std::net::TcpListener;
    use std::os::unix::net::UnixStream;
    use std::sync::mpsc;
    use std::thread;

    /// The host's end of a served connection.
    struct Host {
        reader: BufReader<UnixStream>,
        done: mpsc::Receiver<()>,
    }

    impl Host {
        fn connect(port: u16) -> Self {
            let (host, guest) = UnixStream::pair().unwrap();
            host.set_read_timeout(Some(Duration::from_secs(10)))
                .unwrap();
            let (finished, done) = mpsc::channel();
            thread::spawn(move || {
                let reader = guest.try_clone().unwrap();
                PortConnections::new()
                    .serve(reader, OwnedFd::from(guest), port, "n".to_string())
                    .unwrap();
                finished.send(()).unwrap();
            });
            Self {
                reader: BufReader::new(host),
                done,
            }
        }

        fn reply(&mut self) -> Response {
            let mut line = String::new();
            read_request_line(&mut self.reader, &mut line).unwrap();
            serde_json::from_str(&line).unwrap()
        }

        fn expect_connected(mut self) -> Self {
            let nonce = "n".to_string();
            assert_eq!(self.reply(), Response::PortConnected { nonce });
            self
        }

        fn writer(&self) -> ChunkWriter<&UnixStream> {
            ChunkWriter::new(self.reader.get_ref())
        }

        fn close(self) {
            drop(self.reader);
            self.done.recv_timeout(Duration::from_secs(10)).unwrap();
        }
    }

    fn listen() -> (TcpListener, u16) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        (listener, port)
    }

    #[test]
    fn carries_bytes_and_both_ends() {
        let (listener, port) = listen();
        let server = thread::spawn(move || {
            let (mut client, _) = listener.accept().unwrap();
            // Answers only once the request has ended, like `cat`.
            let mut request = Vec::new();
            client.read_to_end(&mut request).unwrap();
            assert_eq!(request, b"\x00ab\n");
            client.write_all(&vec![7; 3 << 20]).unwrap();
        });
        let mut host = Host::connect(port).expect_connected();
        let mut writer = host.writer();
        writer.write_all(b"\x00ab\n").unwrap();
        writer.finish().unwrap();
        let mut body = Vec::new();
        ChunkReader::new(&mut host.reader)
            .read_to_end(&mut body)
            .unwrap();
        assert_eq!(body.len(), 3 << 20);
        server.join().unwrap();
        host.close();
    }

    #[test]
    fn a_server_that_ended_can_still_be_sent_to() {
        let (listener, port) = listen();
        let mut host = Host::connect(port).expect_connected();
        let (mut client, _) = listener.accept().unwrap();
        client.shutdown(Shutdown::Write).unwrap();
        let ended = ChunkReader::new(&mut host.reader).read(&mut [0; 1]);
        assert_eq!(ended.unwrap(), 0);
        host.writer().write_all(b"late").unwrap();
        let mut received = [0; 4];
        client.read_exact(&mut received).unwrap();
        assert_eq!(&received, b"late");
        host.close();
    }

    #[test]
    fn the_host_leaving_closes_the_connection_to_the_server() {
        let (listener, port) = listen();
        let host = Host::connect(port).expect_connected();
        let (mut client, _) = listener.accept().unwrap();
        host.close();
        assert_eq!(client.read(&mut [0; 1]).unwrap(), 0);

        // Also after the host's side has ended.
        let host = Host::connect(port).expect_connected();
        let (_client, _) = listener.accept().unwrap();
        host.writer().finish().unwrap();
        host.close();
    }

    /// Sends until neither the server nor anything on the way takes more, and
    /// returns how much was sent.
    fn fill(host: &Host) -> usize {
        let stream = host.reader.get_ref();
        stream.set_write_timeout(Some(STALL * 5)).unwrap();
        let mut sent = 0;
        while host.writer().write_all(&[7; 16 * 1024]).is_ok() {
            sent += 16 * 1024;
        }
        sent
    }

    fn expect_sevens(mut client: &TcpStream, count: usize) {
        client
            .set_read_timeout(Some(Duration::from_secs(10)))
            .unwrap();
        let mut taken = vec![0; count];
        client.read_exact(&mut taken).unwrap();
        assert!(taken.iter().all(|byte| *byte == 7));
    }

    #[test]
    fn the_host_leaving_is_noticed_while_the_server_reads_nothing() {
        let (listener, port) = listen();
        let host = Host::connect(port).expect_connected();
        let (_client, _) = listener.accept().unwrap();
        fill(&host);
        host.close();
    }

    #[test]
    fn a_stalled_server_can_still_answer_and_go_on() {
        let (listener, port) = listen();
        let mut host = Host::connect(port).expect_connected();
        let (mut client, _) = listener.accept().unwrap();
        let sent = fill(&host);
        client.write_all(b"answer").unwrap();
        client.shutdown(Shutdown::Write).unwrap();
        let mut answer = Vec::new();
        ChunkReader::new(&mut host.reader)
            .read_to_end(&mut answer)
            .unwrap();
        assert_eq!(answer, b"answer");
        expect_sevens(&client, sent);
        host.close();
    }

    #[test]
    fn a_stalled_server_can_go_on_reading_while_the_host_reads_nothing() {
        let (listener, port) = listen();
        let host = Host::connect(port).expect_connected();
        let (client, _) = listener.accept().unwrap();
        let mut answering = client.try_clone().unwrap();
        // More than fits on the way, so this ends only when the host leaves.
        let answer = thread::spawn(move || answering.write_all(&vec![1; 32 << 20]));
        let sent = fill(&host);
        expect_sevens(&client, sent);
        host.close();
        assert!(answer.join().unwrap().is_err());
    }

    #[test]
    fn a_probe_never_waits_and_never_splits_a_chunk() {
        let (host, guest) = UnixStream::pair().unwrap();
        let writer = HostWriter::new(File::from(OwnedFd::from(guest)));
        // Far more than fits.
        for _ in 0..100_000 {
            writer.probe().unwrap();
        }
        let reading = thread::spawn(move || {
            let mut received = Vec::new();
            ChunkReader::new(host).read_to_end(&mut received).unwrap();
            received
        });
        let mut chunks = ChunkWriter::new(&writer);
        chunks.write_all(b"answer").unwrap();
        chunks.finish().unwrap();
        assert_eq!(reading.join().unwrap(), b"answer");
        assert!((0..2).any(|_| writer.probe().is_err()));
    }

    #[test]
    fn a_reset_server_cuts_the_host_off_without_an_end() {
        let (listener, port) = listen();
        let mut host = Host::connect(port).expect_connected();
        let (client, _) = listener.accept().unwrap();
        host.writer().write_all(b"unread").unwrap();
        while client.peek(&mut [0; 6]).unwrap() < 6 {}
        // Closing with unread bytes resets a TCP connection.
        drop(client);
        let error = ChunkReader::new(&mut host.reader).read(&mut [0; 1]);
        assert_eq!(error.unwrap_err().kind(), io::ErrorKind::UnexpectedEof);
        host.close();
    }

    #[test]
    fn reports_a_port_nobody_listens_on() {
        let (listener, port) = listen();
        drop(listener);
        let mut host = Host::connect(port);
        assert!(matches!(
            host.reply(),
            Response::PortUnavailable {
                reason: PortFailure::Refused,
                ..
            }
        ));
        assert!(host.reader.fill_buf().unwrap().is_empty());
        host.close();
    }

    #[test]
    fn refuses_connections_over_the_limit_until_one_ends() {
        let connections = PortConnections::new();
        let mut open: Vec<_> = (0..MAX_CONNECTIONS)
            .map(|_| connections.admit().unwrap())
            .collect();
        assert!(matches!(connections.open(1), Err((PortFailure::Busy, _))));
        open.pop();
        assert!(connections.admit().is_some());
    }

    #[test]
    fn reaches_a_server_that_listens_only_on_ipv6() {
        let Ok(listener) = TcpListener::bind("[::1]:0") else {
            return; // no IPv6 on this host
        };
        let host = Host::connect(listener.local_addr().unwrap().port()).expect_connected();
        listener.accept().unwrap();
        host.close();
    }
}
