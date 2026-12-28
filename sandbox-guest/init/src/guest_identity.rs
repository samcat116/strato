//! Strato guest identity daemon for general-purpose Linux VMs (STR-172).
//!
//! Exposes the host's per-guest SPIFFE Workload API as a Unix socket, so
//! SPIFFE-aware software in the VM needs no Strato-specific code. It is separate
//! from `strato-guest-agent` because it needs none of that daemon's privilege:
//! it runs as an unprivileged user and cannot execute anything in the guest.
//!
//! systemd owns the socket and passes it in (`strato-guest-identity.socket`), so
//! clients and bind mounts keep one inode across daemon restarts.

#[cfg(target_os = "linux")]
fn main() -> std::process::ExitCode {
    match daemon::run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            daemon::log(&error.message);
            std::process::ExitCode::from(error.exit_code)
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn main() -> std::process::ExitCode {
    eprintln!("strato-guest-identity is supported only on Linux");
    std::process::ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
mod daemon {
    use std::io::Read;
    use std::os::fd::{FromRawFd, OwnedFd};
    use std::os::unix::net::UnixListener;
    use std::sync::Arc;
    use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

    use strato_sandbox_init::identity_channel::ChannelRole;
    use strato_sandbox_init::identity_forwarder::{dial_host, open_host, Dial, Forwarder};

    /// First descriptor systemd passes to an activated service.
    const LISTEN_FDS_START: i32 = 3;

    const RETRY_FLOOR: Duration = Duration::from_secs(1);
    const RETRY_CEILING: Duration = Duration::from_secs(60);

    /// sysexits.h EX_CONFIG. The unit does not restart the daemon on it.
    const EXIT_NOT_CONFIGURED: u8 = 78;

    pub struct Failure {
        pub message: String,
        pub exit_code: u8,
    }

    impl Failure {
        fn retryable(message: String) -> Self {
            Self {
                message,
                exit_code: 1,
            }
        }
    }

    pub fn log(message: &str) {
        eprintln!("[strato-guest-identity] {message}");
    }

    pub fn run() -> Result<(), Failure> {
        let listener = activated_listener().map_err(|message| Failure {
            message,
            exit_code: EXIT_NOT_CONFIGURED,
        })?;
        let dial: Arc<dyn Dial> = Arc::new(dial_host);
        let presence = Arc::clone(&dial);
        std::thread::Builder::new()
            .name("identity-presence".to_string())
            .spawn(move || hold_presence(presence.as_ref()))
            .map_err(|error| Failure::retryable(format!("start presence thread: {error}")))?;
        Forwarder::with_listener(listener, dial, log)
            .and_then(Forwarder::wait)
            .map_err(|error| Failure::retryable(format!("accept clients: {error}")))
    }

    fn activated_listener() -> Result<UnixListener, String> {
        if !one_socket_passed(|name| std::env::var(name).ok()) {
            return Err(
                "systemd passed in no socket. If strato-guest-identity.socket was skipped, \
                 another program already owns /run/spire/sockets/agent.sock"
                    .to_string(),
            );
        }
        // SAFETY: systemd's activation protocol, checked above, hands exactly
        // this descriptor to this process, and nothing else here has taken it.
        let listener = UnixListener::from(unsafe { OwnedFd::from_raw_fd(LISTEN_FDS_START) });
        listener
            .local_addr()
            .and_then(|_| listener.set_nonblocking(false))
            .map_err(|error| format!("the socket passed in is not usable: {error}"))?;
        Ok(listener)
    }

    /// Whether systemd passed exactly one socket, and to this process. A child
    /// inherits the variables of a parent that was activated, but not the socket.
    fn one_socket_passed(variable: impl Fn(&str) -> Option<String>) -> bool {
        let number = |name| variable(name).and_then(|value| value.parse::<u32>().ok());
        number("LISTEN_PID") == Some(std::process::id()) && number("LISTEN_FDS") == Some(1)
    }

    /// Keep one silent connection open so the host knows this daemon is here,
    /// independently of whether any identity can currently be issued.
    fn hold_presence(dial: &dyn Dial) -> ! {
        let mut delay = Duration::ZERO;
        let mut last = String::new();
        loop {
            let started = Instant::now();
            let state = match open_host(dial, ChannelRole::Presence) {
                Ok(mut host) => {
                    log("connected to the host identity service");
                    // Nothing is defined to arrive. Reading is how the daemon
                    // learns that the host, or this VM's placement, went away.
                    while matches!(host.read(&mut [0; 256]), Ok(count) if count > 0) {}
                    "lost the host identity service; reconnecting".to_string()
                }
                Err(error) => error.to_string(),
            };
            if state != last {
                log(&state);
                last = state;
            }
            let lasted = started.elapsed();
            if lasted > RETRY_CEILING {
                last.clear();
            }
            delay = retry_delay(delay, lasted);
            std::thread::sleep(jittered(delay));
        }
    }

    /// How long to wait after an attempt that `lasted` this long, when the wait
    /// before it was `previous`. A connection that lasted was healthy, so start
    /// over quickly.
    fn retry_delay(previous: Duration, lasted: Duration) -> Duration {
        if lasted > RETRY_CEILING {
            RETRY_FLOOR
        } else {
            (previous * 2).clamp(RETRY_FLOOR, RETRY_CEILING)
        }
    }

    /// Spread the VMs on a host over half the delay, so an agent restart does
    /// not bring all of them back at the same instant.
    fn jittered(delay: Duration) -> Duration {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |now| now.subsec_nanos());
        delay.mul_f64(0.5 + 0.5 * f64::from(nanos % 1_000) / 1_000.0)
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn jitter_stays_between_half_and_all_of_the_delay() {
            for _ in 0..100 {
                let delay = jittered(RETRY_CEILING);
                assert!(delay >= RETRY_CEILING / 2 && delay <= RETRY_CEILING);
            }
        }

        #[test]
        fn retries_slow_down_until_a_connection_lasts() {
            let mut delay = Duration::ZERO;
            let mut seconds = Vec::new();
            for _ in 0..8 {
                delay = retry_delay(delay, Duration::from_millis(5));
                seconds.push(delay.as_secs());
            }
            assert_eq!(seconds, [1, 2, 4, 8, 16, 32, 60, 60]);
            assert_eq!(retry_delay(delay, RETRY_CEILING * 2), RETRY_FLOOR);
        }

        #[test]
        fn only_one_socket_meant_for_this_process_is_taken() {
            let me = std::process::id().to_string();
            let passed = |pid: Option<&str>, count: Option<&str>| {
                one_socket_passed(|name| match name {
                    "LISTEN_PID" => pid.map(str::to_string),
                    "LISTEN_FDS" => count.map(str::to_string),
                    _ => None,
                })
            };
            assert!(passed(Some(&me), Some("1")));
            let other = (std::process::id() + 1).to_string();
            assert!(!passed(Some(&other), Some("1")));
            assert!(!passed(Some(&me), Some("2")));
            assert!(!passed(Some(&me), None));
            assert!(!passed(None, None));
        }
    }
}
