use super::*;
use tokio::io::DuplexStream;

const HEADER: &[u8] = b"{\"client_address\":\"fd12::2\",\"server_address\":\"fd12::1\",\"mtu\":16000,\"server_rsd_port\":54321,\"footprint\":1,\"peak_footprint\":2}\n";

fn packet(payload: &[u8]) -> Vec<u8> {
    let mut packet = vec![0; MIN_PACKET];
    packet[0] = 0x60;
    packet[4..6].copy_from_slice(&(payload.len() as u16).to_be_bytes());
    packet.extend_from_slice(payload);
    packet
}

fn framed(packet: &[u8]) -> Vec<u8> {
    let mut frame = (packet.len() as u32).to_be_bytes().to_vec();
    frame.extend_from_slice(packet);
    frame
}

async fn attach(
    reply: &[u8],
) -> (
    Result<(ProxyTunnelInfo, ProxyPacketStream<BufReader<DuplexStream>>), AttachError>,
    DuplexStream,
) {
    let (client, mut relay) = tokio::io::duplex(4096);
    let serve = async {
        let mut request = Vec::new();
        while request.last() != Some(&b'\n') {
            request.push(relay.read_u8().await.unwrap());
        }
        let request: serde_json::Value = serde_json::from_slice(&request).unwrap();
        assert_eq!(
            request,
            serde_json::json!({"op": "attach", "token": "session"})
        );
        relay.write_all(reply).await.unwrap();
        relay
    };
    tokio::join!(attach_proxy_stream(client, "session", None), serve)
}

#[tokio::test]
async fn frames_split_and_joined_packets_in_both_directions() {
    let (first, second) = (packet(b"first"), packet(&[7; 3000]));
    let mut reply = HEADER.to_vec();
    reply.extend(framed(&first));
    let (attached, mut relay) = attach(&reply).await;
    let (info, mut stream) = attached.unwrap();
    assert_eq!((info.mtu, info.server_rsd_port), (16000, 54321));
    let mut received = vec![0; first.len()];
    stream.read_exact(&mut received).await.unwrap();
    assert_eq!(received, first);

    let frame = framed(&second);
    let send = async {
        for chunk in frame.chunks(701) {
            relay.write_all(chunk).await.unwrap();
            tokio::task::yield_now().await;
        }
    };
    let mut received = vec![0; second.len()];
    let (read, ()) = tokio::join!(stream.read_exact(&mut received), send);
    read.unwrap();
    assert_eq!(received, second);

    let joined = [first.clone(), second.clone()].concat();
    stream.write_all(&joined[..17]).await.unwrap();
    stream.write_all(&joined[17..]).await.unwrap();
    stream.flush().await.unwrap();
    for expected in [first, second] {
        let mut frame = vec![0; expected.len() + 4];
        relay.read_exact(&mut frame).await.unwrap();
        assert_eq!(frame, framed(&expected));
    }
    drop(relay);
    assert_eq!(stream.read(&mut [0; 1]).await.unwrap(), 0);
}

#[tokio::test]
async fn rejections_keep_the_owner_and_never_look_like_lost_trust() {
    for (reply, status, detail) in [
        (
            r#"{"error":"busy","owner":"mac"}"#,
            Status::Blocked,
            "attach_busy:mac",
        ),
        (
            r#"{"error":"unauthorized"}"#,
            Status::Transport,
            "attach_unauthorized",
        ),
        (
            r#"{"error":"inner_unavailable"}"#,
            Status::Transport,
            "attach_inner_unavailable",
        ),
        ("{}", Status::Protocol, "attach_header"),
        (
            r#"{"client_address":"fd12::1","server_address":"fd12::1","mtu":16000,"server_rsd_port":1}"#,
            Status::Protocol,
            "attach_header",
        ),
        (
            r#"{"client_address":"fd12::2","server_address":"fd12::1","mtu":1279,"server_rsd_port":1}"#,
            Status::Protocol,
            "attach_header",
        ),
    ] {
        let (attached, _relay) = attach(format!("{reply}\n").as_bytes()).await;
        let error = attached.unwrap_err();
        assert_eq!((error.status(), error.detail().as_str()), (status, detail));
    }
    let (attached, _relay) = attach(&[b'x'; 9000][..MAX_HEADER as usize]).await;
    assert_eq!(attached.unwrap_err(), AttachError::Header);
    for token in ["", "a\nb", "a\rb"] {
        let (client, _relay) = tokio::io::duplex(64);
        assert_eq!(
            attach_proxy_stream(client, token, None).await.unwrap_err(),
            AttachError::Token
        );
    }
}

#[tokio::test]
async fn closed_relay_reports_transport_failure() {
    for sent in [&b""[..], &HEADER[..20], &HEADER[..HEADER.len() - 1]] {
        let (client, mut relay) = tokio::io::duplex(4096);
        let close = async {
            let _ = relay.read(&mut [0; 256]).await;
            relay.write_all(sent).await.unwrap();
            drop(relay);
        };
        let (attached, ()) = tokio::join!(attach_proxy_stream(client, "session", None), close);
        assert_eq!(
            attached.unwrap_err(),
            AttachError::Transport(io::ErrorKind::UnexpectedEof)
        );
    }
}

#[tokio::test]
async fn malformed_frames_are_rejected() {
    let mut mismatched = framed(&packet(b"body"));
    mismatched[9] = 9;
    let mut wrong_version = framed(&packet(b"body"));
    wrong_version[4] = 0x45;
    for frame in [
        10u32.to_be_bytes().to_vec(),
        (MAX_PACKET as u32 + 1).to_be_bytes().to_vec(),
        mismatched,
        wrong_version,
    ] {
        let (attached, _relay) = attach(&[HEADER, &frame].concat()).await;
        let error = attached.unwrap().1.read(&mut [0; 64]).await.unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
    }
    let (attached, relay) = attach(&[HEADER, &framed(&packet(b"cut"))[..20]].concat()).await;
    drop(relay);
    let error = attached.unwrap().1.read(&mut [0; 64]).await.unwrap_err();
    assert_eq!(error.kind(), io::ErrorKind::UnexpectedEof);
    let (attached, _relay) = attach(HEADER).await;
    let error = attached.unwrap().1.write_all(&[0x45; 40]).await;
    assert_eq!(error.unwrap_err().kind(), io::ErrorKind::InvalidData);
}

#[tokio::test]
async fn idle_reader_sends_heartbeats_between_whole_frames() {
    let (attached, mut relay) = attach(HEADER).await;
    let (_, mut stream) = attached.unwrap();
    tokio::time::pause();
    let started = Instant::now();
    let reading = tokio::spawn(async move {
        let mut buffer = [0; 64];
        let count = stream.read(&mut buffer).await.unwrap();
        (count, stream)
    });
    for beat in 1..=3 {
        assert_eq!(relay.read_u32().await.unwrap(), 0);
        assert!(started.elapsed() >= HEARTBEAT * beat);
        assert!(started.elapsed() < HEARTBEAT * (beat + 1));
    }
    relay.write_all(&framed(&packet(b"wake"))).await.unwrap();
    let (count, mut stream) = reading.await.unwrap();
    assert_eq!(count, MIN_PACKET + 4);
    let outgoing = packet(b"after");
    stream.write_all(&outgoing).await.unwrap();
    let mut frame = vec![0; outgoing.len() + 4];
    relay.read_exact(&mut frame).await.unwrap();
    assert_eq!(frame, framed(&outgoing));
}

#[tokio::test]
async fn idle_reader_drains_a_stalled_write_before_heartbeats() {
    let (attached, mut relay) = attach(HEADER).await;
    let (_, mut stream) = attached.unwrap();
    tokio::time::pause();
    let outgoing = packet(&[7; 6000]);
    stream.write_all(&outgoing).await.unwrap();
    assert!(!stream.wire_out.is_empty());
    let reading = tokio::spawn(async move { stream.read(&mut [0; 64]).await });
    tokio::time::sleep(HEARTBEAT * 2 + HEARTBEAT / 2).await;
    let received = tokio::time::timeout(HEARTBEAT * 3, async {
        let mut frame = vec![0; outgoing.len() + 4];
        relay.read_exact(&mut frame).await.unwrap();
        assert_eq!(frame, framed(&outgoing));
        for _ in 0..2 {
            assert_eq!(relay.read_u32().await.unwrap(), 0);
        }
    });
    received.await.unwrap();
    assert!(!reading.is_finished());
    reading.abort();
}

#[test]
fn shared_tunnel_host_uuid_is_deterministic_per_tunnel_endpoints() {
    let client: Ipv6Addr = "fd00::2".parse().unwrap();
    let server: Ipv6Addr = "fd00::1".parse().unwrap();
    let other_client: Ipv6Addr = "fd00::3".parse().unwrap();
    let info = ProxyTunnelInfo {
        client_address: client,
        server_address: server,
        mtu: 16000,
        server_rsd_port: 58783,
        footprint: 0,
        peak_footprint: 0,
    };
    let a = shared_tunnel_host_uuid(client, server);
    let b = shared_tunnel_host_uuid(client, server);
    let c = shared_tunnel_host_uuid(other_client, server);
    assert_eq!(a, b);
    assert_eq!(a, info.rsd_host_uuid());
    assert_ne!(a, c);
    assert_eq!(a.get_version_num(), 5);
}

#[test]
fn attach_error_detail_scrubs_unknown_error_and_owner() {
    for (error, owner, detail) in [
        ("secret-10.0.0.1", "device-id-123", "attach_rejected"),
        ("busy", "mac", "attach_busy:mac"),
        ("busy", "100.64.0.1", "attach_busy"),
        ("turn_stopped", "", "attach_turn_stopped"),
    ] {
        let refused = AttachError::Rejected(Box::new(Refusal {
            error: error.into(),
            owner: Some(owner.into()),
            ..Refusal::default()
        }));
        assert_eq!(refused.detail(), detail);
    }
}

#[tokio::test]
async fn the_turn_travels_with_the_request_and_the_holder_comes_back() {
    let wire: serde_json::Value =
        serde_json::from_str(include_str!("../../../Bridge/tests/fixtures/turn.json")).unwrap();
    for (call, expected) in [(false, "attach"), (true, "attach_in_call")] {
        let claim = TurnClaim {
            turn: "turn-1".into(),
            agent: "desk".into(),
            task: "Check the weather".into(),
            call,
        };
        let (client, mut relay) = tokio::io::duplex(4096);
        let serve = async {
            let mut line = Vec::new();
            BufReader::new(&mut relay)
                .read_until(b'\n', &mut line)
                .await
                .unwrap();
            let request: serde_json::Value = serde_json::from_slice(&line).unwrap();
            assert_eq!(request, wire[expected]);
            let reply = format!("{}\n", wire["busy"]);
            relay.write_all(reply.as_bytes()).await.unwrap();
        };
        let (attached, ()) =
            tokio::join!(attach_proxy_stream(client, "session", Some(&claim)), serve);
        let error = attached.unwrap_err();
        for text in [format!("{claim:?}"), format!("{error:?}"), error.detail()] {
            assert!(
                !text.contains("desk") && !text.contains("weather"),
                "{text}"
            );
        }
        let AttachError::Rejected(refusal) = error else {
            panic!("expected a refusal");
        };
        let holder = refusal.holder.unwrap();
        assert_eq!((holder.agent.as_str(), refusal.ahead), ("desk", 1));
        assert_eq!(
            (holder.task.as_str(), holder.since),
            ("Check the weather", 1_700_000_000)
        );
    }
}
