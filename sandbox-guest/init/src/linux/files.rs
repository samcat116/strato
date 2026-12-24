//! File transfer connections (STR-314, Linux only).
//!
//! Each transfer runs in a child process that is this same binary, started as
//! the workload's user like an exec session is. The kernel then applies that
//! user's permissions, and a huge or malicious archive can exhaust or crash
//! only the child: an init that dies takes the sandbox with it.
//!
//! The child gets the request on stdin and the connection as stdout. Neither
//! the arguments nor the environment carry anything, because the workload can
//! read both through `/proc`.

use std::fs::File;
use std::io::{self, BufReader, Read, Write};
use std::os::fd::{AsFd, OwnedFd};
use std::os::unix::process::CommandExt;
use std::process::{Command, ExitCode, Stdio};

use strato_sandbox_init::files;
use strato_sandbox_init::protocol::{
    encode_line, Request, Response, TransferErrorCode, TransferReply, WorkloadState,
};
use strato_sandbox_init::stream_framing::ChunkWriter;

use super::exec::{configure_child_pre_exec, IdleAdmission};
use super::vsock::{current_nonce, GuestState};

/// The argument that makes this binary serve one transfer instead of booting.
pub const HELPER_ARGUMENT: &str = "file-transfer";

/// Hand the connection to a child and wait for it.
pub fn run_transfer(
    reader: BufReader<File>,
    mut connection: File,
    request: Request,
    state: &GuestState,
) -> io::Result<()> {
    // The host waits for `transfer_started`, so nothing is buffered in here.
    drop(reader);
    let started = Response::TransferStarted {
        nonce: current_nonce(state),
    };
    connection.write_all(encode_line(&started).as_bytes())?;
    let Err((code, message)) = spawn(&connection, request, state) else {
        return Ok(());
    };
    eprintln!("[sandbox-init] file transfer failed: {message}");
    let mut writer = ChunkWriter::new(&connection);
    writer.write_all(encode_line(&TransferReply::Failed { code, message }).as_bytes())?;
    writer.finish()?;
    io::copy(&mut &connection, &mut io::sink()).map(|_| ())
}

fn spawn(
    connection: &File,
    request: Request,
    state: &GuestState,
) -> Result<(), (TransferErrorCode, String)> {
    let failed = |message: String| (TransferErrorCode::Failed, message);
    let unavailable = |message: String| (TransferErrorCode::Unavailable, message);
    // A template has no workload yet, and so no user to act as.
    if state.status.lock().expect("status poisoned").state == WorkloadState::Held {
        return Err(unavailable("the sandbox has not been launched".to_string()));
    }
    let session = match &request {
        Request::WriteFiles { session_id, .. } | Request::ReadFiles { session_id, .. } => {
            session_id.clone()
        }
        _ => None,
    };
    let mut admission = IdleAdmission::new(state, session).map_err(unavailable)?;
    let (uid, gid) = {
        let workload = state.process.lock().expect("process poisoned");
        (workload.uid, workload.gid)
    };
    let output: OwnedFd = connection
        .as_fd()
        .try_clone_to_owned()
        .map_err(|e| failed(format!("dup connection: {e}")))?;

    // The file this init was started from is gone from the filesystem once the
    // container's root is in place, but the kernel still has it.
    let mut command = Command::new("/proc/self/exe");
    command
        .arg(HELPER_ARGUMENT)
        .current_dir("/")
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::from(output))
        .process_group(0);
    let idle_enabled = state.idle.lock().expect("idle poisoned").supported();
    configure_child_pre_exec(&mut command, false, uid, gid, move || {
        strato_sandbox_init::idle::join_child(idle_enabled)
    });
    let mut child = command
        .spawn()
        .map_err(|e| failed(format!("start file transfer: {e}")))?;
    drop(command);
    admission.spawned = true;
    let exit = state.children.register(child.id() as i32);

    // A child that is gone already shows in its exit code.
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(encode_line(&request).as_bytes());
    }
    let code = exit.recv().unwrap_or(-1);
    admission.finish();
    if code != 0 {
        // Any answer now could land in the middle of the contents. Closing
        // without one is how the host learns that something is missing.
        eprintln!("[sandbox-init] file transfer ended with code {code}");
    }
    Ok(())
}

/// The child's side: serve the transfer described on stdin over stdout.
pub fn helper() -> ExitCode {
    // The workload runs as this user and has no business in here.
    // SAFETY: prctl with integer arguments only.
    unsafe { libc::prctl(libc::PR_SET_DUMPABLE, 0, 0, 0, 0) };
    let mut request = String::new();
    let result = io::stdin()
        .read_to_string(&mut request)
        .and_then(|_| Ok(serde_json::from_str(&request)?))
        .and_then(|request| {
            let connection = File::from(io::stdout().as_fd().try_clone_to_owned()?);
            files::serve(&connection, request)
        });
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("[sandbox-init] file transfer: {e}");
            ExitCode::FAILURE
        }
    }
}
