//! PID 1 reaps the workload, exec and file-transfer children, and adopted
//! orphans. A connection thread can block in spawn, so leave early exits in
//! the kernel until the thread registers the pid. Never cache an orphan's
//! exit for a future user of the same pid.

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
    spawning: usize,
}

impl ChildRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn spawn_workload(&self, command: &mut Command) -> std::io::Result<Child> {
        self.spawn_registered(|| command.spawn(), |inner, pid| inner.workload = Some(pid))
            .map(|(child, ())| child)
    }

    pub fn spawn(&self, command: &mut Command) -> std::io::Result<(Child, Receiver<i32>)> {
        self.spawn_registered(|| command.spawn(), RegistryInner::register)
    }

    fn spawn_registered<T>(
        &self,
        spawn: impl FnOnce() -> std::io::Result<Child>,
        register: impl FnOnce(&mut RegistryInner, i32) -> T,
    ) -> std::io::Result<(Child, T)> {
        self.inner.lock().expect("child registry poisoned").spawning += 1;
        // Changing directory and loading the executable may block indefinitely.
        let result = spawn();
        let mut inner = self.inner.lock().expect("child registry poisoned");
        inner.spawning -= 1;
        inner.spawn_generation += 1;
        self.activity.notify_one();
        result.map(|child| {
            let registration = register(&mut inner, child.id() as i32);
            (child, registration)
        })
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
        // The init thread adopts orphans. During a concurrent spawn, an
        // unknown pid could instead belong to a connection thread that has
        // not registered it yet (or must reap a failed exec itself). Linux
        // __WNOTHREAD lets us collect only the init thread's own children
        // in that case. The cold launch finishes before the reaper starts.
        let unregistered =
            inner.spawning != 0 && inner.workload != Some(pid) && !inner.waiters.contains_key(&pid);
        let flags = if unregistered { libc::__WNOTHREAD } else { 0 };
        match try_reap(pid, flags) {
            Err(Errno::ECHILD) if unregistered => {
                // waitid(P_ALL, WNOWAIT) can keep selecting the same child.
                // Check registered pids directly so their exits do not wait
                // for this worker to finish registration.
                let registered: Vec<_> = inner
                    .workload
                    .into_iter()
                    .chain(inner.waiters.keys().copied())
                    .collect();
                for other in registered {
                    if let Some(code) = try_reap(other, 0)? {
                        inner.record_exit(other, code, status);
                    }
                }
                // Release the lock for registration. Bound the wait because
                // spawn may already have reaped a failed exec itself.
                let _wake = self
                    .activity
                    .wait_timeout(inner, std::time::Duration::from_millis(1))
                    .expect("child registry poisoned");
            }
            Ok(Some(code)) => inner.record_exit(pid, code, status),
            Ok(None) | Err(Errno::ECHILD) => {}
            Err(error) => return Err(error),
        }
        Ok(())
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

fn try_reap(pid: i32, flags: i32) -> Result<Option<i32>, Errno> {
    let mut raw = 0;
    // SAFETY: raw is writable and WNOHANG never waits under the lock.
    let result = unsafe { libc::waitpid(pid, &mut raw, flags | libc::WNOHANG) };
    if Errno::result(result)? == 0 {
        return Ok(None);
    }
    let exit = ExitStatus::from_raw(raw);
    Ok(exit.code().or_else(|| exit.signal().map(|sig| 128 + sig)))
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

    // Never reap another test's child when tests run in parallel.
    fn wait_for_child(pid: i32) -> nix::sys::wait::WaitStatus {
        use nix::sys::wait::{waitid, Id, WaitPidFlag};
        waitid(
            Id::Pid(nix::unistd::Pid::from_raw(pid)),
            WaitPidFlag::WEXITED | WaitPidFlag::WNOWAIT,
        )
        .unwrap()
    }

    impl ChildRegistry {
        pub(in crate::linux) fn reap_killed_exec(
            &self,
            pid: i32,
            still_active: impl FnOnce() -> bool,
        ) {
            use nix::sys::{signal::Signal, wait::WaitStatus};
            let observed = wait_for_child(pid);
            let active = still_active();
            self.collect(pid, &running()).unwrap();
            assert!(active, "admission released before reaping");
            assert!(matches!(
                observed,
                WaitStatus::Signaled(_, Signal::SIGKILL, _)
            ));
        }
    }

    #[test]
    fn exit_before_registration_stays_available_to_its_spawning_thread() {
        let registry = ChildRegistry::new();
        let status = running();
        // Pause a worker after its child exits but before it publishes the pid.
        std::thread::scope(|scope| {
            let (ready, pending) = channel();
            let (resume, paused) = channel();
            let registry = &registry;
            let worker = scope.spawn(move || {
                registry
                    .spawn_registered(
                        || {
                            let child = Command::new("/bin/sh").args(["-c", "exit 23"]).spawn()?;
                            ready.send(child.id() as i32).unwrap();
                            paused
                                .recv_timeout(std::time::Duration::from_secs(5))
                                .unwrap();
                            Ok(child)
                        },
                        RegistryInner::register,
                    )
                    .unwrap()
            });
            let pid = pending
                .recv_timeout(std::time::Duration::from_secs(5))
                .unwrap();
            wait_for_child(pid);
            // P_ALL may keep selecting this unregistered child. A later
            // workload exit must still be collected before registration.
            let mut workload = registry
                .spawn_workload(Command::new("/bin/sh").args(["-c", "exit 17"]))
                .unwrap();
            wait_for_child(workload.id() as i32);
            registry.collect(pid, &status).unwrap();
            let workload_exit = status.lock().unwrap().exit_code;
            resume.send(()).unwrap();
            let (_child, exit) = worker.join().unwrap();
            registry.collect(pid, &status).unwrap();
            assert_eq!(exit.try_recv().unwrap(), 23);
            assert_eq!(
                workload.wait().unwrap_err().raw_os_error(),
                Some(libc::ECHILD)
            );
            assert_eq!(workload_exit, Some(17));
        });
    }

    #[test]
    fn stalled_spawn_does_not_block_other_exits_or_spawns() {
        use std::io::{Read, Write};
        use std::os::fd::AsRawFd;
        use std::os::unix::net::UnixStream;
        use std::os::unix::process::CommandExt;
        use std::time::Duration;

        let registry = ChildRegistry::new();
        let status = running();
        let (first, first_exit) = registry
            .spawn(Command::new("/bin/sh").args(["-c", "exit 7"]))
            .unwrap();
        let first_pid = first.id() as i32;
        wait_for_child(first_pid);

        let (mut parent, child) = UnixStream::pair().unwrap();
        child
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut slow = Command::new("/bin/true");
        // SAFETY: the child only uses read/write on a live socket. Signal
        // that spawn is in progress and hold it until the parent replies.
        unsafe {
            slow.pre_exec(move || {
                let mut byte = 1u8;
                if libc::write(child.as_raw_fd(), (&byte as *const u8).cast(), 1) != 1
                    || libc::read(child.as_raw_fd(), (&mut byte as *mut u8).cast(), 1) != 1
                {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        std::thread::scope(|scope| {
            let stalled = scope.spawn(|| registry.spawn(&mut slow).unwrap());
            parent
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            parent.read_exact(&mut [0]).unwrap();
            // A child owned by the init thread is still collectible, just
            // like an adopted orphan, even with a worker stalled in spawn.
            let (tx, rx) = channel();
            let registry = &registry;
            let status = &status;
            scope.spawn(move || {
                let mut orphan = Command::new("/bin/true").spawn().unwrap();
                let pid = orphan.id() as i32;
                wait_for_child(pid);
                registry.collect(pid, status).unwrap();
                assert_eq!(
                    orphan.wait().unwrap_err().raw_os_error(),
                    Some(libc::ECHILD)
                );
                registry.collect(first_pid, status).unwrap();
                let (next, next_exit) = registry.spawn(&mut Command::new("/bin/true")).unwrap();
                let pid = next.id() as i32;
                wait_for_child(pid);
                registry.collect(pid, status).unwrap();
                tx.send(next_exit.try_recv().unwrap()).unwrap();
            });
            let progress = rx.recv_timeout(Duration::from_secs(2));
            parent.write_all(&[1]).unwrap();
            let (slow_child, slow_exit) = stalled.join().unwrap();
            let pid = slow_child.id() as i32;
            wait_for_child(pid);
            registry.collect(pid, status).unwrap();
            assert_eq!(slow_exit.try_recv().unwrap(), 0);
            assert_eq!(first_exit.try_recv().unwrap(), 7);
            assert_eq!(progress, Ok(0));
        });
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
        let pid = child.id() as i32;
        wait_for_child(pid);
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
