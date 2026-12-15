//! STR-381: the host's exec admission contract, checked against the real guest
//! decoder and framer.
//!
//! `fixtures/exec_frame_contract.json` is written by the Swift host's
//! production encoder (`GuestExecFrameContractTests` in the agent package
//! checks that it still matches). Every line in it must decode here exactly
//! when the fixture says it does, and every line the host admits must decode.

use std::io::{self, Cursor};

use serde::Deserialize;
use strato_sandbox_init::protocol::{
    decode_request, read_request_line, read_vm_control_line, Request, MAX_REQUEST_LINE_BYTES,
};

#[derive(Deserialize)]
struct Fixture {
    max_request_line_bytes: usize,
    cases: Vec<Case>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Case {
    name: String,
    guest_decodes: bool,
    admitted: bool,
    line: String,
}

fn fixture() -> Fixture {
    serde_json::from_str(include_str!("fixtures/exec_frame_contract.json")).expect("fixture parses")
}

#[test]
fn host_and_guest_agree_on_the_line_ceiling() {
    assert_eq!(fixture().max_request_line_bytes, MAX_REQUEST_LINE_BYTES);
}

#[test]
fn host_encoded_geometry_decodes_exactly_where_the_fixture_says() {
    for case in fixture().cases {
        let decoded = decode_request(&case.line);
        assert_eq!(
            decoded.is_ok(),
            case.guest_decodes,
            "{}: {:?}",
            case.name,
            decoded
        );
        // Admission is stricter than the decoder (it also refuses zero), never
        // looser: nothing the host admits may fail to decode.
        if case.admitted {
            assert!(
                case.guest_decodes,
                "{} is admitted but undecodable",
                case.name
            );
        }
        if let Ok(request) = decoded {
            let kind_matches = if case.name.starts_with("exec") {
                matches!(request, Request::Exec { .. })
            } else {
                matches!(request, Request::Resize { .. })
            };
            assert!(kind_matches, "{} decoded as {:?}", case.name, request);
        }

        // Each fixture line also has to get through both framers as one line.
        let mut framed = case.line.clone().into_bytes();
        framed.push(b'\n');
        let mut line = String::new();
        assert_eq!(
            read_request_line(&mut Cursor::new(&framed), &mut line).unwrap(),
            framed.len()
        );
        assert_eq!(
            read_vm_control_line(&mut Cursor::new(&framed), &mut line).unwrap(),
            framed.len()
        );
    }
}

/// An exec line of exactly `len` bytes, newline included, in the shape the
/// host writes.
fn exec_line_of(len: usize) -> Vec<u8> {
    let head = br#"{"type":"exec","session_id":"6F1B7E52-3C0A-4D7E-9B5F-2A4C8D1E0F93","tty":false,"argv":["\/bin\/true",""#;
    let tail = b"\"]}\n";
    let mut line = head.to_vec();
    line.resize(len - tail.len(), b'x');
    line.extend_from_slice(tail);
    assert_eq!(line.len(), len);
    line
}

#[test]
fn an_exec_line_at_the_ceiling_is_read_on_both_channels_and_one_byte_more_is_not() {
    let at_limit = exec_line_of(MAX_REQUEST_LINE_BYTES);
    let mut line = String::new();
    assert_eq!(
        read_request_line(&mut Cursor::new(&at_limit), &mut line).unwrap(),
        MAX_REQUEST_LINE_BYTES
    );
    assert!(matches!(decode_request(&line), Ok(Request::Exec { .. })));
    assert_eq!(
        read_vm_control_line(&mut Cursor::new(&at_limit), &mut line).unwrap(),
        MAX_REQUEST_LINE_BYTES
    );
    assert!(matches!(decode_request(&line), Ok(Request::Exec { .. })));

    let over_limit = exec_line_of(MAX_REQUEST_LINE_BYTES + 1);
    assert_eq!(
        read_request_line(&mut Cursor::new(&over_limit), &mut line)
            .unwrap_err()
            .kind(),
        io::ErrorKind::InvalidData
    );
    assert_eq!(
        read_vm_control_line(&mut Cursor::new(&over_limit), &mut line)
            .unwrap_err()
            .kind(),
        io::ErrorKind::InvalidData
    );
}
