//! The vsock control agent (Linux only).
//!
//! Listens on `AF_VSOCK` for the host (issue #421) and serves the v2 control
//! surface (issue #423) with one thread per connection, so control polls keep
//! working while exec sessions and log streams are active. The connection's
//! **first decoded request determines its role**:
//!
//! * `ping` / `get_status` — a request/response control connection that may
//!   serve many requests, exactly as v1 did;
//! * `exec` — a dedicated exec session (see [`super::exec`]);
//! * `stream_logs` — a dedicated workload-log follow stream (see
//!   [`super::logs`]);
//! * `connect_port` — bytes to and from a server on the guest's loopback
//!   interface (see [`strato_sandbox_init::port_forwarder`]);
//! * `write_files` / `read_files` — one file transfer (see [`super::files`]).
//!
//! Status is read from a shared [`SharedStatus`] the reaper updates, so a
//! `get_status` after the workload has ended returns its exit code. The
//! listener is intentionally simple and idempotent — it can be re-created
//! after a snapshot/resume (phase 4) and every control response carries the
//! sandbox identity + boot nonce so the host can confirm which generation it
//! reached.

use std::io::{BufReader, Write};
use std::mem;
use std::os::fd::{FromRawFd, OwnedFd};
use std::os::unix::io::AsRawFd;
use std::path::Path;
use std::sync::{Arc, Mutex};

use strato_sandbox_init::config::{
    self, ImageConfig, NetworkConfig, ProcessOverrides, ResolvedProcess,
};
use strato_sandbox_init::identity_channel::WORKLOAD_API_SOCKET_PATH;
use strato_sandbox_init::identity_forwarder::{dial_host, Forwarder};
use strato_sandbox_init::logbuf::LogBuffer;
use strato_sandbox_init::port_forwarder::PortConnections;
use strato_sandbox_init::protocol::{
    decode_request, encode_line, read_request_line, PortFailure, Request, Response, WorkloadState,
    CONNECT_PORT_CAPABILITY, FILE_TRANSFER_CAPABILITY, IDENTITY_PROTOCOL_VERSION,
    RNG_RESEED_CAPABILITY,
};

use super::exec::{self, ExecRequest, IdleAdmission};
use super::files;
use super::logs;
use super::reaper::ChildRegistry;

/// Workload lifecycle state shared between the reaper (writer) and the vsock
/// agent (reader).
#[derive(Debug, Clone)]
pub struct Status {
    pub sandbox_id: String,
    pub nonce: String,
    pub state: WorkloadState,
    pub exit_code: Option<i32>,
}

pub type SharedStatus = Arc<Mutex<Status>>;

/// Everything a vsock connection may need, shared across connection threads.
pub struct GuestState {
    pub idle: Arc<Mutex<strato_sandbox_init::idle::Monitor>>,
    /// Live workload status, updated by the reaper.
    pub status: SharedStatus,
    /// The workload's resolved process — exec sessions inherit its env, cwd,
    /// and uid/gid as their defaults. Behind a mutex because a warm-start
    /// `launch` (issue #426) replaces the held template's placeholder with
    /// the launched sandbox's real process.
    pub process: Mutex<ResolvedProcess>,
    /// Ring buffer of captured workload stdout/stderr.
    pub logs: Arc<LogBuffer>,
    /// Exit-code routing between PID 1's reaper and exec sessions.
    pub children: Arc<ChildRegistry>,
    /// The NIC configuration currently applied, seeded from the config drive
    /// and replaced by a `launch`/`reidentify` that re-addresses the device
    /// (STR-104). Kept because the *host* cannot supply it: after a restore
    /// the device still carries the checkpointed guest's MAC, and that MAC is
    /// how this init finds the interface it is about to rename.
    pub network: Mutex<Option<NetworkConfig>>,
    /// The hostname currently in effect, for the `/etc/hosts` entries that map
    /// it to the NIC's addresses.
    pub hostname: Mutex<Option<String>>,
    /// The Workload API socket, while the host has it open (STR-170).
    pub identity: Mutex<Option<Forwarder>>,
    /// Connections from the host to servers in the guest (STR-318).
    pub ports: PortConnections,
}

/// Bind the guest vsock port and serve connections forever, one thread each.
/// Returns only on a fatal bind/listen error; per-connection errors are
/// logged and swallowed so a misbehaving client cannot take the agent down.
pub fn serve(port: u32, state: Arc<GuestState>) -> Result<(), String> {
    let listener = bind_listener(port)?;
    loop {
        let conn = match accept_connection(&listener) {
            Ok(conn) => conn,
            Err(err) => {
                eprintln!("[sandbox-init] vsock accept failed: {err}");
                continue;
            }
        };
        let state = Arc::clone(&state);
        let spawned = std::thread::Builder::new()
            .name("vsock-conn".to_string())
            .spawn(move || {
                if let Err(e) = handle_connection(conn, &state) {
                    eprintln!("[sandbox-init] vsock connection error: {e}");
                }
            });
        if let Err(e) = spawned {
            // Drop the connection; the host will retry.
            eprintln!("[sandbox-init] vsock: spawn connection thread: {e}");
        }
    }
}

fn accept_connection(listener: &impl AsRawFd) -> std::io::Result<OwnedFd> {
    // A concurrent exec must not keep this connection open after we close it.
    // SAFETY: null address pointers omit the peer address.
    let raw = unsafe {
        libc::accept4(
            listener.as_raw_fd(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            libc::SOCK_CLOEXEC,
        )
    };
    if raw < 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: accept returned a new descriptor.
    Ok(unsafe { OwnedFd::from_raw_fd(raw) })
}

/// A browser opens several port connections at the same moment.
const LISTEN_BACKLOG: libc::c_int = 64;

fn bind_listener(port: u32) -> Result<OwnedFd, String> {
    // SAFETY: standard socket(2)/bind(2)/listen(2) on AF_VSOCK.
    unsafe {
        let fd = libc::socket(libc::AF_VSOCK, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0);
        if fd < 0 {
            return Err(format!(
                "socket(AF_VSOCK): {}",
                std::io::Error::last_os_error()
            ));
        }
        let owned = OwnedFd::from_raw_fd(fd);

        let mut addr: libc::sockaddr_vm = mem::zeroed();
        addr.svm_family = libc::AF_VSOCK as libc::sa_family_t;
        addr.svm_cid = libc::VMADDR_CID_ANY;
        addr.svm_port = port;
        let rc = libc::bind(
            owned.as_raw_fd(),
            &addr as *const libc::sockaddr_vm as *const libc::sockaddr,
            mem::size_of::<libc::sockaddr_vm>() as libc::socklen_t,
        );
        if rc < 0 {
            return Err(format!(
                "bind(vsock:{port}): {}",
                std::io::Error::last_os_error()
            ));
        }
        if libc::listen(owned.as_raw_fd(), LISTEN_BACKLOG) < 0 {
            return Err(format!(
                "listen(vsock:{port}): {}",
                std::io::Error::last_os_error()
            ));
        }
        Ok(owned)
    }
}

/// Read the connection's first request and dispatch by role.
fn handle_connection(conn: OwnedFd, state: &GuestState) -> std::io::Result<()> {
    // One fd, read and write halves; clone for buffered reading.
    let write_fd = conn.try_clone()?;
    let mut writer = std::fs::File::from(write_fd);
    let mut reader = BufReader::new(std::fs::File::from(conn));

    let mut first = String::new();
    loop {
        first.clear();
        if read_request_line(&mut reader, &mut first)? == 0 {
            return Ok(()); // closed without ever sending a request
        }
        if !first.trim().is_empty() {
            break;
        }
    }

    match decode_request(&first) {
        Ok(
            req @ (Request::Ping
            | Request::GetIdleActivity { .. }
            | Request::PrepareIdle { .. }
            | Request::QueryIdle { .. }
            | Request::ReleaseIdle { .. }
            | Request::GetStatus
            | Request::SyncClock { .. }
            | Request::SetIdentityChannel { .. }
            | Request::Launch { .. }
            | Request::Reidentify { .. }),
        ) => serve_control(req, reader, writer, state),
        Ok(Request::Exec {
            session_id,
            argv,
            env,
            cwd,
            tty,
            rows,
            cols,
        }) => {
            exec::run_exec_session(
                reader,
                writer,
                ExecRequest {
                    session_id,
                    argv,
                    env,
                    cwd,
                    tty,
                    rows,
                    cols,
                },
                state,
                current_nonce(state),
            );
            Ok(())
        }
        Ok(Request::StreamLogs { since_seq }) => {
            logs::run_follow_stream(reader, writer, since_seq, &state.logs, current_nonce(state));
            Ok(())
        }
        Ok(Request::ConnectPort { port, session_id }) => {
            connect_port(reader, writer, port.get(), session_id, state)
        }
        Ok(req @ (Request::WriteFiles { .. } | Request::ReadFiles { .. })) => {
            files::run_transfer(reader, writer, req, state)
        }
        Ok(_) => {
            let resp = Response::Error {
                nonce: current_nonce(state),
                message: "stdin/stdin_eof/resize are only valid within an exec session".to_string(),
            };
            writer.write_all(encode_line(&resp).as_bytes())?;
            writer.flush()
        }
        Err(e) => {
            let resp = Response::Error {
                nonce: current_nonce(state),
                message: format!("undecodable request: {e}"),
            };
            writer.write_all(encode_line(&resp).as_bytes())?;
            writer.flush()
        }
    }
}

/// Serve a `connect_port` connection until the host closes it.
fn connect_port(
    reader: BufReader<std::fs::File>,
    mut writer: std::fs::File,
    port: u16,
    session_id: Option<String>,
    state: &GuestState,
) -> std::io::Result<()> {
    let nonce = current_nonce(state);
    // An idle-policy guest is suspended when nothing uses it, and an open
    // connection is use.
    let _admission = match IdleAdmission::new(state, session_id) {
        Ok(admission) => admission,
        Err(message) => {
            let resp = Response::PortUnavailable {
                nonce,
                reason: PortFailure::Failed,
                message,
            };
            return writer.write_all(encode_line(&resp).as_bytes());
        }
    };
    state
        .ports
        .serve(reader, OwnedFd::from(writer), port, nonce)
}

/// v1-style request/response loop for control connections.
fn serve_control(
    first: Request,
    mut reader: BufReader<std::fs::File>,
    mut writer: std::fs::File,
    state: &GuestState,
) -> std::io::Result<()> {
    let response = control_response(first, state);
    writer.write_all(encode_line(&response).as_bytes())?;
    writer.flush()?;

    let mut line = String::new();
    loop {
        if read_request_line(&mut reader, &mut line)? == 0 {
            break;
        }
        if line.trim().is_empty() {
            continue;
        }
        let response = match decode_request(&line) {
            Ok(
                req @ (Request::Ping
                | Request::GetIdleActivity { .. }
            | Request::PrepareIdle { .. }
            | Request::QueryIdle { .. }
            | Request::ReleaseIdle { .. }
            | Request::GetStatus
                | Request::SyncClock { .. }
                | Request::SetIdentityChannel { .. }
                | Request::Launch { .. }
                | Request::Reidentify { .. }),
            ) => control_response(req, state),
            Ok(_) => Response::Error {
                nonce: current_nonce(state),
                message: "only ping/get_status/sync_clock/set_identity_channel/launch/reidentify are valid on a control connection"
                    .to_string(),
            },
            Err(e) => Response::Error {
                nonce: current_nonce(state),
                message: format!("undecodable request: {e}"),
            },
        };
        writer.write_all(encode_line(&response).as_bytes())?;
        writer.flush()?;
    }
    Ok(())
}

fn control_response(request: Request, state: &GuestState) -> Response {
    match request {
        req @ (Request::GetIdleActivity { .. }
        | Request::PrepareIdle { .. }
        | Request::QueryIdle { .. }
        | Request::ReleaseIdle { .. }) => idle_response(req, state),
        // Clock sync doesn't touch the workload's state — no status lock needed.
        Request::SyncClock {
            unix_nanos,
            entropy,
            sync_id,
            attempt,
        } => match sync_after_restore(
            unix_nanos,
            entropy.as_deref(),
            sync_id.map(|sync_id| SyncAttempt {
                sync_id,
                number: attempt,
            }),
        ) {
            Ok(()) => Response::ClockSynced {
                nonce: current_nonce(state),
            },
            Err(message) => Response::Error {
                nonce: current_nonce(state),
                message,
            },
        },
        Request::SetIdentityChannel { enabled } => match set_identity_channel(state, enabled) {
            Ok(()) => Response::IdentityChannel {
                nonce: current_nonce(state),
                enabled,
            },
            Err(message) => Response::Error {
                nonce: current_nonce(state),
                message,
            },
        },
        Request::Launch {
            sandbox_id,
            identity_nonce,
            image_config,
            overrides,
            entropy,
            hostname,
            network,
        } => handle_launch(
            state,
            LaunchArgs {
                sandbox_id,
                identity_nonce,
                image_config,
                overrides,
                entropy,
                hostname,
                network,
            },
        ),
        Request::Reidentify {
            expected_sandbox_id,
            expected_nonce,
            sandbox_id,
            identity_nonce,
            hostname,
            entropy,
            unix_nanos,
            network,
        } => handle_reidentify(
            state,
            ReidentifyArgs {
                expected_sandbox_id,
                expected_nonce,
                sandbox_id,
                identity_nonce,
                hostname,
                entropy,
                unix_nanos,
                network,
            },
        ),
        Request::GetStatus => {
            let s = state.status.lock().expect("status poisoned");
            Response::Status {
                sandbox_id: s.sandbox_id.clone(),
                nonce: s.nonce.clone(),
                state: s.state,
                exit_code: s.exit_code,
            }
        }
        // serve_control is only ever called with the control subset; answer
        // Pong for anything that is not GetStatus rather than panicking.
        _ => {
            let s = state.status.lock().expect("status poisoned");
            Response::Pong {
                sandbox_id: s.sandbox_id.clone(),
                nonce: s.nonce.clone(),
                control_protocol_version: if state.idle.lock().expect("idle poisoned").supported() {
                    5
                } else {
                    IDENTITY_PROTOCOL_VERSION
                },
                capabilities: vec![
                    CONNECT_PORT_CAPABILITY.to_string(),
                    FILE_TRANSFER_CAPABILITY.to_string(),
                    RNG_RESEED_CAPABILITY.to_string(),
                ],
            }
        }
    }
}

/// Bring the Workload API socket to the state the host asked for. The identity
/// behind it is the host's choice alone: this guest only forwards bytes.
fn set_identity_channel(state: &GuestState, enabled: bool) -> Result<(), String> {
    if enabled {
        // An idle-policy guest is suspended whenever it looks quiet, which open
        // identity streams would neither show up in nor survive.
        if state.idle.lock().expect("idle poisoned").supported() {
            return Err("the identity channel is not available with the idle policy".to_string());
        }
        // A template is nobody yet, and whatever it had open would be cloned
        // into every sandbox launched from it.
        if state.status.lock().expect("status poisoned").state == WorkloadState::Held {
            return Err("the identity channel is not available before launch".to_string());
        }
    }
    let mut forwarder = state.identity.lock().expect("identity poisoned");
    match (enabled, forwarder.take()) {
        (true, None) => {
            let started = Forwarder::start(
                Path::new(WORKLOAD_API_SOCKET_PATH),
                Arc::new(dial_host),
                |line| eprintln!("[sandbox-init] identity: {line}"),
            )
            .map_err(|e| format!("open {WORKLOAD_API_SOCKET_PATH}: {e}"))?;
            *forwarder = Some(started);
        }
        (true, running) => *forwarder = running,
        (false, Some(running)) => {
            // Every connection is gone even if this reports an error, which can
            // only be about the socket file or the accept thread.
            if let Err(e) = running.stop() {
                eprintln!("[sandbox-init] identity: closing the socket: {e}");
            }
        }
        (false, None) => {}
    }
    Ok(())
}

pub(super) fn current_nonce(state: &GuestState) -> String {
    state.status.lock().expect("status poisoned").nonce.clone()
}

/// The `launch` request's payload, grouped so the handler takes one argument
/// rather than eight.
struct LaunchArgs {
    sandbox_id: String,
    identity_nonce: String,
    image_config: Box<ImageConfig>,
    overrides: Box<ProcessOverrides>,
    entropy: String,
    hostname: Option<String>,
    network: Option<Box<NetworkConfig>>,
}

/// Handle a warm-start `launch` (issue #426): replace the frozen RNG state
/// with host entropy, take the sandbox's hostname and NIC, resolve the process
/// with the cold-boot rules, spawn the workload, and only then adopt the
/// restored-into sandbox's identity.
/// Only valid in the `held` state; on any failure the guest returns to
/// `held` still carrying the *template* identity — deferring the identity
/// swap to success is what keeps an interrupted launch recoverable (a host
/// that reconnects later still sees template identity + `held` and can
/// retry the launch or demote).
fn handle_launch(state: &GuestState, args: LaunchArgs) -> Response {
    let LaunchArgs {
        sandbox_id,
        identity_nonce,
        image_config,
        overrides,
        entropy,
        hostname,
        network,
    } = args;
    {
        let mut s = state.status.lock().expect("status poisoned");
        if s.state != WorkloadState::Held {
            return Response::Error {
                nonce: s.nonce.clone(),
                message: format!(
                    "launch is only valid in the held state (state: {:?})",
                    s.state
                ),
            };
        }
        s.state = WorkloadState::Starting;
    }

    // Before anything of the workload runs. Fatal: a template is shared by every
    // sandbox of its image on this host, so without it their keys would match.
    // The host falls back to a cold boot.
    if let Err(e) = super::rng::reseed(&entropy) {
        let mut s = state.status.lock().expect("status poisoned");
        s.state = WorkloadState::Held;
        return Response::Error {
            nonce: s.nonce.clone(),
            message: format!("RNG reseed failed: {e}"),
        };
    }
    // Adopt the restored-into sandbox's hostname before the workload starts,
    // so it sees the same name a cold boot would have given it. Best effort: a
    // wrong name should not keep the workload from starting. Applied before the
    // identity swap below because a failure here must leave the guest
    // recoverably `held` rather than half-renamed.
    if let Some(hostname) = hostname.as_deref() {
        if let Err(e) = super::net::set_hostname(hostname) {
            eprintln!("[sandbox-init] could not set hostname '{hostname}' on launch: {e}");
        }
    }
    // Recorded only when the host named one: a launch without a hostname
    // leaves the guest under whatever it booted with, so overwriting with
    // `None` here would drop that name out of `/etc/hosts` below.
    if let Some(hostname) = hostname {
        *state.hostname.lock().expect("hostname poisoned") = Some(hostname);
    }

    // The NIC (STR-104). A warm template's device exists but was never
    // addressed — it is shared across sandboxes — and the host has just
    // repointed it at this sandbox's TAP, so this is where it becomes this
    // sandbox's interface. Fatal, unlike the hostname: the alternative is a
    // workload running on a dead or misaddressed NIC while the host reports
    // the sandbox healthy.
    if let Some(network) = network.as_deref() {
        if let Err(e) = apply_network(state, network) {
            let mut s = state.status.lock().expect("status poisoned");
            s.state = WorkloadState::Held;
            return Response::Error {
                nonce: s.nonce.clone(),
                message: format!("configure launch network: {e}"),
            };
        }
    }
    // Both halves of the identity are recorded by now, networked or not.
    rewrite_resolver_files(state);

    let process = match config::resolve_process(&image_config, &overrides) {
        Ok(process) => process,
        Err(e) => {
            let mut s = state.status.lock().expect("status poisoned");
            s.state = WorkloadState::Held;
            return Response::Error {
                nonce: s.nonce.clone(),
                message: format!("resolve launch process: {e}"),
            };
        }
    };

    match super::launch_workload(state, process) {
        Ok(()) => {
            // The workload is running as this sandbox: adopt its identity,
            // so every control response from here on echoes it (the host
            // verifies exactly this after `launched`).
            let mut s = state.status.lock().expect("status poisoned");
            s.sandbox_id = sandbox_id;
            s.nonce = identity_nonce;
            Response::Launched {
                nonce: s.nonce.clone(),
            }
        }
        Err(message) => {
            let mut s = state.status.lock().expect("status poisoned");
            s.state = WorkloadState::Held;
            Response::Error {
                nonce: s.nonce.clone(),
                message,
            }
        }
    }
}

/// Re-address the NIC of a guest restored from someone else's checkpoint
/// (STR-104), and record what was applied so a later request can still find
/// the device by the MAC this one gave it.
fn apply_network(state: &GuestState, network: &NetworkConfig) -> Result<(), String> {
    let previous = state.network.lock().expect("network poisoned").clone();
    let name = super::net::reconfigure_interface(previous.as_ref(), network)?;
    *state.network.lock().expect("network poisoned") = Some(network.clone());
    eprintln!("[sandbox-init] reconfigured {name}");
    Ok(())
}

/// Rewrite `/etc/resolv.conf` and `/etc/hosts` from whatever identity the
/// guest now carries, after a `launch` or `reidentify` has updated it.
///
/// Driven by the recorded state rather than by the request, so the two warm
/// paths cannot diverge: a network-free sandbox launched out of a template
/// would otherwise keep the *template's* `/etc/hosts`, with its own hostname
/// unresolvable, purely because the request had no `network` block to hang
/// this off.
///
/// Straight into the live root: `switch_into_rootfs` chroots into the
/// container rootfs before the vsock server thread starts, so `/` really is
/// the container's root by the time any control request lands. Best effort,
/// for the reason the boot path gives — a read-only rootfs is a legitimate
/// sandbox shape.
fn rewrite_resolver_files(state: &GuestState) {
    let hostname = state.hostname.lock().expect("hostname poisoned").clone();
    let network = state.network.lock().expect("network poisoned").clone();
    super::net::write_resolver_files(
        std::path::Path::new("/"),
        hostname.as_deref(),
        network.as_ref(),
    );
}

/// The `reidentify` request's payload, grouped so the handler takes one
/// argument rather than eight.
struct ReidentifyArgs {
    expected_sandbox_id: String,
    expected_nonce: String,
    sandbox_id: String,
    identity_nonce: String,
    hostname: String,
    entropy: String,
    unix_nanos: i64,
    network: Option<Box<NetworkConfig>>,
}

/// Apply the post-checkpoint identity boundary for a fork. Identity is swapped
/// last, after every fallible mutation, so a failed request remains retryable
/// under the checkpoint's source id/nonce.
fn handle_reidentify(state: &GuestState, args: ReidentifyArgs) -> Response {
    let ReidentifyArgs {
        expected_sandbox_id,
        expected_nonce,
        sandbox_id,
        identity_nonce,
        hostname,
        entropy,
        unix_nanos,
        network,
    } = args;
    {
        let s = state.status.lock().expect("status poisoned");
        if s.sandbox_id != expected_sandbox_id || s.nonce != expected_nonce {
            return Response::Error {
                nonce: s.nonce.clone(),
                message: format!(
                    "source identity mismatch: expected {expected_sandbox_id}/{expected_nonce}, got {}/{}",
                    s.sandbox_id, s.nonce
                ),
            };
        }
    }

    // The host closes this before every checkpoint, so it is normally closed
    // already. A fork must not serve anyone over a connection its source had.
    if let Err(message) = set_identity_channel(state, false) {
        return Response::Error {
            nonce: current_nonce(state),
            message,
        };
    }

    let entropy_bytes = match super::rng::reseed(&entropy) {
        Ok(bytes) => bytes,
        Err(e) => {
            return Response::Error {
                nonce: current_nonce(state),
                message: format!("RNG reseed failed: {e}"),
            };
        }
    };
    if let Err(e) = crate::linux::net::set_hostname(&hostname) {
        return Response::Error {
            nonce: current_nonce(state),
            message: format!("set hostname failed: {e}"),
        };
    }
    *state.hostname.lock().expect("hostname poisoned") = Some(hostname);
    if let Err(e) = reset_machine_id(&entropy_bytes) {
        return Response::Error {
            nonce: current_nonce(state),
            message: format!("reset machine-id failed: {e}"),
        };
    }
    if let Err(e) = set_realtime_clock(unix_nanos) {
        return Response::Error {
            nonce: current_nonce(state),
            message: format!("clock_settime failed: {e}"),
        };
    }
    // The fork target's own addressing (STR-104). The checkpointed kernel is
    // still holding the *source* sandbox's MAC and IP — an address that
    // generally still belongs to a live sandbox — so this is as much a part of
    // the identity boundary as the machine-id, and just as strict.
    if let Some(network) = network.as_deref() {
        if let Err(e) = apply_network(state, network) {
            return Response::Error {
                nonce: current_nonce(state),
                message: format!("reconfigure network failed: {e}"),
            };
        }
    }
    // The fork's own name and addresses, not the source's — and unconditional
    // for the same reason as on the launch path.
    rewrite_resolver_files(state);

    // Log records belong to the identity that produced them. Keep the
    // monotonic sequence and active stdio writers, but start target delivery
    // after a clean boundary so source output is never replayed as fork output.
    state.logs.discard_retained();

    let mut s = state.status.lock().expect("status poisoned");
    if s.sandbox_id != expected_sandbox_id || s.nonce != expected_nonce {
        return Response::Error {
            nonce: s.nonce.clone(),
            message: "source identity changed while re-identifying".to_string(),
        };
    }
    s.sandbox_id = sandbox_id;
    s.nonce = identity_nonce;
    Response::Reidentified {
        nonce: s.nonce.clone(),
    }
}

fn reset_machine_id(entropy: &[u8]) -> Result<(), String> {
    strato_sandbox_init::identity::reset_machine_id_files(
        entropy,
        std::path::Path::new("/etc/machine-id"),
        std::path::Path::new("/var/lib/dbus/machine-id"),
    )
}

/// Bring a guest that was restored as itself up to the present: its clock, and
/// its random generator, which would otherwise repeat the bytes it already gave
/// out after the snapshot was taken.
fn sync_after_restore(
    unix_nanos: i64,
    entropy: Option<&str>,
    attempt: Option<SyncAttempt>,
) -> Result<(), String> {
    let reseeded = entropy.map_or(Ok(()), |b64| super::rng::reseed(b64).map(|_| ()));
    let clock = set_clock_in_order(unix_nanos, attempt);
    match (reseeded, clock) {
        (Ok(()), Ok(())) => Ok(()),
        (Err(rng), Ok(())) => Err(format!("RNG reseed failed: {rng}")),
        (Ok(()), Err(clock)) => Err(format!("clock_settime failed: {clock}")),
        (Err(rng), Err(clock)) => Err(format!(
            "RNG reseed failed: {rng}; clock_settime failed: {clock}"
        )),
    }
}

/// Set the clock unless a later attempt at the same sync already did. The host
/// retries a sync that timed out, and each connection has its own thread, so the
/// timed-out request can still run after its retry and would move the clock back.
/// Times can't tell the two apart: the host's own clock may have been corrected.
fn set_clock_in_order(unix_nanos: i64, attempt: Option<SyncAttempt>) -> Result<(), String> {
    static LAST: Mutex<Option<SyncAttempt>> = Mutex::new(None);
    let mut last = LAST.lock().expect("clock order poisoned");
    apply_in_order(&mut last, attempt, || set_realtime_clock(unix_nanos))
}

fn apply_in_order(
    last: &mut Option<SyncAttempt>,
    attempt: Option<SyncAttempt>,
    set: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    if let (Some(last), Some(attempt)) = (last.as_ref(), attempt.as_ref()) {
        if last.sync_id == attempt.sync_id && last.number > attempt.number {
            return Ok(());
        }
    }
    set()?;
    *last = attempt;
    Ok(())
}

struct SyncAttempt {
    sync_id: String,
    number: u32,
}

/// Set CLOCK_REALTIME (issue #426): a guest restored from a snapshot resumes
/// with the wall clock it was checkpointed with, so the host pushes the
/// current time right after a restore. PID 1 has CAP_SYS_TIME, so this only
/// fails on a nonsensical timestamp.
fn set_realtime_clock(unix_nanos: i64) -> Result<(), String> {
    if unix_nanos < 0 {
        return Err("timestamp is before the Unix epoch".to_string());
    }
    let ts = libc::timespec {
        tv_sec: (unix_nanos / 1_000_000_000) as _,
        tv_nsec: (unix_nanos % 1_000_000_000) as _,
    };
    let rc = unsafe { libc::clock_settime(libc::CLOCK_REALTIME, &ts) };
    if rc == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error().to_string())
    }
}

fn idle_response(request: Request, state: &GuestState) -> Response {
    // Lock templates before the monitor, matching workload admission order.
    let trusted = state.process.lock().expect("process poisoned").uid != 0;
    let no_nic = state.network.lock().expect("network poisoned").is_none();
    let (sandbox_id, nonce) = {
        let status = state.status.lock().expect("status poisoned");
        (status.sandbox_id.clone(), status.nonce.clone())
    };
    let mut monitor = state.idle.lock().expect("idle poisoned");
    let error = |message| Response::IdleError {
        sandbox_id: sandbox_id.clone(),
        nonce: nonce.clone(),
        message,
    };
    if !monitor.supported() {
        return error("idle monitor unsupported".into());
    }
    match request {
        Request::GetIdleActivity { probe_id } => {
            if !strato_sandbox_init::idle::valid_id(&probe_id) {
                return error("invalid probe identity".into());
            }
            Response::IdleActivity {
                sandbox_id: sandbox_id.clone(),
                nonce: nonce.clone(),
                activity: monitor.activity(&sandbox_id, &nonce, &probe_id, trusted, no_nic),
            }
        }
        Request::PrepareIdle {
            operation_id,
            admission_token,
            expected_activity_epoch,
            minimum_quiet_milliseconds,
        } => {
            if let Err(e) = monitor.prepare(
                &operation_id,
                &admission_token,
                expected_activity_epoch,
                minimum_quiet_milliseconds,
                &sandbox_id,
                &nonce,
                trusted,
                no_nic,
            ) {
                return error(e);
            }
            Response::IdleFence {
                sandbox_id,
                nonce,
                operation_id,
                admission_token,
                state: "prepared".into(),
            }
        }
        Request::QueryIdle {
            operation_id,
            admission_token,
        } => match monitor.query(&operation_id, &admission_token) {
            Ok(result) => Response::IdleFence {
                sandbox_id,
                nonce,
                operation_id,
                admission_token,
                state: result.into(),
            },
            Err(e) => error(e),
        },
        Request::ReleaseIdle {
            operation_id,
            admission_token,
        } => {
            if let Err(e) = monitor.release(&operation_id, &admission_token) {
                return error(e);
            }
            Response::IdleFence {
                sandbox_id,
                nonce,
                operation_id,
                admission_token,
                state: "released".into(),
            }
        }
        _ => error("invalid idle request".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_timed_out_clock_sync_does_not_undo_its_retry() {
        let mut last = None;
        let mut sets_clock = |sync: Option<(&str, u32)>, works: bool| {
            let attempt = sync.map(|(sync_id, number)| SyncAttempt {
                sync_id: sync_id.to_string(),
                number,
            });
            let mut ran = false;
            let result = apply_in_order(&mut last, attempt, || {
                ran = true;
                works.then_some(()).ok_or_else(|| "refused".to_string())
            });
            assert_eq!(result.is_ok(), works);
            ran
        };
        // A failed attempt doesn't count, so an earlier one may still run.
        assert!(sets_clock(Some(("restore-a", 3)), false));
        assert!(sets_clock(Some(("restore-a", 2)), true));
        assert!(!sets_clock(Some(("restore-a", 1)), true));
        assert!(sets_clock(Some(("restore-a", 3)), true));
        // Another restore counts from 1 again.
        assert!(sets_clock(Some(("restore-b", 1)), true));
        // Hosts that don't number their attempts always set the clock.
        assert!(sets_clock(None, true));
        assert!(sets_clock(Some(("restore-b", 0)), true));
    }

    // Use TCP loopback to exercise the same accept4 path without AF_VSOCK.
    #[test]
    fn tcp_accept_does_not_leave_the_connection_open_in_an_unrelated_exec() {
        use std::io::Read;
        use std::net::{TcpListener, TcpStream};
        use std::process::{Command, Stdio};
        use std::time::Duration;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let mut client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let connection = accept_connection(&listener).unwrap();
        // Hold the unrelated command open until after checking the connection.
        let mut child = Command::new("/bin/cat")
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        drop(connection);
        client
            .set_read_timeout(Some(Duration::from_secs(1)))
            .unwrap();
        let read = client.read(&mut [0]);
        child.wait().unwrap();
        assert_eq!(read.unwrap(), 0);
    }
}
