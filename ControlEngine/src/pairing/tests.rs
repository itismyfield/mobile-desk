use super::*;
use ed25519_dalek::{Signer, SigningKey};
use idevice::remote_pairing::RpPairingSocket;
use serde_json::json;
use tokio::io::DuplexStream;
use x25519_dalek::{X25519_BASEPOINT_BYTES as BASE, x25519};
const ID: &[u8] = b"MD-TEST-PEER-01";
type Socket = RpPairingSocket<DuplexStream>;

fn tlv(fields: &[(u8, &[u8])]) -> Vec<u8> {
    let mut out = vec![];
    for (kind, bytes) in fields {
        for piece in bytes.chunks(255) {
            out.extend([*kind, piece.len() as u8]);
            out.extend(piece);
        }
    }
    out
}
fn identity() -> Identity {
    Identity {
        id: ID.to_vec(),
        key: SigningKey::from_bytes(&[0x33; 32])
            .verifying_key()
            .to_bytes(),
    }
}
pub(crate) fn m2(client: [u8; 32], seed: u8) -> ([u8; 32], Vec<u8>) {
    let server = x25519([0x22; 32], BASE);
    let secret = x25519([0x22; 32], client);
    let sig = SigningKey::from_bytes(&[seed; 32]).sign(&[server.as_slice(), ID, &client].concat());
    let plain = tlv(&[(1, ID), (10, &sig.to_bytes())]);
    let encrypted = cipher(
        &secret,
        Some(b"Pair-Verify-Encrypt-Salt"),
        b"Pair-Verify-Encrypt-Info",
    )
    .unwrap()
    .encrypt(b"\0\0\0\0PV-Msg02".into(), plain.as_slice())
    .unwrap();
    (secret, tlv(&[(6, &[2]), (3, &server), (5, &encrypted)]))
}
#[test]
fn d55_vector_and_four_mutations() {
    let client = x25519([0x11; 32], BASE);
    let m1 = tlv(&[(6, &[1]), (3, &client)]);
    let (secret, mut packet) = m2(client, 0x33);
    let peer = identity();
    assert_eq!(
        hex::encode(client),
        "7b4e909bbe7ffe44c465a220037d608ee35897d31ef972f07f74892cb0f73f13"
    );
    assert_eq!(
        hex::encode(peer.key),
        "17cb79fb2b4120f2b1ec65e4198d6e08b28e813feb01e4a400839b85e18080ce"
    );
    assert_eq!(
        hex::encode(secret),
        "9e004098efc091d4ec2663b4e9f5cfd4d7064571690b4bea97ab146ab9f35056"
    );
    assert_eq!(
        hex::encode(&packet),
        concat!(
            "06010203200faa684ed28867b97f4a6a2dee5df8ce974e76b7018e3f22a1c4cf2678570f200563",
            "5502df676f6aa6ea1adb21428b590002de8d3d3842b2d2b917419359e157b9e9",
            "2f8da9b892a2297d2035bcda842da4b02cac53d4563b4f9c815090369a9d1b5d",
            "1c11f68969bd08ba87378ccf9e612a3ce16c43cf7ca88d284b5a8092d14a1007",
            "8acb2e"
        )
    );
    let key = crypto::derive(
        &secret,
        Some(b"Pair-Verify-Encrypt-Salt"),
        b"Pair-Verify-Encrypt-Info",
    )
    .unwrap();
    assert_eq!(
        hex::encode(*key),
        "1629fe1ca955c6333ffcf020cfdfd64e51dd42dfdc22c5801a0e700eabb0566c"
    );
    use ring::{aead, hkdf, signature};
    let salt = hkdf::Salt::new(hkdf::HKDF_SHA512, b"Pair-Verify-Encrypt-Salt");
    let mut reference = [0; 32];
    salt.extract(&secret)
        .expand(&[b"Pair-Verify-Encrypt-Info"], &aead::CHACHA20_POLY1305)
        .unwrap()
        .fill(&mut reference)
        .unwrap();
    assert_eq!(*key, reference);
    let mut encrypted = packet[39..].to_vec();
    let plain = aead::LessSafeKey::new(
        aead::UnboundKey::new(&aead::CHACHA20_POLY1305, &reference).unwrap(),
    )
    .open_in_place(
        aead::Nonce::assume_unique_for_key(*b"\0\0\0\0PV-Msg02"),
        aead::Aad::empty(),
        &mut encrypted,
    )
    .unwrap();
    let signed = [&packet[5..37], ID, &client].concat();
    signature::UnparsedPublicKey::new(&signature::ED25519, peer.key)
        .verify(&signed, &plain[19..])
        .unwrap();
    verify_m2(&m1, &packet, &secret, &peer).unwrap();
    negative_checks(&m1, &packet, &secret, &peer).unwrap();
    assert_eq!(verify_m2(&m1, &packet, &[0; 32], &peer), Err(Unverified));
    let mut other = identity();
    other.key = SigningKey::from_bytes(&[7; 32]).verifying_key().to_bytes();
    assert_eq!(verify_m2(&m1, &packet, &secret, &other), Err(Mismatch));
    other = identity();
    other.id = b"MD-TEST-PEER-02".to_vec();
    assert_eq!(verify_m2(&m1, &packet, &secret, &other), Err(Mismatch));
    let different = tlv(&[(6, &[1]), (3, &x25519([6; 32], BASE))]);
    assert_eq!(
        verify_m2(&different, &packet, &secret, &peer),
        Err(Mismatch)
    );
    *packet.last_mut().unwrap() ^= 1;
    assert_eq!(verify_m2(&m1, &packet, &secret, &peer), Err(Unverified));
}
#[test]
fn strict_tlv() {
    assert_eq!(
        Fields::parse(&[1, 1, 2, 1, 1, 3])
            .unwrap()
            .value(1)
            .unwrap(),
        [2, 3]
    );
    for bad in [&[1, 1, 2, 2, 0, 1, 1, 3][..], &[1], &[1, 3, 2]] {
        assert!(Fields::parse(bad).is_err())
    }
}

async fn send(socket: &mut impl Provider, bytes: &[u8], seq: usize) {
    socket
        .send_plain(
            json!({"event":{"_0":{"pairingData":{"_0":{"data":STANDARD.encode(bytes)}}}}}),
            seq,
        )
        .await
        .unwrap()
}
async fn read(socket: &mut impl Provider) -> Fields {
    Fields::parse(&data::<Socket>(&socket.recv_plain().await.unwrap()).unwrap()).unwrap()
}

#[tokio::test]
async fn d56_real_client_m3_is_gated() {
    for (case, expected) in [
        (0, None),
        (1, Some(Unverified)),
        (2, Some(Mismatch)),
        (3, Some(Rejected)),
        (4, Some(Unverified)),
        (5, Some(Rejected)),
    ] {
        let (a, b) = tokio::io::duplex(16384);
        let fake = async move {
            let mut sock = Socket::new_device(a);
            sock.recv_plain().await.unwrap();
            sock.send_plain(
                json!({"response":{"_1":{"handshake":{"_0":{"wireProtocolVersion":19}}}}}),
                0,
            )
            .await
            .unwrap();
            let client = read(&mut sock).await.key().unwrap();
            let (secret, mut p) = m2(client, if case == 2 { 7 } else { 0x33 });
            match case {
                1 => p.truncate(37),
                3 => p = tlv(&[(6, &[2]), (7, &[2])]),
                4 => *p.last_mut().unwrap() ^= 1,
                _ => {}
            }
            send(&mut sock, &p, 1).await;
            if case == 0 || case == 5 {
                assert_eq!(read(&mut sock).await.value(6).unwrap(), [3]);
                send(
                    &mut sock,
                    if case == 5 {
                        &[6, 1, 4, 7, 1, 2]
                    } else {
                        &[6, 1, 4]
                    },
                    2,
                )
                .await;
                if case == 0 {
                    let request = sock.recv_plain().await.unwrap();
                    let bytes = Socket::deserialize_bytes(
                        field(&request, &["message", "streamEncrypted", "_0"])
                            .unwrap()
                            .clone(),
                    )
                    .unwrap();
                    let nonce = (&[0u8; 12]).into();
                    let plain = cipher(&secret, None, b"ClientEncrypt-main")
                        .unwrap()
                        .decrypt(nonce, bytes.as_slice())
                        .unwrap();
                    let value: serde_json::Value = serde_json::from_slice(&plain).unwrap();
                    assert_eq!(
                        value["request"]["_0"]["createListener"]["key"],
                        STANDARD.encode(secret)
                    );
                    let answer = cipher(&secret, None, b"ServerEncrypt-main")
                        .unwrap()
                        .encrypt(
                            nonce,
                            br#"{"response":{"_1":{"createListener":{"port":60001}}}}"#.as_slice(),
                        )
                        .unwrap();
                    sock.send_encrypted(answer, 3).await.unwrap();
                }
            }
            assert!(sock.recv_plain().await.is_err());
        };
        let real = async move {
            let trust = Trust {
                peer: identity(),
                file: RpPairingFile::generate("test"),
            };
            let verified = authenticate(Socket::new(b), trust, false, &mut Stage::None).await?;
            verified.create_tcp_listener(49152).await.map(|(p, _)| p)
        };
        let ((), result) = tokio::join!(fake, real);
        assert_eq!(result, expected.map_or(Ok(60001), Err));
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum SetupProof {
    Valid,
    BadSignature,
    WrongAccount,
    Missing,
    Disconnected,
}

fn setup_proof(secret: &[u8], proof: SetupProof) -> Vec<u8> {
    if proof == SetupProof::Missing {
        return tlv(&[(6, &[5])]);
    }
    let mut info = vec![0xe5];
    for s in [
        "accountID",
        if proof == SetupProof::WrongAccount {
            "MD-TEST-PEER-02"
        } else {
            "MD-TEST-PEER-01"
        },
        "model",
        "test",
        "name",
        "test",
        "remotepairing_udid",
        "test",
        "altIRK",
    ] {
        info.push(0x40 + s.len() as u8);
        info.extend(s.as_bytes());
    }
    info.push(0x80);
    info.extend([9; 16]);
    let material = crypto::derive(
        secret,
        Some(b"Pair-Setup-Controller-Sign-Salt"),
        b"Pair-Setup-Controller-Sign-Info",
    )
    .unwrap();
    let key = identity().key;
    let mut signature = SigningKey::from_bytes(&[0x33; 32])
        .sign(&[material.as_slice(), ID, &key].concat())
        .to_bytes();
    if proof == SetupProof::BadSignature {
        signature[0] ^= 1
    }
    let plain = tlv(&[(1, ID), (3, &key), (10, &signature), (17, &info)]);
    let enc = cipher(
        secret,
        Some(b"Pair-Setup-Encrypt-Salt"),
        b"Pair-Setup-Encrypt-Info",
    )
    .unwrap()
    .encrypt(b"\0\0\0\0PS-Msg05".into(), plain.as_slice())
    .unwrap();
    tlv(&[(6, &[5]), (5, &enc)])
}

#[tokio::test]
async fn d56_real_pairable_host_m5_before_commit() {
    use SetupProof::*;
    for (proof, error) in [
        (Valid, None),
        (BadSignature, Some(Mismatch)),
        (WrongAccount, Some(Mismatch)),
        (Missing, Some(Unverified)),
        (Disconnected, Some(Transport)),
    ] {
        let (a, b) = tokio::io::duplex(16384);
        let host = enroll(
            Socket::new_device(a),
            crate::registration::Material::generate(
                uuid::Uuid::new_v4(),
                "test".into(),
                "test".into(),
                crate::Deadline::after(10_000_000_000),
            ),
        );
        let fake = setup_client(Socket::new(b), proof);
        let (result, ()) = tokio::join!(host, fake);
        if let Some(error) = error {
            assert_eq!(result.err(), Some(error))
        } else {
            let trust = Trust::parse(&result.unwrap()).unwrap();
            assert_eq!(trust.peer.id, ID);
            assert_eq!(trust.peer.key, identity().key);
        }
    }
}

#[cfg(any(feature = "private-proof", feature = "verified-device"))]
pub(crate) fn sample_trust() -> Secret {
    Trust {
        peer: identity(),
        file: RpPairingFile::generate("test"),
    }
    .pack()
    .unwrap()
}

#[test]
fn m5_missing_and_cross_session() {
    let proof = setup_proof(&[5; 64], SetupProof::Valid);
    assert_eq!(verify_m5(&proof, &[4; 64], ID).err(), Some(Unverified));
    assert_eq!(verify_m5(&proof, &[5; 64], b"other").err(), Some(Mismatch));
    assert_eq!(verify_m5(&[6, 1, 5], &[5; 64], ID).err(), Some(Unverified));
    assert!(Trust::parse(&[]).is_err());
    assert!(Trust::parse(&vec![1; 65536]).is_err());
}

pub(crate) async fn setup_client(mut sock: impl Provider, proof: SetupProof) {
    use idevice_srp::{client::SrpClient, groups::G_3072};
    sock.send_plain(json!({"request":{"_0":{"handshake":{"_0":{}}}}}), 0)
        .await
        .unwrap();
    let handshake = sock.recv_plain().await.unwrap();
    assert_eq!(
        field(
            &handshake,
            &[
                "response",
                "_1",
                "handshake",
                "_0",
                "deviceOptions",
                "allowsPinlessPairing"
            ]
        )
        .and_then(Value::as_boolean),
        Some(true)
    );
    send(&mut sock, &[6, 1, 1], 1).await;
    let challenge = read(&mut sock).await;
    let srp = SrpClient::<sha2::Sha512>::new(&G_3072);
    let private = [9; 32];
    let verifier = srp
        .process_reply(
            &private,
            b"Pair-Setup",
            b"000000",
            challenge.value(2).unwrap(),
            challenge.value(3).unwrap(),
            false,
        )
        .unwrap();
    send(
        &mut sock,
        &tlv(&[
            (6, &[3]),
            (3, &srp.compute_public_ephemeral(&private)),
            (4, verifier.proof()),
        ]),
        2,
    )
    .await;
    verifier
        .verify_server(read(&mut sock).await.value(4).unwrap())
        .unwrap();
    if proof == SetupProof::Disconnected {
        return;
    }
    send(&mut sock, &setup_proof(verifier.key(), proof), 3).await;
    if proof != SetupProof::Valid {
        assert!(sock.recv_plain().await.is_err())
    } else {
        assert_eq!(read(&mut sock).await.value(6).unwrap(), [6])
    }
}
