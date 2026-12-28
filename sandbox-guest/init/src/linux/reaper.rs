//! PID 1 reaps the workload, exec and file-transfer children, and any
//! reparented orphans. Spawning and registering a child must be atomic with
//! respect to collecting its exit. Otherwise an early exit can be lost, or
//! an orphan's cached exit can be handed to a later user of the same pid.

use std::collections::HashMap;
use std::os::unix::process::ExitStatusExt;
use std::process::{Child, Command, ExitStatus};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Condvar, Mutex};

use nix::errno::Errno;
use strato_sandbox_init::protocol::WorkloadState;

use super::vsock::SharedStatus;

#[derive(Default)]
pub struct ChildRegistry {
    inner: Mutex<RegistryInner>,
    activity: Condvar,
}

#[derive(Default)]
struct RegistryInner {
    workload: Option<i32>,
    waiters: HashMap<i32, Sender<i32>>,
    spawn_generation: u64,
}

impl ChildRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn spawn_workload(&self, command: &mut Command) -> std::io::Result<Child> {
        let mut inner = self.inner.lock().expect("child registry poisoned");
        let child = command.spawn()?;
        inner.workload = Some(child.id() as i32);
        inner.spawn_generation += 1;
        self.activity.notify_one();
        Ok(child)
    }

    pub fn spawn(&self, command: &mut Command) -> std::io::Result<(Child, Receiver<i32>)> {
        let mut inner = self.inner.lock().expect("child registry poisoned");
        let child = command.spawn()?;
        let exit = inner.register(child.id() as i32);
        inner.spawn_generation += 1;
        self.activity.notify_one();
        Ok((child, exit))
    }

    fn spawn_generation(&self) -> u64 {
        self.inner
            .lock()
            .expect("child registry poisoned")
            .spawn_generation
    }

    fn no_children(&self, seen: u64, status: &SharedStatus) {
        let mut inner = self.inner.lock().expect("child registry poisoned");
        // ECHILD can predate a warm launch. Only record a lost exit if
        // nobody spawned between sampling the generation and taking the lock.
        if inner.spawn_generation != seen {
            return;
        }
        if let Some(pid) = inner.workload {
            inner.record_exit(pid, -1, status);
        }
        while inner.spawn_generation == seen {
            inner = self.activity.wait(inner).expect("child registry poisoned");
        }
    }

    fn collect(&self, pid: i32, status: &SharedStatus) -> Result<(), Errno> {
        let mut inner = self.inner.lock().expect("child registry poisoned");
        let mut raw = 0;
        // SAFETY: raw is writable. A failed Command::spawn may already have
        // waited for this child. Never block with the registry locked.
        let result = unsafe { libc::waitpid(pid, &mut raw, libc::WNOHANG) };
        match Errno::result(result) {
            Ok(0) | Err(Errno::ECHILD) => Ok(()),
            Ok(pid) => {
                let exit = ExitStatus::from_raw(raw);
                if let Some(code) = exit.code().or_else(|| exit.signal().map(|sig| 128 + sig)) {
                    inner.record_exit(pid, code, status);
                }
                Ok(())
            }
            Err(error) => Err(error),
        }
    }

    pub fn reap_forever(&self, status: &SharedStatus) -> ! {
        loop {
            let generation = self.spawn_generation();
            let result = match wait_for_exit() {
                Ok(pid) => self.collect(pid, status),
                Err(Errno::ECHILD) => {
                    self.no_children(generation, status);
                    continue;
                }
                Err(error) => Err(error),
            };
            if let Err(error) = result {
                if error != Errno::EINTR {
                    eprintln!("[sandbox-init] wait for child failed: {error}");
                    std::thread::sleep(std::time::Duration::from_millis(100));
                }
            }
        }
    }
}

/// Sleep outside the registry lock. WNOWAIT leaves the exit in the kernel
/// until collect() can reap it under the lock, keeping the pid unavailable
/// for reuse in the meantime.
fn wait_for_exit() -> Result<i32, Errno> {
    // SAFETY: waitid initializes info on success. Without WNOHANG a successful
    // return identifies a child, and si_pid is valid for SIGCHLD.
    unsafe {
        let mut info: libc::siginfo_t = std::mem::zeroed();
        Errno::result(libc::waitid(
            libc::P_ALL,
            0,
            &mut info,
            libc::WEXITED | libc::WNOWAIT,
        ))?;
        Ok(info.si_pid())
    }
}

impl RegistryInner {
    fn register(&mut self, pid: i32) -> Receiver<i32> {
        let (tx, rx) = channel();
        self.waiters.insert(pid, tx);
        rx
    }

    fn record_exit(&mut self, pid: i32, code: i32, status: &SharedStatus) {
        if self.workload == Some(pid) {
            self.workload = None;
            let mut s = status.lock().expect("status poisoned");
            s.state = WorkloadState::Exited;
            s.exit_code = Some(code);
            eprintln!("[sandbox-init] workload exited with code {code}");
        } else if let Some(tx) = self.waiters.remove(&pid) {
            let _ = tx.send(code);
        }
        // Unknown pids are orphans. No pending spawn can claim them.
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::linux::vsock::Status;
    use std::sync::Arc;

    fn running() -> SharedStatus {
        Arc::new(Mutex::new(Status {
            sandbox_id: "test".into(),
            nonce: "nonce".into(),
            state: WorkloadState::Running,
            exit_code: None,
        }))
    }

    #[test]
    fn no_children_before_launch_does_not_end_a_new_workload() {
        let registry = ChildRegistry::new();
        let status = running();
        let generation = registry.spawn_generation();
        // ECHILD returned for a held guest. Launch publishes the pid before
        // the reaper gets to process that result.
        let mut child = registry
            .spawn_workload(Command::new("/bin/sh").args(["-c", "exit 7"]))
            .unwrap();
        registry.no_children(generation, &status);
        assert_eq!(status.lock().unwrap().state, WorkloadState::Running);
        // Restrict the wait to this test's child when other tests run in parallel.
        use nix::sys::wait::{waitid, Id, WaitPidFlag};
        let pid = child.id() as i32;
        waitid(
            Id::Pid(nix::unistd::Pid::from_raw(pid)),
            WaitPidFlag::WEXITED | WaitPidFlag::WNOWAIT,
        )
        .unwrap();
        registry.collect(pid, &status).unwrap();
        assert_eq!(child.wait().unwrap_err().raw_os_error(), Some(libc::ECHILD));
        assert_eq!(status.lock().unwrap().exit_code, Some(7));
    }

    #[test]
    fn orphan_exit_does_not_complete_a_later_exec_with_a_recycled_pid() {
        let mut inner = RegistryInner::default();
        let status = running();
        inner.record_exit(42, 8, &status);
        let exit = inner.register(42);
        inner.record_exit(42, 9, &status);
        assert_eq!(exit.try_recv().unwrap(), 9);
    }
}
