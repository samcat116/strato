//! Exec sessions over vsock (issue #423, Linux only).
//!
//! A connection whose first request is `exec` becomes a dedicated session for
//! one child process, run in the workload's context: its resolved env (with
//! the request's env merged over it), its cwd (unless the request overrides
//! it), and its uid/gid — no credential overrides in this phase.
//!
//! Two spawn shapes:
//!
//! * **tty**: a PTY pair (`openpty` with the requested winsize). The child
//!   gets the slave as stdin/stdout/stderr in a **new session** (`setsid` +
//!   `TIOCSCTTY`), all output is reported as stream `"stdout"`, and `resize`
//!   maps to `TIOCSWINSZ` on the master.
//! * **non-tty**: three pipes, the child in its **own process group**, with
//!   stdout and stderr reported separately. `resize` is ignored.
//!
//! Lifecycle: `exec_started` after a successful spawn (an `error` line and
//! connection close otherwise) → `output` chunks pumped by reader threads →
//! interleaved host `resize` applied by the connection thread and
//! `stdin`/`stdin_eof` forwarded to a dedicated writer thread (a child that
//! never drains its stdin must not block the connection loop, or it would
//! never observe host disconnect) → child reaped **by PID 1's central reaper**
//! (delivered through the [`ChildRegistry`]) → output pumps drained → one
//! terminal `exec_exit` → connection shutdown. If the host closes the
//! connection before `exec_exit`, the whole process group is SIGKILLed.
//!
//! Responses are written by several threads (output pumps, the exit waiter,
//! the connection thread), so the write half sits behind a mutex and every
//! response goes out as one full line under the lock.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{BufReader, Read, Write};
use std::os::fd::OwnedFd;
use std::os::unix::io::AsRawFd;
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;

use nix::pty::{openpty, Winsize};
use nix::sys::signal::{killpg, Signal};
use nix::unistd::{setsid, Pid};

use strato_sandbox_init::config::merge_env;
use strato_sandbox_init::protocol::{
    decode_base64, decode_request, encode_line, read_request_line, Request, Response,
    DEFAULT_EXEC_COLS, DEFAULT_EXEC_ROWS, DEFAULT_EXEC_TTY,
};

use super::vsock::GuestState;
use super::Credentials;

nix::ioctl_write_int_bad!(tiocsctty, libc::TIOCSCTTY);
nix::ioctl_write_ptr_bad!(tiocswinsz, libc::TIOCSWINSZ, Winsize);

/// The decoded fields of a [`Request::Exec`], handed over by the vsock
/// connection dispatcher.
pub struct ExecRequest {
    pub session_id: Option<String>,
    pub argv: Vec<String>,
    pub env: Option<BTreeMap<String, String>>,
    pub cwd: Option<String>,
    pub tty: Option<bool>,
    pub rows: Option<u16>,
    pub cols: Option<u16>,
}

/// Run one exec session on an established vsock connection. Consumes the
/// connection; never panics — failures are reported as `error` lines (before
/// spawn) or logged to the console (after).
pub fn run_exec_session(
    reader: BufReader<File>,
    writer: File,
    req: ExecRequest,
    state: &GuestState,
    nonce: String,
) {
    let writer = Arc::new(Mutex::new(writer));
    let admission = match IdleAdmission::new(state, req.session_id.clone()) {
        Ok(admission) => admission,
        Err(message) => {
            send_response(&writer, &Response::Error { nonce, message });
            return;
        }
    };
    let result = session(reader, &writer, req, state, &nonce, admission);
    if let Err(message) = result {
        eprintln!("[sandbox-init] exec session failed: {message}");
        send_response(&writer, &Response::Error { nonce, message });
    }
}

/// Everything up to and including the host-input loop. `Err` means the spawn
/// never happened (or the PTY could not be set up) and the caller should send
/// an `error` line.
fn session(
    mut reader: BufReader<File>,
    writer: &Arc<Mutex<File>>,
    req: ExecRequest,
    state: &GuestState,
    nonce: &str,
    mut admission: IdleAdmission,
) -> Result<(), String> {
    let Some((program, args)) = req.argv.split_first() else {
        return Err("exec argv must not be empty".to_string());
    };
    let tty = req.tty.unwrap_or(DEFAULT_EXEC_TTY);
    let rows = req.rows.unwrap_or(DEFAULT_EXEC_ROWS);
    let cols = req.cols.unwrap_or(DEFAULT_EXEC_COLS);

    // Workload context: request env merges OVER the resolved env; cwd
    // defaults to the workload's; uid/gid are the workload's, always.
    // Snapshot under the lock — a warm-start `launch` may replace the
    // process concurrently, and a consistent pre- or post-launch view is
    // all a session needs.
    let workload = state.process.lock().expect("process poisoned").clone();
    let env = merge_env(&workload.env, &req.env.clone().unwrap_or_default());
    let cwd = req
        .cwd
        .clone()
        .filter(|c| !c.is_empty())
        .unwrap_or_else(|| workload.cwd.clone());

    let mut cmd = Command::new(program);
    cmd.args(args)
        .current_dir(&cwd)
        .env_clear()
        .envs(env.iter().filter_map(|kv: &String| kv.split_once('=')));

    // PTY handles (tty mode). Dup the master up front so post-spawn failure
    // modes stay trivial: one dup feeds the output pump, one is the stdin
    // sink, and the original serves TIOCSWINSZ.
    let mut pty_master: Option<OwnedFd> = None;
    let mut pty_master_read: Option<OwnedFd> = None;
    let mut pty_master_write: Option<OwnedFd> = None;
    if tty {
        let ws = Winsize {
            ws_row: rows,
            ws_col: cols,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        let pty = openpty(Some(&ws), None::<&nix::sys::termios::Termios>)
            .map_err(|e| format!("openpty: {e}"))?;
        pty_master_read = Some(
            pty.master
                .try_clone()
                .map_err(|e| format!("dup pty master: {e}"))?,
        );
        pty_master_write = Some(
            pty.master
                .try_clone()
                .map_err(|e| format!("dup pty master: {e}"))?,
        );
        pty_master = Some(pty.master);

        let stdin_slave = pty
            .slave
            .try_clone()
            .map_err(|e| format!("dup pty slave: {e}"))?;
        let stdout_slave = pty
            .slave
            .try_clone()
            .map_err(|e| format!("dup pty slave: {e}"))?;
        cmd.stdin(Stdio::from(stdin_slave))
            .stdout(Stdio::from(stdout_slave))
            .stderr(Stdio::from(pty.slave));
    } else {
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        // Keep disconnect cleanup scoped to this exec's process group.
        cmd.process_group(0);
    }
    let idle_enabled = state.idle.lock().expect("idle poisoned").supported();
    configure_child_pre_exec(&mut cmd, tty, Credentials::of(&workload), move || {
        strato_sandbox_init::idle::join_child(idle_enabled)
    });
    let (mut child, exit_rx) = state
        .children
        .spawn(&mut cmd)
        .map_err(|e| format!("spawn {program}: {e}"))?;
    // Drop the Command now: it still holds the PTY slave Stdio handles, and
    // the master would never report EIO (child gone) while they linger here.
    drop(cmd);

    admission.spawned = true;
    let pid = child.id() as i32;

    if !announce_start(writer, nonce, pid, &exit_rx, &mut admission) {
        return Ok(());
    }

    // Output pumps and the stdin sink.
    let exited = Arc::new(AtomicBool::new(false));
    let mut pumps: Vec<JoinHandle<()>> = Vec::new();
    let stdin_sink: Option<Box<dyn Write + Send>>;
    if tty {
        if let Some(read_half) = pty_master_read.take() {
            pumps.extend(spawn_output_pump(
                "exec-pty-out",
                File::from(read_half),
                "stdout",
                writer.clone(),
                nonce.to_string(),
            ));
        }
        stdin_sink = pty_master_write
            .take()
            .map(|fd| Box::new(File::from(fd)) as Box<dyn Write + Send>);
    } else {
        stdin_sink = child
            .stdin
            .take()
            .map(|s| Box::new(s) as Box<dyn Write + Send>);
        if let Some(out) = child.stdout.take() {
            pumps.extend(spawn_output_pump(
                "exec-stdout",
                out,
                "stdout",
                writer.clone(),
                nonce.to_string(),
            ));
        }
        if let Some(err) = child.stderr.take() {
            pumps.extend(spawn_output_pump(
                "exec-stderr",
                err,
                "stderr",
                writer.clone(),
                nonce.to_string(),
            ));
        }
    }
    // The Child handle has served its purpose (pipes + pid); dropping it does
    // not kill or wait — reaping is the central reaper's job.
    drop(child);

    // Stdin goes through a dedicated writer thread: a child that never drains
    // its stdin would otherwise block write_all on the connection thread once
    // the pipe fills, and that thread must keep reading to observe host
    // disconnect (and reach kill_group below). The channel is unbounded, which
    // is fine — input is interactive and host-paced.
    let mut stdin_tx = stdin_sink.and_then(spawn_stdin_writer);

    spawn_exit_waiter(
        exit_rx,
        pumps,
        exited.clone(),
        writer.clone(),
        nonce.to_string(),
        admission,
    );

    // Host-input loop: stdin/stdin_eof/resize until the host closes the
    // connection or the exit waiter shuts the socket down after exec_exit.
    let mut line = String::new();
    loop {
        line.clear();
        match read_request_line(&mut reader, &mut line) {
            Ok(0) => break,
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
        if line.trim().is_empty() {
            continue;
        }
        match decode_request(&line) {
            Ok(Request::Stdin { data }) => match decode_base64(&data) {
                Ok(bytes) => {
                    if let Some(tx) = stdin_tx.as_ref() {
                        // A send error means the writer thread died on a write
                        // error (already logged there); stop queueing.
                        if tx.send(bytes).is_err() {
                            stdin_tx = None;
                        }
                    }
                }
                Err(e) => eprintln!("[sandbox-init] exec stdin: bad base64: {e}"),
            },
            Ok(Request::StdinEof) => {
                // Dropping the sender lets the writer drain its queue, then
                // drop the sink. Pipe mode: that closes the child's stdin.
                // tty mode: only stops writes (per spec, a permitted no-op).
                stdin_tx = None;
            }
            Ok(Request::Resize { rows, cols }) => {
                if let Some(master) = &pty_master {
                    let ws = Winsize {
                        ws_row: rows,
                        ws_col: cols,
                        ws_xpixel: 0,
                        ws_ypixel: 0,
                    };
                    // SAFETY: TIOCSWINSZ on our own PTY master with a valid
                    // winsize struct.
                    if let Err(e) = unsafe { tiocswinsz(master.as_raw_fd(), &ws) } {
                        eprintln!("[sandbox-init] exec resize: {e}");
                    }
                }
            }
            Ok(_) => {
                eprintln!("[sandbox-init] exec session: request not valid mid-session; ignoring");
            }
            Err(e) => eprintln!("[sandbox-init] exec session: undecodable request: {e}"),
        }
    }

    // Connection over. If the child has not exited, the host went away early:
    // SIGKILL its whole process group (session and group leader == pid for
    // both spawn shapes).
    if !exited.load(Ordering::SeqCst) {
        kill_group(pid);
    }
    Ok(())
}

fn announce_start(
    writer: &Mutex<File>,
    nonce: &str,
    pid: i32,
    exit: &Receiver<i32>,
    admission: &mut IdleAdmission,
) -> bool {
    if send_response(
        writer,
        &Response::ExecStarted {
            nonce: nonce.to_string(),
        },
    ) {
        return true;
    }
    // No exit waiter will be started for this session. Its admission must
    // remain active until PID 1 confirms the child's exit.
    kill_group(pid);
    if exit.recv().is_ok() {
        admission.finish();
    }
    false
}

/// Spawn the dedicated stdin writer thread and hand back its sender. Dropping
/// the sender signals EOF: the thread drains the queue, then drops the sink
/// (closing the child's stdin in pipe mode). A write error is logged and ends
/// the thread — never the session; the sink drops with it. A thread-spawn
/// failure is logged and yields `None` (the session runs without stdin).
fn spawn_stdin_writer(mut sink: Box<dyn Write + Send>) -> Option<Sender<Vec<u8>>> {
    let (tx, rx) = std::sync::mpsc::channel::<Vec<u8>>();
    let spawned = std::thread::Builder::new()
        .name("exec-stdin".to_string())
        .spawn(move || {
            for bytes in rx {
                if let Err(e) = sink.write_all(&bytes).and_then(|_| sink.flush()) {
                    eprintln!("[sandbox-init] exec stdin write: {e}");
                    return;
                }
            }
        });
    match spawned {
        Ok(_) => Some(tx),
        Err(e) => {
            eprintln!("[sandbox-init] exec: spawn stdin writer: {e}");
            None
        }
    }
}

/// Pump one output source into base64 `output` lines. Returns the handle, or
/// nothing when the thread could not be spawned (logged; the child still runs
/// and exec_exit is still delivered, output on this stream is just lost).
fn spawn_output_pump<R: Read + Send + 'static>(
    name: &'static str,
    mut src: R,
    stream: &'static str,
    writer: Arc<Mutex<File>>,
    nonce: String,
) -> Option<JoinHandle<()>> {
    let spawned = std::thread::Builder::new()
        .name(name.to_string())
        .spawn(move || {
            let mut buf = [0u8; 8192];
            loop {
                match src.read(&mut buf) {
                    Ok(0) => return,
                    Ok(n) => {
                        let resp = Response::Output {
                            nonce: nonce.clone(),
                            stream: stream.to_string(),
                            data: strato_sandbox_init::protocol::encode_base64(&buf[..n]),
                        };
                        if !send_response(&writer, &resp) {
                            return; // host gone
                        }
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                    // A PTY master read returns EIO once the last slave fd is
                    // closed (the child exited); either way this stream is over.
                    Err(_) => return,
                }
            }
        });
    match spawned {
        Ok(handle) => Some(handle),
        Err(e) => {
            eprintln!("[sandbox-init] exec: spawn {name} pump: {e}");
            None
        }
    }
}

/// Wait (off-thread) for the reaper to deliver the child's exit code, drain
/// the output pumps, then send the terminal `exec_exit` and shut the
/// connection down (which also unblocks the host-input loop).
fn spawn_exit_waiter(
    exit_rx: Receiver<i32>,
    pumps: Vec<JoinHandle<()>>,
    exited: Arc<AtomicBool>,
    writer: Arc<Mutex<File>>,
    nonce: String,
    mut admission: IdleAdmission,
) {
    let spawned = std::thread::Builder::new()
        .name("exec-wait".to_string())
        .spawn(move || {
            // The registry keeps the sender until it delivers, so a recv error
            // cannot really happen; -1 keeps the session terminating regardless.
            let exit_code = exit_rx.recv().unwrap_or(-1);
            // exec_exit must come after all buffered output has been flushed.
            for pump in pumps {
                let _ = pump.join();
            }
            admission.finish();
            exited.store(true, Ordering::SeqCst);
            send_response(&writer, &Response::ExecExit { nonce, exit_code });
            shutdown_connection(&writer);
        });
    if let Err(e) = spawned {
        // Without the waiter the session cannot terminate cleanly; the host
        // will observe the missing exec_exit and tear the connection down.
        eprintln!("[sandbox-init] exec: spawn exit waiter: {e}");
    }
}

/// Write one response line under the write lock. Returns false when the host
/// is gone (callers stop pumping).
fn send_response(writer: &Mutex<File>, response: &Response) -> bool {
    let line = encode_line(response);
    let mut w = writer.lock().expect("exec writer poisoned");
    w.write_all(line.as_bytes()).and_then(|_| w.flush()).is_ok()
}

/// SIGKILL the exec child's process group. Best effort: the group may already
/// be gone.
fn kill_group(pid: i32) {
    let _ = killpg(Pid::from_raw(pid), Signal::SIGKILL);
}

/// Shut down both halves of the connection socket so every thread blocked on
/// it (notably the host-input loop) unblocks with EOF.
fn shutdown_connection(writer: &Mutex<File>) {
    let w = writer.lock().expect("exec writer poisoned");
    // SAFETY: shutdown(2) on our own connected socket fd.
    unsafe {
        libc::shutdown(w.as_raw_fd(), libc::SHUT_RDWR);
    }
}

/// Admission needs root-owned cgroup access; keep it and the credential drop
/// in one callback so registration order cannot reverse them.
/// `admit` must be async-signal-safe, like the remaining child operations.
pub(super) fn configure_child_pre_exec(
    cmd: &mut Command,
    tty: bool,
    credentials: Credentials,
    admit: impl Fn() -> std::io::Result<()> + Send + Sync + 'static,
) {
    // SAFETY: production admission, terminal setup and credential dropping
    // use only async-signal-safe syscalls in the forked child.
    unsafe {
        cmd.pre_exec(move || {
            admit()?;
            if tty {
                setsid().map_err(std::io::Error::from)?;
                // fd 0 is the PTY slave in a fresh session.
                tiocsctty(0, 0).map_err(std::io::Error::from)?;
            }
            credentials.apply()
        });
    }
}

/// An interrupted spawned exec remains unknown until terminal reaping. A
/// failed waiter never clears the ledger merely because the stream vanished.
pub(super) struct IdleAdmission {
    monitor: Arc<Mutex<strato_sandbox_init::idle::Monitor>>,
    id: Option<u64>,
    pub(super) spawned: bool,
}
impl IdleAdmission {
    pub(super) fn new(state: &GuestState, session: Option<String>) -> Result<Self, String> {
        let mut monitor = state.idle.lock().expect("idle poisoned");
        let id = if monitor.supported() {
            Some(monitor.begin_exec(session)?)
        } else {
            None
        };
        Ok(Self {
            monitor: state.idle.clone(),
            id,
            spawned: false,
        })
    }
    pub(super) fn finish(&mut self) {
        if let Some(id) = self.id.take() {
            self.monitor.lock().expect("idle poisoned").end_exec(id);
        }
    }
}
impl Drop for IdleAdmission {
    fn drop(&mut self) {
        if !self.spawned {
            self.finish();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn disconnect_before_exec_started_releases_admission_after_reaping() {
        use strato_sandbox_init::idle::Monitor;
        let session = "00000000-0000-0000-0000-000000000001".to_string();
        let mut monitor = Monitor::new("test".into(), None);
        let id = monitor.begin_exec(Some(session.clone())).unwrap();
        let monitor = Arc::new(Mutex::new(monitor));
        let mut admission = IdleAdmission {
            monitor: monitor.clone(),
            id: Some(id),
            spawned: true,
        };
        let (host, guest) = std::os::unix::net::UnixStream::pair().unwrap();
        drop(host);
        let writer = Mutex::new(File::from(OwnedFd::from(guest)));
        let registry = crate::linux::reaper::ChildRegistry::new();
        let (child, exit) = registry
            .spawn(Command::new("/bin/sleep").arg("5").process_group(0))
            .unwrap();
        let pid = child.id() as i32;
        std::thread::scope(|scope| {
            let announcement =
                scope.spawn(move || announce_start(&writer, "n", pid, &exit, &mut admission));
            registry.reap_killed_exec(pid, || {
                monitor
                    .lock()
                    .unwrap()
                    .begin_exec(Some(session.clone()))
                    .is_err()
            });
            assert!(!announcement.join().unwrap());
        });
        assert!(monitor.lock().unwrap().begin_exec(Some(session)).is_ok());
    }

    #[test]
    #[ignore = "requires isolated root with SETUID/SETGID capabilities"]
    fn nonroot_exec_admission_precedes_credentials_without_pty() {
        verify_nonroot_admission(false);
    }

    #[test]
    #[ignore = "requires isolated root with SETUID/SETGID capabilities"]
    fn nonroot_exec_admission_precedes_credentials_with_pty() {
        verify_nonroot_admission(true);
    }

    fn verify_nonroot_admission(tty: bool) {
        assert_eq!(unsafe { libc::geteuid() }, 0);
        let path = if tty {
            "/tmp/strato-exec-root-admission-pty"
        } else {
            "/tmp/strato-exec-root-admission-pipe"
        };
        {
            std::fs::write(path, b"").unwrap();
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
            let mut cmd = Command::new("/bin/sh");
            cmd.args([
                "-c",
                "test $(id -u) = 65534 && test \"$(id -G)\" = '65534 7 8'",
            ]);
            let master = if tty {
                let pty = openpty(None, None::<&nix::sys::termios::Termios>).unwrap();
                cmd.stdin(Stdio::from(pty.slave.try_clone().unwrap()))
                    .stdout(Stdio::from(pty.slave.try_clone().unwrap()))
                    .stderr(Stdio::from(pty.slave));
                Some(pty.master)
            } else {
                cmd.process_group(0);
                None
            };
            let credentials = Credentials::new(65534, 65534, &[7, 8]);
            configure_child_pre_exec(&mut cmd, tty, credentials, move || {
                // Surrogate for root-owned cgroup.procs, using fork-safe syscalls.
                unsafe {
                    let fd = libc::open(
                        if tty {
                            b"/tmp/strato-exec-root-admission-pty\0".as_ptr().cast()
                        } else {
                            b"/tmp/strato-exec-root-admission-pipe\0".as_ptr().cast()
                        },
                        libc::O_WRONLY,
                    );
                    if fd < 0 {
                        return Err(std::io::Error::last_os_error());
                    }
                    let wrote = libc::write(fd, b"admitted".as_ptr().cast(), 8);
                    let error = std::io::Error::last_os_error();
                    libc::close(fd);
                    if wrote != 8 {
                        return Err(error);
                    }
                    Ok(())
                }
            });
            let status = cmd.status().unwrap();
            assert!(status.success(), "tty={tty}: {status}");
            assert_eq!(std::fs::read(path).unwrap(), b"admitted");
            drop(master);
            std::fs::remove_file(path).unwrap();
        }
    }
}
