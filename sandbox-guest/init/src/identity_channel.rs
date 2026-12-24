//! Opening handshake of the guest identity channel (STR-170, STR-172).
//!
//! The guest dials the host on [`GUEST_IDENTITY_VSOCK_PORT`], one vsock
//! connection per Workload API client. The first line each way is JSON:
//! [`ChannelOpen`] from the guest, [`ChannelReply`] from the host. After
//! `ready` on a [`ChannelRole::Stream`] connection both directions are raw
//! Workload API bytes that the guest forwards without parsing.
//!
//! The channel carries no identity claim. The host knows which guest dialed
//! from the transport itself, so nothing a guest writes here can select one.

use std::io::{self, Read, Write};

use serde::{Deserialize, Serialize};

/// Host port of the identity channel. Separate from the control port, which
/// the guest listens on and the host dials.
pub const GUEST_IDENTITY_VSOCK_PORT: u32 = 1025;

pub const CHANNEL_PROTOCOL_VERSION: u32 = 1;

/// Bound on a handshake line in either direction, newline included.
pub const MAX_HANDSHAKE_LINE_BYTES: usize = 1024;

/// Where SPIFFE-aware software in the guest finds the Workload API.
pub const WORKLOAD_API_SOCKET_PATH: &str = "/run/spire/sockets/agent.sock";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ChannelRole {
    /// Carries one Workload API client.
    Stream,
    /// Held open and otherwise silent. It tells the host that a forwarder is
    /// installed and compatible, whether or not anything in the guest is
    /// currently asking for an identity.
    Presence,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename = "open")]
pub struct ChannelOpen {
    pub protocol_version: u32,
    pub role: ChannelRole,
    pub forwarder_version: String,
}

impl ChannelOpen {
    pub fn new(role: ChannelRole) -> Self {
        Self {
            protocol_version: CHANNEL_PROTOCOL_VERSION,
            role,
            forwarder_version: env!("CARGO_PKG_VERSION").to_string(),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RefusalReason {
    /// Identity is not enabled for this workload.
    Disabled,
    /// The host does not speak this forwarder's protocol version.
    UnsupportedVersion,
    /// The workload is not, or is no longer, placed on this host.
    NotPlaced,
    /// The host is at its connection limit for this guest.
    Busy,
    /// A reason added by a newer host.
    #[serde(other)]
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ChannelReply {
    Ready,
    Refused {
        reason: RefusalReason,
        #[serde(default)]
        message: String,
    },
}

/// Send the opening line and read the host's answer.
///
/// The reply is read one byte at a time: the host may send Workload API bytes
/// immediately after `ready`, and they belong to the client.
pub fn open_channel<S: Read + Write>(
    stream: &mut S,
    open: &ChannelOpen,
) -> io::Result<ChannelReply> {
    let mut line = serde_json::to_vec(open)?;
    line.push(b'\n');
    stream.write_all(&line)?;
    stream.flush()?;

    line.clear();
    let mut byte = [0u8; 1];
    loop {
        stream.read_exact(&mut byte)?;
        if byte[0] == b'\n' {
            break;
        }
        line.push(byte[0]);
        if line.len() >= MAX_HANDSHAKE_LINE_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "identity channel reply exceeds the handshake limit",
            ));
        }
    }
    serde_json::from_slice(&line).map_err(|error| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!("undecodable identity channel reply: {error}"),
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Peer {
        incoming: io::Cursor<Vec<u8>>,
        sent: Vec<u8>,
    }

    impl Read for Peer {
        fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
            self.incoming.read(buffer)
        }
    }

    impl Write for Peer {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            self.sent.extend_from_slice(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    fn peer(reply: &[u8]) -> Peer {
        Peer {
            incoming: io::Cursor::new(reply.to_vec()),
            sent: Vec::new(),
        }
    }

    #[test]
    fn ready_leaves_the_bytes_that_follow_for_the_client() {
        let mut peer = peer(b"{\"type\":\"ready\"}\nPRI * HTTP/2.0");
        let reply = open_channel(&mut peer, &ChannelOpen::new(ChannelRole::Stream)).unwrap();
        assert_eq!(reply, ChannelReply::Ready);

        let mut rest = String::new();
        peer.read_to_string(&mut rest).unwrap();
        assert_eq!(rest, "PRI * HTTP/2.0");

        let sent: serde_json::Value = serde_json::from_slice(&peer.sent).unwrap();
        assert_eq!(sent["type"], "open");
        assert_eq!(sent["protocol_version"], 1);
        assert_eq!(sent["role"], "stream");
        assert_eq!(peer.sent.last(), Some(&b'\n'));
    }

    #[test]
    fn a_refusal_reason_from_a_newer_host_still_decodes() {
        let mut peer = peer(b"{\"type\":\"refused\",\"reason\":\"quota\",\"extra\":1}\n");
        let reply = open_channel(&mut peer, &ChannelOpen::new(ChannelRole::Presence)).unwrap();
        assert_eq!(
            reply,
            ChannelReply::Refused {
                reason: RefusalReason::Unknown,
                message: String::new()
            }
        );
    }

    #[test]
    fn truncated_oversized_and_malformed_replies_fail() {
        let open = ChannelOpen::new(ChannelRole::Stream);
        let truncated = open_channel(&mut peer(b"{\"type\":\"ready\"}"), &open).unwrap_err();
        assert_eq!(truncated.kind(), io::ErrorKind::UnexpectedEof);

        let long = vec![b'x'; MAX_HANDSHAKE_LINE_BYTES + 1];
        let oversized = open_channel(&mut peer(&long), &open).unwrap_err();
        assert_eq!(oversized.kind(), io::ErrorKind::InvalidData);

        let malformed = open_channel(&mut peer(b"HTTP/1.1 400\n"), &open).unwrap_err();
        assert_eq!(malformed.kind(), io::ErrorKind::InvalidData);
    }
}
