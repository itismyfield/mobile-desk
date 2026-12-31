use super::*;
use idevice::remote_pairing::RpPairingSocketProvider;
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::net::TcpListener;

#[test]
fn source_and_port_policy() {
    assert_eq!(source_for(DEVICE), Some(SOURCE));
    for ip in [
        Ipv4Addr::UNSPECIFIED,
        SOURCE,
        Ipv4Addr::new(10, 7, 0, 3),
        Ipv4Addr::new(127, 0, 0, 2),
    ] {
        assert!(source_for(ip).is_none())
    }
    for port in [0, 22, 443, 49151, 62078, 53001] {
        assert!(check_pair((SOURCE, 53001).into(), (DEVICE, port).into()).is_err());
        assert!(check_pair((SOURCE, port).into(), (DEVICE, 53001).into()).is_err());
    }
    for port in [49152, 65535] {
        assert!(check_pair((SOURCE, 53001).into(), (DEVICE, port).into()).is_ok());
        assert!(check_pair((LOCAL, 53001).into(), (DEVICE, port).into()).is_err());
    }
}

#[test]
fn limits_and_order() {
    let mut window = PortWindow::default();
    let pair = |client, service| Pair { client, service };
    let p = pair(53001, 49152);
    window.start_discovery(Deadline::after(90_000_000_000));
    let deadline = window.discovery;
    window.start_discovery(Deadline::after(90_000_000_000));
    assert_eq!(window.discovery, deadline);
    for i in 0..17 {
        assert_eq!(window.candidate(pair(53001 + i, 49152)), i < 16)
    }
    window.retire(p);
    assert!(window.candidate(pair(54000, 49152)));
    for i in 0..33 {
        assert_eq!(window.primary(pair(53001 + i, 49152)), i < 32)
    }
    assert!(window.candidates.is_empty());
    window.response(p, true, true, 1);
    window.response(p, true, false, 0);
    assert!(!window.follow_up(pair(54000, 60010), p));
    window.response(p, true, false, 1);
    for i in 0..7 {
        assert_eq!(window.follow_up(pair(54000 + i, 60010), p), i < 6)
    }
    for port in 60011..=60013 {
        assert!(window.follow_up(pair(54000, port), p))
    }
    assert_eq!(window.follow.front().unwrap().0, 60011);
    assert!(!window.primary(pair(55000, 62078)));
    assert!(window.primary(p));
    assert_eq!(window.follow.len(), 3);
    assert!(window.primary(pair(53001, 58104)));
    assert!(window.follow.is_empty());
}

struct Lease<'a>(&'a AtomicUsize);
impl Drop for Lease<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

#[tokio::test]
async fn eight_byte_loopback_and_release() {
    let count = AtomicUsize::new(0);
    for _ in 0..256 {
        let outcome = check_path(
            LOCAL,
            Deadline::after(1_000_000_000),
            &Cancel::default(),
            |pair| {
                assert!(pair.valid());
                count.fetch_add(1, Ordering::SeqCst);
                Ok(Lease(&count))
            },
        )
        .await;
        assert_eq!(count.load(Ordering::SeqCst), 0);
        if outcome != Err(Failure::Source) {
            assert_eq!(outcome, Ok(()));
            return;
        }
    }
    panic!("no eligible ephemeral pair")
}

#[tokio::test]
async fn bounded_discovery_only_identifies() {
    let server = (63000..64000)
        .find_map(|p| std::net::TcpListener::bind((LOCAL, p)).ok())
        .unwrap();
    server.set_nonblocking(true).unwrap();
    let server = TcpListener::from_std(server).unwrap();
    let port = server.local_addr().unwrap().port();
    let task = tokio::spawn(async move {
        let (client, _) = server.accept().await.unwrap();
        let mut socket = RpPairingSocket::new_device(client);
        socket.recv_plain().await.unwrap();
        socket.send_plain(serde_json::json!({"response":{"_1":{"handshake":{"_0":{"wireProtocolVersion":19}}}}}),0).await.unwrap();
        assert!(socket.recv_plain().await.is_err());
    });
    for _ in 0..128 {
        let stats = discover(
            LOCAL,
            &[port, 62078, 22, port],
            Deadline::after(2_000_000_000),
            Arc::default(),
            |_| Ok(()),
        )
        .await;
        if stats.stopped == Some(Failure::Source) {
            continue;
        }
        assert_eq!(stats.attempts, 1);
        assert_eq!(stats.selected, Some(port));
        assert_eq!(stats.peak, 1);
        task.await.unwrap();
        return;
    }
    panic!("no eligible ephemeral port")
}

#[tokio::test]
async fn deadline_cancels_before_permission() {
    let expired = Deadline(now());
    assert_eq!(
        check_path(LOCAL, expired, &Cancel::default(), |_| -> Outcome<()> {
            panic!()
        })
        .await,
        Err(Failure::Timeout)
    );
    let stop = Cancel::default();
    stop.cancel();
    assert_eq!(
        open(LOCAL, 49152, Deadline::after(1_000_000_000), &stop, |_| Ok(
            ()
        ))
        .await
        .unwrap_err(),
        Failure::Cancelled
    );
}

#[test]
fn pairing_magic_and_length_are_checked_across_reads() {
    let mut frame = Framing::default();
    frame.accept(b"RPPa").unwrap();
    frame.accept(b"iring\0\x03abcRPPairing\0\x02xy").unwrap();
    assert!(frame.accept(b"NotAFrame\0\x01x").is_err());
    assert!(Framing::default().accept(b"RPPairing\0\0").is_err());
}

#[tokio::test]
async fn partial_echo_rejects_a_single_changed_byte() {
    for bad in [false, true] {
        let (mut a, mut b) = tokio::io::duplex(3);
        let fake = async move {
            let mut data = *b"12345678";
            if bad {
                data[5] ^= 1
            }
            a.write_all(&data[..4]).await.unwrap();
            a.write_all(&data[4..]).await.unwrap();
            if !bad {
                let mut answer = [0; 8];
                a.read_exact(&mut answer).await.unwrap();
                assert_eq!(answer, data);
            }
        };
        let ((), result) = tokio::join!(fake, echo(&mut b, *b"12345678"));
        assert_eq!(result, if bad { Err(Failure::Challenge) } else { Ok(()) })
    }
}

#[test]
fn before_and_after_getsockname_must_match() {
    let local = SocketAddr::from((SOURCE, 53001));
    let target = SocketAddr::from((DEVICE, 49152));
    assert_eq!(
        check_connected(local, target, Ok(local), Ok(target)),
        Ok(())
    );
    for changed in [
        Ok((SOURCE, 53002).into()),
        Ok((LOCAL, 53001).into()),
        Ok((SOURCE, 0).into()),
        Err(io::ErrorKind::NotConnected.into()),
    ] {
        assert_eq!(
            check_connected(local, target, changed, Ok(target)),
            Err(Failure::Source)
        )
    }
    assert_eq!(
        check_connected(local, target, Ok(local), Ok((DEVICE, 60010).into())),
        Err(Failure::Source)
    )
}
