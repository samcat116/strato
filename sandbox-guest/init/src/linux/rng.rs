//! Replacing the kernel random generator's state in a restored guest.
//!
//! Every guest restored from one snapshot resumes with the same generator key,
//! so until that key is replaced they all produce the same "random" bytes.
//! Writing to `/dev/urandom` does not replace it: the bytes only join the input
//! pool, and the kernel (5.18 and later) keeps the old key until its next
//! scheduled reseed, up to a minute away.

use std::{fs::File, os::fd::AsRawFd as _};

use strato_sandbox_init::protocol::decode_base64;

/// The kernel's `struct rand_pool_info` with room for one host seed.
#[repr(C)]
struct RandPoolInfo {
    entropy_count: libc::c_int,
    buf_size: libc::c_int,
    buf: [u8; SEED_BYTES],
}

/// One full seed of the generator, and the least the host may send.
const SEED_BYTES: usize = 32;

// The kernel encodes only the two leading ints in the request number.
nix::ioctl_write_ptr_bad!(
    add_entropy,
    nix::request_code_write!(b'R', 0x03, std::mem::size_of::<[libc::c_int; 2]>()),
    RandPoolInfo
);
nix::ioctl_none_bad!(reseed_crng, nix::request_code_none!(b'R', 0x07));

/// Mix the host's bytes into the pool and force a new generator key from it.
/// When this returns `Ok`, no later read can repeat what another restore of the
/// same snapshot reads. Returns the decoded bytes.
pub(super) fn reseed(b64: &str) -> Result<Vec<u8>, String> {
    let bytes = decode_base64(b64).map_err(|e| format!("bad base64: {e}"))?;
    if bytes.len() < SEED_BYTES {
        return Err(format!(
            "at least {SEED_BYTES} bytes of entropy are required"
        ));
    }
    let device = File::options()
        .write(true)
        .open("/dev/urandom")
        .map_err(|e| format!("open /dev/urandom: {e}"))?;
    for chunk in bytes.chunks(SEED_BYTES) {
        let mut info = RandPoolInfo {
            entropy_count: (chunk.len() * 8) as libc::c_int,
            buf_size: chunk.len() as libc::c_int,
            buf: [0; SEED_BYTES],
        };
        info.buf[..chunk.len()].copy_from_slice(chunk);
        // Credited, so that a snapshot taken before the generator was ready
        // becomes ready here; the forced reseed below refuses otherwise.
        unsafe { add_entropy(device.as_raw_fd(), &info) }
            .map_err(|e| format!("RNDADDENTROPY: {e}"))?;
    }
    unsafe { reseed_crng(device.as_raw_fd()) }.map_err(|e| format!("RNDRESEEDCRNG: {e}"))?;
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn request_numbers_match_the_kernel_header() {
        // <linux/random.h>: _IOW('R', 0x03, int[2]) and _IO('R', 0x07).
        assert_eq!(
            nix::request_code_write!(b'R', 0x03, std::mem::size_of::<[libc::c_int; 2]>()),
            0x4008_5203
        );
        assert_eq!(nix::request_code_none!(b'R', 0x07), 0x5207);
        assert_eq!(std::mem::size_of::<RandPoolInfo>(), 8 + SEED_BYTES);
    }

    #[test]
    fn a_short_or_malformed_seed_is_refused() {
        assert!(reseed("c2VlZA==").is_err());
        assert!(reseed("not base64!").is_err());
    }
}
