//! Forwards Workload API clients in the guest to the host's identity channel.
//!
//! Shared by the `strato-guest-identity` VM daemon and the sandbox init. The
//! forwarder holds no credential and caches nothing: each accepted client gets
//! its own host connection, so when the host closes that connection or refuses
//! a new one, the guest has stopped serving.
//!
//! Plain threads and libc only, because it also runs inside the initramfs.

use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::mem;
use std::net::Shutdown;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::Duration;

use crate::identity_channel::{
    open_channel, ChannelOpen, ChannelReply, ChannelRole, GUEST_IDENTITY_VSOCK_PORT,
};

/// Clients served at once. The host allows 32 connections per guest, and a VM
/// daemon's presence connection is one of them.
pub const MAX_CLIENTS: usize = 31;

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const PUMP_BUFFER_BYTES: usize = 16 * 1024;

/// Opens a connection to the host's identity port. Injected so tests can stand
/// in a Unix socket for the hypervisor.
pub trait Dial: Send + Sync + 'static {
    fn dial(&self) -> io::Result<HostStream>;
}

impl<F: Fn() -> io::Result<HostStream> + Send + Sync + 'static> Dial for F {
    fn dial(&self) -> io::Result<HostStream> {
        self()
    }
}

/// A connected stream socket of any family.
#[derive(Debug)]
pub struct HostStream(OwnedFd);

impl From<OwnedFd> for HostStream {
    fn from(fd: OwnedFd) -> Self {
        Self(fd)
    }
}

impl HostStream {
    fn set_timeouts(&self, timeout: Option<Duration>) -> io::Result<()> {
        let timeout = timeout.unwrap_or_default();
        let value = libc::timeval {
            tv_sec: timeout.as_secs() as _,
            tv_usec: timeout.subsec_micros() as _,
        };
        for option in [libc::SO_RCVTIMEO, libc::SO_SNDTIMEO] {
            // SAFETY: `value` is a live timeval of the size passed.
            check(unsafe {
                libc::setsockopt(
                    self.0.as_raw_fd(),
                    libc::SOL_SOCKET,
                    option,
                    &value as *const libc::timeval as *const libc::c_void,
                    mem::size_of::<libc::timeval>() as libc::socklen_t,
                )
            })?;
        }
        Ok(())
    }
}

impl Read for HostStream {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        read_fd(self.0.as_raw_fd(), buffer)
    }
}

impl Write for HostStream {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        write_fd(self.0.as_raw_fd(), bytes)
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Dial the host over AF_VSOCK.
pub fn dial_host() -> io::Result<HostStream> {
    // SAFETY: socket(2) returns a new descriptor owned here, and connect(2)
    // reads a fully initialized sockaddr_vm of the size passed.
    unsafe {
        let raw = check(libc::socket(
            libc::AF_VSOCK,
            libc::SOCK_STREAM | libc::SOCK_CLOEXEC,
            0,
        ))?;
        let socket = OwnedFd::from_raw_fd(raw);
        let mut address: libc::sockaddr_vm = mem::zeroed();
        address.svm_family = libc::AF_VSOCK as libc::sa_family_t;
        address.svm_cid = libc::VMADDR_CID_HOST;
        address.svm_port = GUEST_IDENTITY_VSOCK_PORT;
        check(libc::connect(
            socket.as_raw_fd(),
            &address as *const libc::sockaddr_vm as *const libc::sockaddr,
            mem::size_of::<libc::sockaddr_vm>() as libc::socklen_t,
        ))?;
        Ok(HostStream(socket))
    }
}

/// Why a connection to the host is not usable.
#[derive(Debug)]
pub enum OpenError {
    /// Nothing answered: the host agent is down, restarting, or too old to
    /// serve the identity channel.
    Unreachable(io::Error),
    /// The host answered with something other than this protocol, or stopped
    /// part-way through the handshake.
    Handshake(io::Error),
    /// The host understood the request and declined it.
    Refused(ChannelReply),
}

impl std::fmt::Display for OpenError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Unreachable(error) => {
                write!(formatter, "host identity service unreachable: {error}")
            }
            Self::Handshake(error) => {
                write!(formatter, "host identity handshake failed: {error}")
            }
            Self::Refused(ChannelReply::Refused { reason, message }) if message.is_empty() => {
                write!(formatter, "host refused the identity channel: {reason:?}")
            }
            Self::Refused(ChannelReply::Refused { reason, message }) => write!(
                formatter,
                "host refused the identity channel: {reason:?}: {}",
                message.escape_debug()
            ),
            Self::Refused(ChannelReply::Ready) => write!(formatter, "host is ready"),
        }
    }
}

/// Dial the host and complete the handshake for `role`.
pub fn open_host(dial: &dyn Dial, role: ChannelRole) -> Result<HostStream, OpenError> {
    handshake(dial.dial().map_err(OpenError::Unreachable)?, role)
}

fn handshake(mut host: HostStream, role: ChannelRole) -> Result<HostStream, OpenError> {
    let reply = host
        .set_timeouts(Some(HANDSHAKE_TIMEOUT))
        .and_then(|()| open_channel(&mut host, &ChannelOpen::new(role)))
        .map_err(OpenError::Handshake)?;
    match reply {
        ChannelReply::Ready => {
            host.set_timeouts(None).map_err(OpenError::Handshake)?;
            Ok(host)
        }
        refused => Err(OpenError::Refused(refused)),
    }
}

/// A running forwarder. Dropping it leaves it running; call [`Self::stop`].
pub struct Forwarder {
    listener: Arc<UnixListener>,
    sessions: Arc<Sessions>,
    accepting: JoinHandle<io::Result<()>>,
    socket_path: Option<PathBuf>,
}

impl Forwarder {
    /// Bind `path` and start serving on it. Every process in the guest shares
    /// the workload's one identity, so the socket is open to all of them.
    ///
    /// A socket left by an earlier process is replaced. One that something is
    /// still listening on is not, and fails with `AddrInUse`.
    pub fn start(path: &Path, dial: Arc<dyn Dial>, log: fn(&str)) -> io::Result<Self> {
        if let Some(directory) = path.parent() {
            std::fs::create_dir_all(directory)?;
        }
        let listener = match UnixListener::bind(path) {
            Err(error)
                if error.kind() == io::ErrorKind::AddrInUse
                    && UnixStream::connect(path).is_err() =>
            {
                std::fs::remove_file(path)?;
                UnixListener::bind(path)?
            }
            bound => bound?,
        };
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o666))?;
        let mut forwarder = Self::with_listener(listener, dial, log)?;
        forwarder.socket_path = Some(path.to_path_buf());
        Ok(forwarder)
    }

    /// Serve on a socket that someone else created and owns. `log` receives a
    /// line when the state of the host side changes, not one per client:
    /// clients retry on their own for as long as an outage lasts.
    pub fn with_listener(
        listener: UnixListener,
        dial: Arc<dyn Dial>,
        log: fn(&str),
    ) -> io::Result<Self> {
        let listener = Arc::new(listener);
        let sessions = Arc::new(Sessions::default());
        let accepting = {
            let (listener, sessions) = (Arc::clone(&listener), Arc::clone(&sessions));
            std::thread::Builder::new()
                .name("identity-accept".to_string())
                .spawn(move || accept_clients(&listener, &sessions, &dial, log))?
        };
        Ok(Self {
            listener,
            sessions,
            accepting,
            socket_path: None,
        })
    }

    /// Block for as long as clients can be accepted.
    pub fn wait(self) -> io::Result<()> {
        join(self.accepting)
    }

    /// Stop accepting, remove the socket this forwarder created, and end every
    /// client. No connection, to a client or to the host, is left when this
    /// returns.
    pub fn stop(self) -> io::Result<()> {
        self.sessions.lock().stopping = true;
        // SAFETY: shutdown(2) on a listener this value keeps open. It wakes
        // the blocked accept(2), which then sees `stopping`.
        check(unsafe { libc::shutdown(self.listener.as_raw_fd(), libc::SHUT_RDWR) })?;
        let accepted = join(self.accepting);
        self.sessions.end_all();
        match self.socket_path.map(std::fs::remove_file) {
            Some(Err(error)) if error.kind() != io::ErrorKind::NotFound => Err(error),
            _ => accepted,
        }
    }
}

fn join(thread: JoinHandle<io::Result<()>>) -> io::Result<()> {
    thread.join().unwrap_or_else(|_| {
        Err(io::Error::new(
            io::ErrorKind::Other,
            "accept thread panicked",
        ))
    })
}

fn accept_clients(
    listener: &UnixListener,
    sessions: &Arc<Sessions>,
    dial: &Arc<dyn Dial>,
    log: fn(&str),
) -> io::Result<()> {
    let last_failure = Arc::new(Mutex::new(None::<String>));
    loop {
        let accepted = listener.accept();
        if sessions.lock().stopping {
            return Ok(());
        }
        let client = match accepted {
            Ok((client, _)) => client,
            Err(error) => match error.raw_os_error() {
                Some(libc::EINTR | libc::ECONNABORTED) => continue,
                // Out of descriptors or memory. Existing clients finishing is
                // what frees them, so wait instead of spinning on accept.
                Some(libc::EMFILE | libc::ENFILE | libc::ENOBUFS | libc::ENOMEM) => {
                    log(&format!("cannot accept a client yet: {error}"));
                    std::thread::sleep(Duration::from_secs(1));
                    continue;
                }
                _ => return Err(error),
            },
        };
        let session = match Session::begin(sessions, &client) {
            Ok(session) => session,
            Err(error) => {
                log(&format!("refused a client: {error}"));
                continue;
            }
        };
        let dial = Arc::clone(dial);
        let last_failure = Arc::clone(&last_failure);
        let spawned = std::thread::Builder::new()
            .name("identity-client".to_string())
            .stack_size(128 * 1024)
            .spawn(move || {
                // Declared before the host connection, so it is dropped after
                // it: the session is over only once both sides are closed.
                let session = session;
                let client = client;
                let host = dial
                    .dial()
                    .and_then(|host| session.attach(&host).map(|()| host))
                    .map_err(OpenError::Unreachable)
                    .and_then(|host| handshake(host, ChannelRole::Stream));
                if session.sessions.lock().stopping {
                    return;
                }
                report_change(&last_failure, host.as_ref().err(), log);
                if let Ok(host) = host {
                    // Either side going away is how every stream ends.
                    let _ = pump(&client, &host);
                }
            });
        if let Err(error) = spawned {
            log(&format!("cannot start a client thread: {error}"));
        }
    }
}

fn report_change(last: &Mutex<Option<String>>, error: Option<&OpenError>, log: fn(&str)) {
    let current = error.map(ToString::to_string);
    let mut last = last.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if *last != current {
        log(current.as_deref().unwrap_or("serving clients again"));
        *last = current;
    }
}

/// The clients being served, so that [`Forwarder::stop`] can end them.
#[derive(Default)]
struct Sessions {
    state: Mutex<SessionState>,
    changed: Condvar,
}

#[derive(Default)]
struct SessionState {
    stopping: bool,
    next_id: u64,
    /// Duplicates of each session's sockets. shutdown(2) acts on the
    /// connection rather than the descriptor, so ending one through a
    /// duplicate cannot race the session closing its own.
    live: HashMap<u64, Vec<OwnedFd>>,
}

impl Sessions {
    fn lock(&self) -> MutexGuard<'_, SessionState> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn end_all(&self) {
        let mut state = self.lock();
        state.stopping = true;
        for socket in state.live.values().flatten() {
            // SAFETY: shutdown(2) on a descriptor the map owns.
            unsafe { libc::shutdown(socket.as_raw_fd(), libc::SHUT_RDWR) };
        }
        while !state.live.is_empty() {
            state = self
                .changed
                .wait(state)
                .unwrap_or_else(|poisoned| poisoned.into_inner());
        }
    }
}

/// One client's entry in [`Sessions`], removed when dropped.
struct Session {
    sessions: Arc<Sessions>,
    id: u64,
}

impl Session {
    fn begin(sessions: &Arc<Sessions>, client: &UnixStream) -> io::Result<Self> {
        let client = OwnedFd::from(client.try_clone()?);
        let mut state = sessions.lock();
        if state.live.len() >= MAX_CLIENTS {
            return Err(io::Error::new(
                io::ErrorKind::Other,
                format!("{MAX_CLIENTS} are already connected"),
            ));
        }
        let id = state.next_id;
        state.next_id += 1;
        state.live.insert(id, vec![client]);
        Ok(Self {
            sessions: Arc::clone(sessions),
            id,
        })
    }

    /// Record the host connection. Fails once the forwarder is stopping,
    /// because `end_all` may already have passed this session.
    fn attach(&self, host: &HostStream) -> io::Result<()> {
        let host = host.0.try_clone()?;
        let mut state = self.sessions.lock();
        if state.stopping {
            return Err(io::Error::new(io::ErrorKind::Other, "stopping"));
        }
        if let Some(sockets) = state.live.get_mut(&self.id) {
            sockets.push(host);
        }
        Ok(())
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.sessions.lock().live.remove(&self.id);
        self.sessions.changed.notify_all();
    }
}

/// One direction of a connection: bytes read from `from`, not yet written to
/// `to`.
struct Flow {
    from: RawFd,
    to: RawFd,
    buffer: Box<[u8]>,
    start: usize,
    end: usize,
    /// `from` has ended.
    ended: bool,
    /// The end has been passed on, or `to` can no longer take anything.
    finished: bool,
}

impl Flow {
    fn new(from: RawFd, to: RawFd) -> Self {
        Self {
            from,
            to,
            buffer: vec![0; PUMP_BUFFER_BYTES].into_boxed_slice(),
            start: 0,
            end: 0,
            ended: false,
            finished: false,
        }
    }

    fn wants_read(&self) -> bool {
        !self.ended && !self.finished && self.start == self.end
    }

    fn wants_write(&self) -> bool {
        !self.finished && self.start < self.end
    }

    /// Move what can be moved without blocking.
    fn advance(&mut self) -> io::Result<()> {
        if self.wants_read() {
            match read_fd(self.from, &mut self.buffer) {
                Ok(0) => self.ended = true,
                Ok(count) => (self.start, self.end) = (0, count),
                Err(error) if is_retry(&error) => {}
                Err(error) => return Err(error),
            }
        }
        while self.wants_write() {
            match write_fd(self.to, &self.buffer[self.start..self.end]) {
                Ok(count) => self.start += count,
                Err(error) if is_retry(&error) => return Ok(()),
                // `to` stopped listening. That ends this direction only: a
                // host that refuses a call and closes may still have its
                // answer queued the other way.
                Err(_) => self.finished = true,
            }
        }
        if self.ended && !self.finished {
            self.finished = true;
            // SAFETY: shutdown(2) on a descriptor the pump keeps open. A peer
            // that already closed both ways returns ENOTCONN, which is fine.
            unsafe { libc::shutdown(self.to, libc::SHUT_WR) };
        }
        Ok(())
    }
}

/// Copy bytes both ways until both directions have ended or either side fails.
fn pump(client: &UnixStream, host: &HostStream) -> io::Result<()> {
    let (client_fd, host_fd) = (client.as_raw_fd(), host.0.as_raw_fd());
    set_nonblocking(client_fd)?;
    set_nonblocking(host_fd)?;
    let mut outbound = Flow::new(client_fd, host_fd);
    let mut inbound = Flow::new(host_fd, client_fd);

    // The host closing its side ends the session even if the client has more
    // to say: that is how the host withdraws an identity.
    while !inbound.finished {
        let mut polled = [
            poll_entry(client_fd, &outbound, &inbound),
            poll_entry(host_fd, &inbound, &outbound),
        ];
        // poll reports a hang-up even when no event was asked for, so a host
        // that is done while the client is still reading would spin here. The
        // client stays watched: its hang-up ends the session.
        if polled[1].events == 0 {
            polled[1].fd = -1;
        }
        // SAFETY: `polled` is a live array of the length passed.
        let ready = unsafe { libc::poll(polled.as_mut_ptr(), polled.len() as libc::nfds_t, -1) };
        if ready < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error);
        }
        // A client that hung up can receive nothing more, so the host stream
        // must not outlive it.
        if polled[0].revents & (libc::POLLHUP | libc::POLLERR) != 0 {
            break;
        }
        outbound.advance()?;
        inbound.advance()?;
    }
    let _ = client.shutdown(Shutdown::Both);
    Ok(())
}

/// Poll `fd` for what `reads` (from it) and `writes` (to it) still need.
fn poll_entry(fd: RawFd, reads: &Flow, writes: &Flow) -> libc::pollfd {
    let mut events = 0;
    if reads.wants_read() {
        events |= libc::POLLIN;
    }
    if writes.wants_write() {
        events |= libc::POLLOUT;
    }
    libc::pollfd {
        fd,
        events,
        revents: 0,
    }
}

fn set_nonblocking(fd: RawFd) -> io::Result<()> {
    // SAFETY: fcntl(2) flag access on a descriptor the caller keeps open.
    unsafe {
        let flags = check(libc::fcntl(fd, libc::F_GETFL))?;
        check(libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK))?;
    }
    Ok(())
}

fn is_retry(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
    )
}

fn read_fd(fd: RawFd, buffer: &mut [u8]) -> io::Result<usize> {
    // SAFETY: recv(2) writes at most `buffer.len()` bytes into a live buffer.
    let count = unsafe { libc::recv(fd, buffer.as_mut_ptr().cast(), buffer.len(), 0) };
    usize::try_from(count).map_err(|_| io::Error::last_os_error())
}

fn write_fd(fd: RawFd, bytes: &[u8]) -> io::Result<usize> {
    // SAFETY: send(2) reads at most `bytes.len()` bytes from a live buffer.
    // MSG_NOSIGNAL keeps a vanished peer an error instead of a SIGPIPE.
    let count = unsafe { libc::send(fd, bytes.as_ptr().cast(), bytes.len(), libc::MSG_NOSIGNAL) };
    usize::try_from(count).map_err(|_| io::Error::last_os_error())
}

fn check(result: libc::c_int) -> io::Result<libc::c_int> {
    if result < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::identity_channel::RefusalReason;
    use std::io::BufRead;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::mpsc;
    use std::time::Instant;

    struct TestDirectory(PathBuf);

    impl TestDirectory {
        fn new() -> Self {
            static NEXT: AtomicUsize = AtomicUsize::new(0);
            let path = std::env::temp_dir().join(format!(
                "strato-forwarder-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TestDirectory {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn unix_dialer(path: &Path) -> Arc<dyn Dial> {
        let path = path.to_path_buf();
        Arc::new(move || UnixStream::connect(&path).map(|stream| HostStream(OwnedFd::from(stream))))
    }

    /// Runs a forwarder whose host is `host`, called once per connection with
    /// the opening line already read. Returns the guest-side socket path.
    fn forwarder(
        directory: &TestDirectory,
        host: impl Fn(UnixStream) + Send + Sync + Clone + 'static,
    ) -> PathBuf {
        let guest_path = directory.0.join("agent.sock");
        start_forwarder(directory, &guest_path, host);
        guest_path
    }

    fn start_forwarder(
        directory: &TestDirectory,
        guest_path: &Path,
        host: impl Fn(UnixStream) + Send + Sync + Clone + 'static,
    ) -> Forwarder {
        let host_path = directory.0.join("host.sock");
        let host_listener = UnixListener::bind(&host_path).unwrap();
        std::thread::spawn(move || {
            for stream in host_listener.incoming() {
                let (mut stream, host) = (stream.unwrap(), host.clone());
                std::thread::spawn(move || {
                    let mut byte = [0u8];
                    while stream.read_exact(&mut byte).is_ok() && byte[0] != b'\n' {}
                    host(stream);
                });
            }
        });
        Forwarder::start(guest_path, unix_dialer(&host_path), |_| {}).unwrap()
    }

    fn connect(path: &Path) -> UnixStream {
        let stream = UnixStream::connect(path).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(10)))
            .unwrap();
        stream
    }

    const READY: &[u8] = b"{\"type\":\"ready\"}\n";

    #[test]
    fn large_transfers_survive_both_ways_with_a_slow_reader() {
        let directory = TestDirectory::new();
        let guest = forwarder(&directory, |mut stream| {
            stream.write_all(READY).unwrap();
            let mut received = Vec::new();
            stream.read_to_end(&mut received).unwrap();
            stream.write_all(&received).unwrap();
        });
        let sent: Vec<u8> = (0..3_000_000u32).map(|n| (n % 251) as u8).collect();
        let mut client = connect(&guest);
        client.write_all(&sent).unwrap();
        // The half-close has to reach the host, or it never starts answering.
        client.shutdown(Shutdown::Write).unwrap();
        std::thread::sleep(Duration::from_millis(100));
        let mut received = Vec::new();
        client.read_to_end(&mut received).unwrap();
        assert!(received == sent);
    }

    #[test]
    fn a_host_push_reaches_a_client_that_sends_nothing() {
        let directory = TestDirectory::new();
        let guest = forwarder(&directory, |mut stream| {
            stream.write_all(READY).unwrap();
            for update in ["first\n", "rotated\n"] {
                stream.write_all(update.as_bytes()).unwrap();
                std::thread::sleep(Duration::from_millis(50));
            }
        });
        let lines: Vec<String> = io::BufReader::new(connect(&guest))
            .lines()
            .map(Result::unwrap)
            .collect();
        assert_eq!(lines, ["first", "rotated"]);
    }

    #[test]
    fn the_host_withdrawing_ends_a_client_that_keeps_its_side_open() {
        let directory = TestDirectory::new();
        let guest = forwarder(&directory, |mut stream| stream.write_all(READY).unwrap());
        let mut client = connect(&guest);
        assert_eq!(client.read(&mut [0; 8]).unwrap(), 0);
    }

    #[test]
    fn a_client_going_away_closes_its_host_connection() {
        let directory = TestDirectory::new();
        let (closed, host_closed) = mpsc::channel();
        let guest = forwarder(&directory, move |mut stream| {
            stream.write_all(READY).unwrap();
            stream.write_all(b"x").unwrap();
            let mut rest = Vec::new();
            let _ = stream.read_to_end(&mut rest);
            closed.send(()).unwrap();
        });
        let mut client = connect(&guest);
        client.read_exact(&mut [0]).unwrap();
        drop(client);
        host_closed.recv_timeout(Duration::from_secs(10)).unwrap();
    }

    #[test]
    fn a_refused_client_gets_no_bytes_and_a_later_one_is_served() {
        let directory = TestDirectory::new();
        let refusals = Arc::new(AtomicUsize::new(0));
        let seen = Arc::clone(&refusals);
        let guest = forwarder(&directory, move |mut stream| {
            if seen.fetch_add(1, Ordering::SeqCst) == 0 {
                stream
                    .write_all(b"{\"type\":\"refused\",\"reason\":\"disabled\"}\nleak")
                    .unwrap();
            } else {
                stream.write_all(READY).unwrap();
                stream.write_all(b"served").unwrap();
            }
        });
        let mut received = String::new();
        connect(&guest).read_to_string(&mut received).unwrap();
        assert_eq!(received, "");
        connect(&guest).read_to_string(&mut received).unwrap();
        assert_eq!(received, "served");
    }

    #[test]
    fn a_stalled_client_does_not_hold_the_forwarder_in_a_busy_loop() {
        let directory = TestDirectory::new();
        let guest = forwarder(&directory, |mut stream| {
            stream.write_all(READY).unwrap();
            // More than the socket buffers hold, then gone.
            let _ = stream.write_all(&vec![7; 400_000]);
        });
        let mut client = connect(&guest);
        std::thread::sleep(Duration::from_millis(200));
        let before = client_cpu_ticks();
        std::thread::sleep(Duration::from_millis(500));
        let spent = client_cpu_ticks()
            .iter()
            .filter_map(|(thread, ticks)| Some(ticks - before.get(thread)?))
            .max()
            .expect("a thread still serves the client");
        let mut received = Vec::new();
        client.read_to_end(&mut received).unwrap();
        assert_eq!(received.len(), 400_000);
        // SAFETY: sysconf(3) only reads a constant.
        let second = unsafe { libc::sysconf(libc::_SC_CLK_TCK) } as u64;
        assert!(spent < second / 4, "spent {spent} of {second} ticks/s");
    }

    /// CPU ticks used so far by each thread that serves a client. The time of
    /// the whole process would include the tests that run beside this one.
    fn client_cpu_ticks() -> HashMap<PathBuf, u64> {
        let mut ticks = HashMap::new();
        for thread in std::fs::read_dir("/proc/self/task").unwrap().flatten() {
            // Those tests also end threads while this reads.
            let Ok(stat) = std::fs::read_to_string(thread.path().join("stat")) else {
                continue;
            };
            let (name, fields) = stat.rsplit_once(')').unwrap();
            if name.ends_with("(identity-client") {
                // utime and stime, fields 14 and 15 in proc_pid_stat(5).
                let used = fields.split_whitespace().skip(11).take(2);
                let used = used.map(|field| field.parse::<u64>().unwrap());
                ticks.insert(thread.path(), used.sum());
            }
        }
        ticks
    }

    #[test]
    fn failures_to_open_are_told_apart() {
        let directory = TestDirectory::new();
        let path = directory.0.join("host.sock");
        let dial = unix_dialer(&path);
        assert!(matches!(
            open_host(dial.as_ref(), ChannelRole::Presence),
            Err(OpenError::Unreachable(_))
        ));

        let listener = UnixListener::bind(&path).unwrap();
        let host = std::thread::spawn(move || {
            for reply in [
                &b""[..],
                &b"{\"type\":\"refused\",\"reason\":\"unsupported_version\"}\n"[..],
            ] {
                let (stream, _) = listener.accept().unwrap();
                let mut open = String::new();
                let mut reader = io::BufReader::new(stream);
                reader.read_line(&mut open).unwrap();
                assert!(open.contains("\"role\":\"presence\""));
                reader.into_inner().write_all(reply).unwrap();
            }
        });
        assert!(matches!(
            open_host(dial.as_ref(), ChannelRole::Presence),
            Err(OpenError::Handshake(_))
        ));
        assert!(matches!(
            open_host(dial.as_ref(), ChannelRole::Presence),
            Err(OpenError::Refused(ChannelReply::Refused {
                reason: RefusalReason::UnsupportedVersion,
                ..
            }))
        ));
        host.join().unwrap();
    }

    #[test]
    fn clients_over_the_limit_are_closed_until_one_leaves() {
        let directory = TestDirectory::new();
        let guest = forwarder(&directory, |mut stream| {
            stream.write_all(READY).unwrap();
            stream.write_all(b"x").unwrap();
            let _ = stream.read_to_end(&mut Vec::new());
        });
        let served = |client: &mut UnixStream| client.read(&mut [0]).unwrap() == 1;
        let mut clients: Vec<UnixStream> = (0..MAX_CLIENTS).map(|_| connect(&guest)).collect();
        assert!(clients.iter_mut().all(served));
        assert!(!served(&mut connect(&guest)));

        clients.pop();
        let deadline = Instant::now() + Duration::from_secs(10);
        while !served(&mut connect(&guest)) {
            assert!(Instant::now() < deadline, "the slot was never returned");
        }
    }

    #[test]
    fn stop_leaves_no_connection_or_socket_and_start_works_again() {
        let directory = TestDirectory::new();
        let guest = directory.0.join("nested/agent.sock");
        let connected = Arc::new(AtomicUsize::new(0));
        let count = Arc::clone(&connected);
        let host = move |mut stream: UnixStream| {
            count.fetch_add(1, Ordering::SeqCst);
            if stream.write_all(READY).is_ok() && stream.write_all(b"x").is_ok() {
                let _ = stream.read_to_end(&mut Vec::new());
            }
            count.fetch_sub(1, Ordering::SeqCst);
        };
        let running = start_forwarder(&directory, &guest, host);
        let mode = std::fs::metadata(&guest).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o666);

        let mut clients: Vec<UnixStream> = (0..5).map(|_| connect(&guest)).collect();
        for client in &mut clients {
            client.read_exact(&mut [0]).unwrap();
        }
        assert_eq!(connected.load(Ordering::SeqCst), 5);

        let sessions = Arc::clone(&running.sessions);
        running.stop().unwrap();
        assert!(sessions.lock().live.is_empty());
        assert!(!guest.exists());
        for client in &mut clients {
            assert_eq!(client.read(&mut [0]).unwrap(), 0);
        }

        let dial = unix_dialer(&directory.0.join("host.sock"));
        let again = Forwarder::start(&guest, dial, |_| {}).unwrap();
        connect(&guest).read_exact(&mut [0]).unwrap();
        again.stop().unwrap();
    }

    #[test]
    fn stop_does_not_wait_for_a_host_that_never_answers() {
        let directory = TestDirectory::new();
        let guest = directory.0.join("agent.sock");
        let (reached, handshaking) = mpsc::channel();
        let running = start_forwarder(&directory, &guest, move |mut stream| {
            reached.send(()).unwrap();
            let _ = stream.read_to_end(&mut Vec::new());
        });
        let _client = connect(&guest);
        handshaking.recv_timeout(Duration::from_secs(10)).unwrap();
        let started = Instant::now();
        running.stop().unwrap();
        assert!(started.elapsed() < HANDSHAKE_TIMEOUT / 2);
    }

    #[test]
    fn start_replaces_a_dead_socket_but_not_one_in_use() {
        let directory = TestDirectory::new();
        let path = directory.0.join("agent.sock");
        let owner = UnixListener::bind(&path).unwrap();
        let dial = unix_dialer(&directory.0.join("host.sock"));
        let refused = Forwarder::start(&path, Arc::clone(&dial), |_| {}).err();
        assert_eq!(refused.unwrap().kind(), io::ErrorKind::AddrInUse);

        drop(owner);
        Forwarder::start(&path, dial, |_| {})
            .unwrap()
            .stop()
            .unwrap();
    }

    #[test]
    fn a_vsock_dial_without_a_host_fails_promptly() {
        let started = Instant::now();
        assert!(dial_host().is_err());
        assert!(started.elapsed() < Duration::from_secs(10));
    }
}
