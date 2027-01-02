package proxy

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

func makeTestTrust(t *testing.T) ([]byte, ed25519.PublicKey, ed25519.PrivateKey, string, string) {
	t.Helper()
	hostPub, hostPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	peerPub, peerPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	hostID := "host-unit-test-uuid"
	peerID := "device-unit-test-account"
	plistXML := fmt.Sprintf(
		`<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>identifier</key><string>%s</string><key>public_key</key><data>%s</data><key>private_key</key><data>%s</data></dict></plist>`,
		hostID,
		base64.StdEncoding.EncodeToString(hostPub),
		base64.StdEncoding.EncodeToString(hostPriv.Seed()),
	)
	var out bytes.Buffer
	out.WriteByte(1)
	var n [2]byte
	binary.BigEndian.PutUint16(n[:], uint16(len(plistXML)))
	out.Write(n[:])
	out.WriteString(plistXML)
	out.Write(peerPub)
	out.WriteString(peerID)
	return out.Bytes(), hostPub, peerPriv, hostID, peerID
}

type mockTLSPSKServer struct {
	conn     net.Conn
	keys     tlsKeyBlock
	readSeq  uint64
	writeSeq uint64
	mu       sync.Mutex
	readBuf  []byte
}

func acceptTLSPSK(conn net.Conn, psk []byte, suite tlsPSKSuite) (*mockTLSPSKServer, error) {
	ct, payload, err := readTLSRecord(conn)
	if err != nil || ct != tlsContentHandshake {
		return nil, ErrProtocol
	}
	msgs, err := parseTLSHandshakeMessages(payload)
	if err != nil || len(msgs) != 1 || msgs[0][0][0] != tlsHSClientHello {
		return nil, ErrProtocol
	}
	chBody := msgs[0][1]
	if len(chBody) < 34 {
		return nil, ErrProtocol
	}
	clientRandom := bytes.Clone(chBody[2:34])
	transcript := append([]byte(nil), payload...)

	serverRandom := make([]byte, 32)
	if _, err := io.ReadFull(rand.Reader, serverRandom); err != nil {
		return nil, err
	}
	var shBody bytes.Buffer
	shBody.Write([]byte{0x03, 0x03})
	shBody.Write(serverRandom)
	shBody.WriteByte(0x00)
	var cs [2]byte
	binary.BigEndian.PutUint16(cs[:], uint16(suite))
	shBody.Write(cs[:])
	shBody.WriteByte(0x00)

	sh := makeTLSHandshake(tlsHSServerHello, shBody.Bytes())
	shd := makeTLSHandshake(tlsHSServerHelloDone, nil)
	combined := append(sh, shd...)
	transcript = append(transcript, combined...)
	if _, err := conn.Write(makeTLSRecord(tlsContentHandshake, combined)); err != nil {
		return nil, err
	}

	ct, ckePayload, err := readTLSRecord(conn)
	if err != nil || ct != tlsContentHandshake {
		return nil, ErrProtocol
	}
	transcript = append(transcript, ckePayload...)

	ct, _, err = readTLSRecord(conn)
	if err != nil || ct != tlsContentChangeCipherSpec {
		return nil, ErrProtocol
	}

	master := deriveMasterSecret(psk, clientRandom, serverRandom, suite)
	defer clear(master)
	keys := deriveKeyBlock(master, clientRandom, serverRandom, suite)

	ct, encClientFin, err := readTLSRecord(conn)
	if err != nil || ct != tlsContentHandshake {
		return nil, ErrProtocol
	}
	clientFin, err := decryptTLSRecord(keys.clientWriteKey, keys.clientMACKey, 0, tlsContentHandshake, encClientFin, suite)
	if err != nil {
		return nil, err
	}
	expectedClientVD := finishedVerifyData(master, []byte("client finished"), transcript, suite)
	if len(clientFin) < 16 || clientFin[0] != tlsHSFinished || !bytes.Equal(clientFin[4:16], expectedClientVD) {
		return nil, ErrProtocol
	}
	transcript = append(transcript, clientFin...)

	if _, err := conn.Write(makeTLSRecord(tlsContentChangeCipherSpec, []byte{0x01})); err != nil {
		return nil, err
	}
	serverVD := finishedVerifyData(master, []byte("server finished"), transcript, suite)
	serverFin := makeTLSHandshake(tlsHSFinished, serverVD)
	encServerFin, err := encryptTLSRecord(keys.serverWriteKey, keys.serverMACKey, 0, tlsContentHandshake, serverFin, suite)
	if err != nil {
		return nil, err
	}
	if _, err := conn.Write(makeTLSRecord(tlsContentHandshake, encServerFin)); err != nil {
		return nil, err
	}

	return &mockTLSPSKServer{
		conn:     conn,
		keys:     keys,
		readSeq:  1,
		writeSeq: 1,
	}, nil
}

func (s *mockTLSPSKServer) readAppData() ([]byte, error) {
	ct, payload, err := readTLSRecord(s.conn)
	if err != nil || ct != tlsContentAppData {
		return nil, ErrProtocol
	}
	plain, err := decryptTLSRecord(s.keys.clientWriteKey, s.keys.clientMACKey, s.readSeq, tlsContentAppData, payload, s.keys.suite)
	if err != nil {
		return nil, err
	}
	s.readSeq++
	return plain, nil
}

func (s *mockTLSPSKServer) writeAppData(data []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	enc, err := encryptTLSRecord(s.keys.serverWriteKey, s.keys.serverMACKey, s.writeSeq, tlsContentAppData, data, s.keys.suite)
	if err != nil {
		return err
	}
	s.writeSeq++
	_, err = s.conn.Write(makeTLSRecord(tlsContentAppData, enc))
	return err
}

func (s *mockTLSPSKServer) readIPv6Packet() ([]byte, error) {
	for {
		if len(s.readBuf) >= 40 {
			total := 40 + int(binary.BigEndian.Uint16(s.readBuf[4:6]))
			if len(s.readBuf) >= total {
				pkt := bytes.Clone(s.readBuf[:total])
				s.readBuf = append(s.readBuf[:0], s.readBuf[total:]...)
				return pkt, nil
			}
		}
		chunk, err := s.readAppData()
		if err != nil {
			return nil, err
		}
		s.readBuf = append(s.readBuf, chunk...)
	}
}

type mockRemotePairingDevice struct {
	hostPub        ed25519.PublicKey
	peerPriv       ed25519.PrivateKey
	hostID         string
	peerID         string
	suite          tlsPSKSuite
	primaryPort    uint16
	tunnelPort     uint16
	rsdPort        uint16
	tunnelCount    atomic.Int32
	receivedICMP6  atomic.Int32
	mu             sync.Mutex
	activePSK      []byte
	activeInner    *mockTLSPSKServer
	rejectNextAuth bool
}

func newMockDevice(hostPub ed25519.PublicKey, peerPriv ed25519.PrivateKey, hostID, peerID string, suite tlsPSKSuite) *mockRemotePairingDevice {
	return &mockRemotePairingDevice{
		hostPub:     hostPub,
		peerPriv:    peerPriv,
		hostID:      hostID,
		peerID:      peerID,
		suite:       suite,
		primaryPort: 49152,
		tunnelPort:  55100,
		rsdPort:     58783,
	}
}

func (m *mockRemotePairingDevice) dial(ctx context.Context, port uint16) (net.Conn, error) {
	client, server := net.Pipe()
	switch port {
	case m.primaryPort:
		go m.serveControl(server)
		return client, nil
	case m.tunnelPort:
		go m.serveTunnel(server)
		return client, nil
	default:
		_ = client.Close()
		_ = server.Close()
		return nil, ErrInnerUnavailable
	}
}

func (m *mockRemotePairingDevice) serveControl(conn net.Conn) {
	defer func() { _ = conn.Close() }()
	hsEnv, err := readRPFrame(conn)
	if err != nil {
		return
	}
	if _, ok := mapPath(hsEnv, "message", "plain", "_0", "request", "_0", "handshake"); !ok {
		return
	}
	_ = writeRPFrame(conn, map[string]any{
		"message": map[string]any{
			"plain": map[string]any{
				"_0": map[string]any{
					"response": map[string]any{
						"_1": map[string]any{
							"handshake": map[string]any{
								"_0": map[string]any{
									"wireProtocolVersion":                 19,
									"minimumSupportedWireProtocolVersion": 8,
								},
							},
						},
					},
				},
			},
		},
		"originatedBy":   "device",
		"sequenceNumber": 0,
	})

	m1Env, err := readRPFrame(conn)
	if err != nil {
		return
	}
	m1Bytes, err := extractPairingData(m1Env)
	if err != nil {
		return
	}
	m1Fields, err := checkTLVState(m1Bytes, 1)
	if err != nil {
		return
	}
	clientXPubBytes := m1Fields[tlvTagPublicKey]
	clientXPub, err := ecdh.X25519().NewPublicKey(clientXPubBytes)
	if err != nil {
		return
	}
	serverXPriv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return
	}
	serverXPubBytes := serverXPriv.PublicKey().Bytes()
	sharedSecret, err := serverXPriv.ECDH(clientXPub)
	if err != nil {
		return
	}

	pvKey, err := deriveHKDF32(sharedSecret, []byte("Pair-Verify-Encrypt-Salt"), []byte("Pair-Verify-Encrypt-Info"))
	if err != nil {
		return
	}
	pvCipher, err := chacha20poly1305.New(pvKey)
	if err != nil {
		return
	}

	var signedByServer []byte
	signedByServer = append(signedByServer, serverXPubBytes...)
	signedByServer = append(signedByServer, m.peerID...)
	signedByServer = append(signedByServer, clientXPubBytes...)
	sig := ed25519.Sign(m.peerPriv, signedByServer)
	m2Plain := encodeTLV8([]tlvItem{
		{Tag: tlvTagIdentifier, Data: []byte(m.peerID)},
		{Tag: tlvTagSignature, Data: sig},
	})
	m2Enc := pvCipher.Seal(nil, []byte("\x00\x00\x00\x00PV-Msg02"), m2Plain, nil)
	m2 := encodeTLV8([]tlvItem{
		{Tag: tlvTagState, Data: []byte{0x02}},
		{Tag: tlvTagPublicKey, Data: serverXPubBytes},
		{Tag: tlvTagEncrypted, Data: m2Enc},
	})
	_ = writeRPFrame(conn, map[string]any{
		"message": map[string]any{
			"plain": map[string]any{
				"_0": map[string]any{
					"event": map[string]any{
						"_0": map[string]any{
							"pairingData": map[string]any{
								"_0": map[string]any{
									"data": base64.StdEncoding.EncodeToString(m2),
								},
							},
						},
					},
				},
			},
		},
		"originatedBy":   "device",
		"sequenceNumber": 1,
	})

	m3Env, err := readRPFrame(conn)
	if err != nil {
		return
	}
	m3Bytes, err := extractPairingData(m3Env)
	if err != nil {
		return
	}
	m3Fields, err := checkTLVState(m3Bytes, 3)
	if err != nil {
		return
	}
	m3Plain, err := pvCipher.Open(nil, []byte("\x00\x00\x00\x00PV-Msg03"), m3Fields[tlvTagEncrypted], nil)
	if err != nil {
		return
	}
	m3Proof, err := decodeTLV8(m3Plain)
	if err != nil {
		return
	}
	if string(m3Proof[tlvTagIdentifier]) != m.hostID {
		return
	}
	var signedByHost []byte
	signedByHost = append(signedByHost, clientXPubBytes...)
	signedByHost = append(signedByHost, m.hostID...)
	signedByHost = append(signedByHost, serverXPubBytes...)
	if !ed25519.Verify(m.hostPub, signedByHost, m3Proof[tlvTagSignature]) {
		return
	}

	m4Items := []tlvItem{{Tag: tlvTagState, Data: []byte{0x04}}}
	m.mu.Lock()
	reject := m.rejectNextAuth
	m.mu.Unlock()
	if reject {
		m4Items = append(m4Items, tlvItem{Tag: tlvTagError, Data: []byte{0x02}})
	}
	m4 := encodeTLV8(m4Items)
	_ = writeRPFrame(conn, map[string]any{
		"message": map[string]any{
			"plain": map[string]any{
				"_0": map[string]any{
					"event": map[string]any{
						"_0": map[string]any{
							"pairingData": map[string]any{
								"_0": map[string]any{
									"data": base64.StdEncoding.EncodeToString(m4),
								},
							},
						},
					},
				},
			},
		},
		"originatedBy":   "device",
		"sequenceNumber": 2,
	})
	if reject {
		return
	}

	clientMainKey, _ := deriveHKDF32(sharedSecret, nil, []byte("ClientEncrypt-main"))
	serverMainKey, _ := deriveHKDF32(sharedSecret, nil, []byte("ServerEncrypt-main"))
	clientCipher, _ := chacha20poly1305.New(clientMainKey)
	serverCipher, _ := chacha20poly1305.New(serverMainKey)

	reqEnv, err := readRPFrame(conn)
	if err != nil {
		return
	}
	encStr, ok := mapPath(reqEnv, "message", "streamEncrypted", "_0")
	if !ok {
		return
	}
	encBytes, err := base64.StdEncoding.DecodeString(encStr.(string))
	if err != nil {
		return
	}
	var zeroNonce [12]byte
	reqPlain, err := clientCipher.Open(nil, zeroNonce[:], encBytes, nil)
	if err != nil {
		return
	}
	var reqObj map[string]any
	if err := json.Unmarshal(reqPlain, &reqObj); err != nil {
		return
	}
	pskStr, ok := mapPath(reqObj, "request", "_0", "createListener", "key")
	if !ok {
		return
	}
	pskBytes, err := base64.StdEncoding.DecodeString(pskStr.(string))
	if err != nil {
		return
	}
	m.mu.Lock()
	m.activePSK = pskBytes
	m.mu.Unlock()

	respPlain, _ := json.Marshal(map[string]any{
		"response": map[string]any{
			"_1": map[string]any{
				"createListener": map[string]any{
					"port": m.tunnelPort,
				},
			},
		},
	})
	encResp := serverCipher.Seal(nil, zeroNonce[:], respPlain, nil)
	_ = writeRPFrame(conn, map[string]any{
		"message": map[string]any{
			"streamEncrypted": map[string]any{
				"_0": base64.StdEncoding.EncodeToString(encResp),
			},
		},
		"originatedBy":   "device",
		"sequenceNumber": 3,
	})
}

func (m *mockRemotePairingDevice) serveTunnel(conn net.Conn) {
	defer func() { _ = conn.Close() }()
	m.mu.Lock()
	psk := bytes.Clone(m.activePSK)
	m.mu.Unlock()
	srv, err := acceptTLSPSK(conn, psk, m.suite)
	if err != nil {
		return
	}
	reqFrame, err := srv.readAppData()
	if err != nil || len(reqFrame) < len(cdTunnelMagic)+2 || string(reqFrame[:len(cdTunnelMagic)]) != cdTunnelMagic {
		return
	}
	respBody, _ := json.Marshal(map[string]any{
		"clientParameters": map[string]any{
			"address": "fd12:3456:789a::2",
			"mtu":     16000,
		},
		"serverAddress": "fd12:3456:789a::1",
		"serverRSDPort": m.rsdPort,
	})
	respFrame := make([]byte, len(cdTunnelMagic)+2+len(respBody))
	copy(respFrame, cdTunnelMagic)
	binary.BigEndian.PutUint16(respFrame[len(cdTunnelMagic):], uint16(len(respBody)))
	copy(respFrame[len(cdTunnelMagic)+2:], respBody)
	m.mu.Lock()
	m.activeInner = srv
	m.mu.Unlock()
	m.tunnelCount.Add(1)

	if err := srv.writeAppData(respFrame); err != nil {
		return
	}

	for {
		pkt, err := srv.readIPv6Packet()
		if err != nil {
			return
		}
		if pkt[6] == ipv6ProtoICMP6 && len(pkt) >= 48 && pkt[40] == icmp6EchoReply {
			m.receivedICMP6.Add(1)
			continue
		}
		echo := bytes.Clone(pkt)
		copy(echo[8:24], pkt[24:40])
		copy(echo[24:40], pkt[8:24])
		if err := srv.writeAppData(echo); err != nil {
			return
		}
	}
}

func (m *mockRemotePairingDevice) sendFromDevice(pkt []byte) error {
	m.mu.Lock()
	srv := m.activeInner
	m.mu.Unlock()
	if srv == nil {
		return ErrInnerUnavailable
	}
	return srv.writeAppData(pkt)
}

func (m *mockRemotePairingDevice) dropInner() {
	m.mu.Lock()
	srv := m.activeInner
	m.activeInner = nil
	m.mu.Unlock()
	if srv != nil {
		_ = srv.conn.Close()
	}
}

func makeIPv6Packet(proto byte, payload []byte) []byte {
	pkt := make([]byte, 40+len(payload))
	pkt[0] = 0x60
	binary.BigEndian.PutUint16(pkt[4:6], uint16(len(payload)))
	pkt[6] = proto
	pkt[7] = 64
	copy(pkt[8:24], net.ParseIP("fd12:3456:789a::2").To16())
	copy(pkt[24:40], net.ParseIP("fd12:3456:789a::1").To16())
	copy(pkt[40:], payload)
	return pkt
}

func makeICMPv6EchoRequest(id, seq uint16, data []byte) []byte {
	icmp := make([]byte, 8+len(data))
	icmp[0] = icmp6EchoReq
	binary.BigEndian.PutUint16(icmp[4:6], id)
	binary.BigEndian.PutUint16(icmp[6:8], seq)
	copy(icmp[8:], data)
	pkt := makeIPv6Packet(ipv6ProtoICMP6, icmp)
	copy(pkt[8:24], net.ParseIP("fd12:3456:789a::1").To16())
	copy(pkt[24:40], net.ParseIP("fd12:3456:789a::2").To16())
	csum := icmpv6Checksum(pkt[8:24], pkt[24:40], pkt[40:])
	binary.BigEndian.PutUint16(pkt[42:44], csum)
	return pkt
}

func attachProxyClient(t *testing.T, addr, token string) (net.Conn, *bufio.Reader, AttachHeader) {
	t.Helper()
	conn, err := net.DialTimeout("tcp", addr, 2*time.Second)
	if err != nil {
		t.Fatalf("dial proxy: %v", err)
	}
	cmd, _ := json.Marshal(map[string]string{"op": "attach", "token": token})
	cmd = append(cmd, '\n')
	if _, err := conn.Write(cmd); err != nil {
		_ = conn.Close()
		t.Fatalf("write attach: %v", err)
	}
	br := bufio.NewReader(conn)
	line, err := br.ReadBytes('\n')
	if err != nil {
		_ = conn.Close()
		t.Fatalf("read header: %v", err)
	}
	var header AttachHeader
	if err := json.Unmarshal(line, &header); err != nil || header.ServerRSDPort == 0 {
		_ = conn.Close()
		t.Fatalf("bad attach header: %s", string(line))
	}
	return conn, br, header
}

func writeFramedIPv6(w io.Writer, pkt []byte) error {
	var lenBuf [4]byte
	binary.BigEndian.PutUint32(lenBuf[:], uint32(len(pkt)))
	if _, err := w.Write(lenBuf[:]); err != nil {
		return err
	}
	_, err := w.Write(pkt)
	return err
}

func readFramedIPv6(r io.Reader) ([]byte, error) {
	var lenBuf [4]byte
	if _, err := io.ReadFull(r, lenBuf[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(lenBuf[:])
	pkt := make([]byte, n)
	if _, err := io.ReadFull(r, pkt); err != nil {
		return nil, err
	}
	return pkt, nil
}

func TestParseTrustValidation(t *testing.T) {
	raw, _, _, hostID, peerID := makeTestTrust(t)
	trust, err := ParseTrust(raw)
	if err != nil {
		t.Fatalf("ParseTrust failed: %v", err)
	}
	if trust.HostID != hostID || string(trust.PeerID) != peerID {
		t.Fatalf("unexpected trust ids")
	}
	bad := bytes.Clone(raw)
	bad[0] = 2
	if _, err := ParseTrust(bad); err == nil {
		t.Fatal("expected invalid version error")
	}
	trust.Zeroize()
	if !isAllZero(trust.HostPrivateKey) {
		t.Fatal("expected zeroized private key")
	}
}

func claimTestMac(t *testing.T, relay *Relay, ip string) string {
	t.Helper()
	if _, err := relay.AuthorizeMacPeer(ip, DefaultClaimTTL); err != nil {
		t.Fatal(err)
	}
	token, _, _, ok := relay.claimPeer(&net.TCPAddr{IP: net.ParseIP(ip)})
	if !ok {
		t.Fatal("claim failed")
	}
	return token
}

func TestProxyAuthAndHealthEndpoints(t *testing.T) {
	rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
	dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)
	relay := NewRelay(dev.dial, func() (uint64, uint64) { return 12 << 20, 14 << 20 })
	defer relay.Close()

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = relay.Serve(ln) }()

	token := claimTestMac(t, relay, "127.0.0.1")
	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}

	resp, err := http.Get("http://" + ln.Addr().String() + "/proxy/health")
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 without token, got %d", resp.StatusCode)
	}

	reqWrong, _ := http.NewRequest("GET", "http://"+ln.Addr().String()+"/proxy/health", nil)
	reqWrong.Header.Set("Authorization", "Bearer wrong-token")
	respWrong, err := http.DefaultClient.Do(reqWrong)
	if err != nil {
		t.Fatal(err)
	}
	_ = respWrong.Body.Close()
	if respWrong.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 with wrong token, got %d", respWrong.StatusCode)
	}

	badConn, err := net.DialTimeout("tcp", ln.Addr().String(), 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = badConn.Write([]byte(`{"op":"attach","token":"wrong"}` + "\n"))
	line, err := bufio.NewReader(badConn).ReadString('\n')
	_ = badConn.Close()
	if err != nil || !bytes.Contains([]byte(line), []byte("unauthorized")) {
		t.Fatalf("expected unauthorized JSON, got %q (%v)", line, err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := relay.EnsureInner(ctx, nil); err != nil {
		t.Fatalf("EnsureInner failed: %v", err)
	}

	reqOK, _ := http.NewRequest("GET", "http://"+ln.Addr().String()+"/proxy/health", nil)
	reqOK.Header.Set("Authorization", "Bearer "+token)
	respOK, err := http.DefaultClient.Do(reqOK)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = respOK.Body.Close() }()
	if respOK.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", respOK.StatusCode)
	}
	var st Status
	if err := json.NewDecoder(respOK.Body).Decode(&st); err != nil {
		t.Fatal(err)
	}
	if !st.InnerConnected || !st.Configured || st.Footprint != 12<<20 || st.PeakFootprint != 14<<20 {
		t.Fatalf("unexpected health status: %+v", st)
	}
}

func TestProxyDisconnectSurvivalAndReattach(t *testing.T) {
	for _, suite := range []tlsPSKSuite{cipherPSKAES256CBCSSH384, cipherPSKAES128CBCSHA} {
		rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
		dev := newMockDevice(hostPub, peerPriv, hostID, peerID, suite)
		baseNow := time.Unix(1700000000, 0)
		var elapsed atomic.Int64
		relay := NewRelay(dev.dial, func() (uint64, uint64) { return 11 << 20, 13 << 20 })
		relay.now = func() time.Time { return baseNow.Add(time.Duration(elapsed.Load()) * time.Second) }
		defer relay.Close()

		token := claimTestMac(t, relay, "127.0.0.1")
		if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
			t.Fatal(err)
		}
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		go func() { _ = relay.Serve(ln) }()

		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		if err := relay.EnsureInner(ctx, nil); err != nil {
			cancel()
			t.Fatalf("EnsureInner suite=%x: %v", suite, err)
		}
		cancel()

		mac1, br1, hdr1 := attachProxyClient(t, ln.Addr().String(), token)
		if hdr1.ClientAddress != "fd12:3456:789a::2" || hdr1.ServerAddress != "fd12:3456:789a::1" || hdr1.ServerRSDPort != 58783 || hdr1.MTU != 16000 {
			t.Fatalf("unexpected header: %+v", hdr1)
		}
		pkt1 := makeIPv6Packet(17, []byte("hello-before-elevator"))
		if err := writeFramedIPv6(mac1, pkt1); err != nil {
			t.Fatal(err)
		}
		got1, err := readFramedIPv6(br1)
		if err != nil || !bytes.Equal(got1[40:], []byte("hello-before-elevator")) {
			t.Fatalf("unexpected echo1: %v", err)
		}

		_ = mac1.Close()
		deadline := time.Now().Add(2 * time.Second)
		for relay.Status().ClientAttached && time.Now().Before(deadline) {
			time.Sleep(5 * time.Millisecond)
		}
		if relay.Status().ClientAttached {
			t.Fatal("mac1 should be detached")
		}

		elapsed.Store(120)
		if err := dev.sendFromDevice(makeIPv6Packet(17, []byte("stale-during-disconnect"))); err != nil {
			t.Fatal(err)
		}
		if err := dev.sendFromDevice(makeICMPv6EchoRequest(7, 1, []byte("keepalive"))); err != nil {
			t.Fatal(err)
		}
		waitPing := time.Now().Add(2 * time.Second)
		for dev.receivedICMP6.Load() == 0 && time.Now().Before(waitPing) {
			time.Sleep(5 * time.Millisecond)
		}
		if dev.receivedICMP6.Load() != 1 {
			t.Fatalf("expected ICMPv6 keepalive reply while detached, got %d", dev.receivedICMP6.Load())
		}

		st := relay.Status()
		if !st.InnerConnected || st.ReconnectCount != 0 || st.InnerUptimeSecs < 120 {
			t.Fatalf("inner tunnel did not survive 2-min disconnect: %+v", st)
		}
		if dev.tunnelCount.Load() != 1 {
			t.Fatalf("expected exactly 1 inner tunnel, got %d", dev.tunnelCount.Load())
		}

		mac2, br2, hdr2 := attachProxyClient(t, ln.Addr().String(), token)
		if hdr2.ServerRSDPort != hdr1.ServerRSDPort {
			t.Fatalf("unexpected header2: %+v", hdr2)
		}
		pkt2 := makeIPv6Packet(17, []byte("hello-after-2min-drop"))
		if err := writeFramedIPv6(mac2, pkt2); err != nil {
			t.Fatal(err)
		}
		got2, err := readFramedIPv6(br2)
		if err != nil || !bytes.Equal(got2[40:], []byte("hello-after-2min-drop")) {
			t.Fatalf("unexpected echo2: %v", err)
		}

		mac3, br3, _ := attachProxyClient(t, ln.Addr().String(), token)
		defer func() { _ = mac3.Close() }()
		_ = mac2.SetReadDeadline(time.Now().Add(1 * time.Second))
		if _, err := readFramedIPv6(br2); err == nil {
			t.Fatal("expected old mac2 to be detached when mac3 attached")
		}
		_ = mac2.Close()

		pkt3 := makeIPv6Packet(17, []byte("hello-after-replacement"))
		if err := writeFramedIPv6(mac3, pkt3); err != nil {
			t.Fatal(err)
		}
		got3, err := readFramedIPv6(br3)
		if err != nil || !bytes.Equal(got3[40:], []byte("hello-after-replacement")) {
			t.Fatalf("unexpected echo3: %v", err)
		}
		if dev.tunnelCount.Load() != 1 {
			t.Fatalf("expected same inner tunnel across reattach/replacement, got %d", dev.tunnelCount.Load())
		}
	}
}

func TestProxyWiFiAutoReopenHook(t *testing.T) {
	rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
	dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)
	relay := NewRelay(dev.dial, nil)
	defer relay.Close()

	token := claimTestMac(t, relay, "127.0.0.1")
	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = relay.Serve(ln) }()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	if err := relay.EnsureInner(ctx, nil); err != nil {
		cancel()
		t.Fatal(err)
	}
	cancel()

	dev.dropInner()
	waitDown := time.Now().Add(2 * time.Second)
	for relay.Status().InnerConnected && time.Now().Before(waitDown) {
		time.Sleep(5 * time.Millisecond)
	}
	if relay.Status().InnerConnected {
		t.Fatal("expected inner tunnel to report down after drop")
	}

	relay.OnWiFiAttached()
	waitUp := time.Now().Add(3 * time.Second)
	for !relay.Status().InnerConnected && time.Now().Before(waitUp) {
		time.Sleep(10 * time.Millisecond)
	}
	st := relay.Status()
	if !st.InnerConnected || st.ReconnectCount != 1 || dev.tunnelCount.Load() != 2 {
		t.Fatalf("expected Wi-Fi auto-reopen to succeed: status=%+v tunnels=%d", st, dev.tunnelCount.Load())
	}

	mac, br, _ := attachProxyClient(t, ln.Addr().String(), token)
	defer func() { _ = mac.Close() }()
	pkt := makeIPv6Packet(17, []byte("after-wifi-reopen"))
	if err := writeFramedIPv6(mac, pkt); err != nil {
		t.Fatal(err)
	}
	got, err := readFramedIPv6(br)
	if err != nil || !bytes.Equal(got[40:], []byte("after-wifi-reopen")) {
		t.Fatalf("unexpected echo after wifi reopen: %v", err)
	}
}

func TestLocalDialerEmitsVirtualPeerSYN(t *testing.T) {
	outbound := make(chan []byte, 4)
	dialer, err := NewLocalDialer(func(pkt []byte, family int) bool {
		if family == syscall.AF_INET {
			select {
			case outbound <- bytes.Clone(pkt):
			default:
			}
		}
		return true
	})
	if err != nil {
		t.Fatal(err)
	}
	defer dialer.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	go func() {
		conn, err := dialer.DialContext(ctx, 49152)
		if err == nil {
			_ = conn.Close()
		}
	}()

	select {
	case syn := <-outbound:
		if len(syn) < 40 || syn[0]>>4 != 4 || syn[9] != 6 {
			t.Fatalf("unexpected packet header: len=%d", len(syn))
		}
		if !bytes.Equal(syn[12:16], []byte{10, 7, 0, 1}) || !bytes.Equal(syn[16:20], []byte{10, 7, 0, 2}) {
			t.Fatalf("unexpected src/dst IP: %v -> %v", syn[12:16], syn[16:20])
		}
		dstPort := binary.BigEndian.Uint16(syn[22:24])
		if dstPort != 49152 {
			t.Fatalf("expected dst port 49152, got %d", dstPort)
		}
	case <-time.After(1 * time.Second):
		t.Fatal("timed out waiting for virtual-peer TCP SYN")
	}

	if dialer.Inject(make([]byte, 10)) {
		t.Fatal("expected short packet rejection")
	}
}

type spoofedAddrConn struct {
	net.Conn
	remote net.Addr
}

func (c *spoofedAddrConn) RemoteAddr() net.Addr {
	return c.remote
}

func TestProxyClaimedPeerAddresses(t *testing.T) {
	rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
	dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)
	relay := NewRelay(dev.dial, func() (uint64, uint64) { return 10 << 20, 12 << 20 })
	defer relay.Close()

	token := claimTestMac(t, relay, "127.0.0.1")
	mappedToken := claimTestMac(t, relay, "100.64.0.10")
	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := relay.EnsureInner(ctx, nil); err != nil {
		t.Fatalf("EnsureInner failed: %v", err)
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = relay.Serve(ln) }()

	reqOK, _ := http.NewRequest("GET", "http://"+ln.Addr().String()+"/proxy/health", nil)
	reqOK.Header.Set("Authorization", "Bearer "+token)
	respOK, err := http.DefaultClient.Do(reqOK)
	if err != nil {
		t.Fatal(err)
	}
	_ = respOK.Body.Close()
	if respOK.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for allowed peer + valid token, got %d", respOK.StatusCode)
	}

	reqBadTok, _ := http.NewRequest("GET", "http://"+ln.Addr().String()+"/proxy/health", nil)
	reqBadTok.Header.Set("Authorization", "Bearer wrong-token")
	respBadTok, err := http.DefaultClient.Do(reqBadTok)
	if err != nil {
		t.Fatal(err)
	}
	_ = respBadTok.Body.Close()
	if respBadTok.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for allowed peer + wrong token, got %d", respBadTok.StatusCode)
	}

	badTokConn, err := net.DialTimeout("tcp", ln.Addr().String(), 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = badTokConn.Write([]byte(`{"op":"attach","token":"wrong-token"}` + "\n"))
	badTokLine, err := bufio.NewReader(badTokConn).ReadString('\n')
	_ = badTokConn.Close()
	if err != nil || !bytes.Contains([]byte(badTokLine), []byte(`"unauthorized"`)) {
		t.Fatalf("expected unauthorized JSON for allowed peer + wrong token, got %q (%v)", badTokLine, err)
	}

	macConn, br, hdr := attachProxyClient(t, ln.Addr().String(), token)
	if hdr.ServerRSDPort == 0 {
		t.Fatalf("expected valid attach header for allowed peer")
	}
	_ = macConn.Close()
	_ = br

	runWithRemote := func(remoteIP string, payload string) string {
		t.Helper()
		client, server := net.Pipe()
		defer func() { _ = client.Close() }()
		wrapped := &spoofedAddrConn{
			Conn:   server,
			remote: &net.TCPAddr{IP: net.ParseIP(remoteIP), Port: 54321},
		}
		go relay.handleConn(wrapped)
		if _, err := client.Write([]byte(payload)); err != nil {
			t.Fatal(err)
		}
		out, err := io.ReadAll(client)
		if err != nil {
			t.Fatal(err)
		}
		return string(out)
	}

	httpBlocked := runWithRemote(
		"100.64.0.99",
		"GET /proxy/health HTTP/1.1\r\nHost: proxy\r\nAuthorization: Bearer "+token+"\r\n\r\n",
	)
	if !bytes.Contains([]byte(httpBlocked), []byte("403 Forbidden")) || !bytes.Contains([]byte(httpBlocked), []byte(`"peer_not_allowed"`)) {
		t.Fatalf("expected 403 peer_not_allowed for non-allowed peer HTTP, got %q", httpBlocked)
	}

	jsonAttachBlocked := runWithRemote(
		"100.64.0.99",
		fmt.Sprintf(`{"op":"attach","token":"%s"}`+"\n", token),
	)
	if !bytes.Contains([]byte(jsonAttachBlocked), []byte(`"peer_not_allowed"`)) {
		t.Fatalf("expected peer_not_allowed for non-allowed peer attach, got %q", jsonAttachBlocked)
	}

	jsonHealthBlocked := runWithRemote(
		"100.64.0.99",
		fmt.Sprintf(`{"op":"health","token":"%s"}`+"\n", token),
	)
	if !bytes.Contains([]byte(jsonHealthBlocked), []byte(`"peer_not_allowed"`)) {
		t.Fatalf("expected peer_not_allowed for non-allowed peer health, got %q", jsonHealthBlocked)
	}

	mappedAllowed := runWithRemote(
		"::ffff:100.64.0.10",
		fmt.Sprintf(`{"op":"health","token":"%s"}`+"\n", mappedToken),
	)
	if !bytes.Contains([]byte(mappedAllowed), []byte(`"inner_connected":true`)) {
		t.Fatalf("expected IPv4-mapped IPv6 allowed peer to succeed, got %q", mappedAllowed)
	}

	mappedAllowedWrongTok := runWithRemote(
		"::ffff:100.64.0.10",
		`{"op":"health","token":"wrong-token"}`+"\n",
	)
	if !bytes.Contains([]byte(mappedAllowedWrongTok), []byte(`"unauthorized"`)) {
		t.Fatalf("expected unauthorized for mapped allowed peer + wrong token, got %q", mappedAllowedWrongTok)
	}
}

func TestProxyICMPv6EchoReplyWhileClientAttached(t *testing.T) {
	rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
	dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)
	relay := NewRelay(dev.dial, nil)
	defer relay.Close()

	token := claimTestMac(t, relay, "127.0.0.1")
	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := relay.EnsureInner(ctx, nil); err != nil {
		t.Fatal(err)
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = relay.Serve(ln) }()

	mac, br, _ := attachProxyClient(t, ln.Addr().String(), token)
	defer func() { _ = mac.Close() }()

	if !relay.Status().ClientAttached {
		t.Fatal("expected Mac client attached")
	}

	if err := dev.sendFromDevice(makeICMPv6EchoRequest(42, 7, []byte("ping-while-attached"))); err != nil {
		t.Fatal(err)
	}
	waitPing := time.Now().Add(2 * time.Second)
	for dev.receivedICMP6.Load() == 0 && time.Now().Before(waitPing) {
		time.Sleep(5 * time.Millisecond)
	}
	if dev.receivedICMP6.Load() != 1 {
		t.Fatalf("expected ICMPv6 reply while Mac attached, got %d", dev.receivedICMP6.Load())
	}

	pkt := makeIPv6Packet(17, []byte("udp-still-works"))
	if err := writeFramedIPv6(mac, pkt); err != nil {
		t.Fatal(err)
	}
	got, err := readFramedIPv6(br)
	if err != nil || !bytes.Equal(got[40:], []byte("udp-still-works")) {
		t.Fatalf("expected normal packet after ICMPv6 reply, got err=%v", err)
	}
}

func TestProxyAutoReopenOnUnexpectedInnerDropWhenEligible(t *testing.T) {
	rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
	dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)
	relay := NewRelay(dev.dial, nil)
	relay.reopenDelay = 25 * time.Millisecond
	defer relay.Close()

	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}
	relay.SetInnerEligible(true)

	waitFirst := time.Now().Add(3 * time.Second)
	for !relay.Status().InnerConnected && time.Now().Before(waitFirst) {
		time.Sleep(10 * time.Millisecond)
	}
	if !relay.Status().InnerConnected || dev.tunnelCount.Load() != 1 {
		t.Fatalf("expected initial eligible open, status=%+v tunnels=%d", relay.Status(), dev.tunnelCount.Load())
	}

	dev.dropInner()
	waitReopen := time.Now().Add(3 * time.Second)
	for (dev.tunnelCount.Load() < 2 || !relay.Status().InnerConnected) && time.Now().Before(waitReopen) {
		time.Sleep(10 * time.Millisecond)
	}
	st := relay.Status()
	if !st.InnerConnected || st.ReconnectCount < 1 || dev.tunnelCount.Load() != 2 {
		t.Fatalf("expected automatic reopen after unexpected drop while eligible: status=%+v tunnels=%d", st, dev.tunnelCount.Load())
	}

	relay.SetInnerEligible(false)
	dev.dropInner()
	waitDown := time.Now().Add(2 * time.Second)
	for relay.Status().InnerConnected && time.Now().Before(waitDown) {
		time.Sleep(5 * time.Millisecond)
	}
	time.Sleep(120 * time.Millisecond)
	if relay.Status().InnerConnected || dev.tunnelCount.Load() != 2 {
		t.Fatalf("expected no auto-reopen when ineligible: status=%+v tunnels=%d", relay.Status(), dev.tunnelCount.Load())
	}
}

func TestProxyAttachDeliversInnerUnavailableAfterDialExceedsHandshakeTimeout(t *testing.T) {
	rawTrust, _, _, _, _ := makeTestTrust(t)
	slowFailDial := func(ctx context.Context, port uint16) (net.Conn, error) {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	relay := NewRelay(slowFailDial, nil)
	relay.handshakeTimeout = 80 * time.Millisecond
	relay.attachInnerDialTimeout = 200 * time.Millisecond
	defer relay.Close()

	token := claimTestMac(t, relay, "127.0.0.1")
	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = relay.Serve(ln) }()

	conn, err := net.DialTimeout("tcp", ln.Addr().String(), 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = conn.Close() }()
	_, err = conn.Write([]byte(`{"op":"attach","token":"` + token + `"}` + "\n"))
	if err != nil {
		t.Fatal(err)
	}
	_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	line, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil {
		t.Fatalf("expected inner_unavailable JSON line, got read err=%v", err)
	}
	if !bytes.Contains([]byte(line), []byte(`"inner_unavailable"`)) {
		t.Fatalf("expected inner_unavailable error JSON, got %q", line)
	}
}

func TestPauseDisconnectsMacAndRejectsReattachUntilResume(t *testing.T) {
	rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
	dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)
	relay := NewRelay(dev.dial, nil)
	defer relay.Close()
	token := claimTestMac(t, relay, "100.64.0.10")
	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := relay.EnsureInner(ctx, nil); err != nil {
		t.Fatal(err)
	}

	connect := func() (net.Conn, *bufio.Reader) {
		t.Helper()
		client, server := net.Pipe()
		_ = client.SetDeadline(time.Now().Add(2 * time.Second))
		wrapped := &spoofedAddrConn{
			Conn:   server,
			remote: &net.TCPAddr{IP: net.ParseIP("100.64.0.10"), Port: 50001},
		}
		go relay.handleConn(wrapped)
		if _, err := client.Write([]byte(`{"op":"attach","token":"` + token + `"}` + "\n")); err != nil {
			t.Fatal(err)
		}
		br := bufio.NewReader(client)
		hdrLine, err := br.ReadString('\n')
		if err != nil || !bytes.Contains([]byte(hdrLine), []byte(`"server_rsd_port"`)) {
			t.Fatalf("expected attach header for authorized peer, got %q (%v)", hdrLine, err)
		}
		return client, br
	}
	client, br := connect()
	defer client.Close()
	waitAttach := time.Now().Add(1 * time.Second)
	for !relay.Status().ClientAttached && time.Now().Before(waitAttach) {
		time.Sleep(5 * time.Millisecond)
	}
	if !relay.Status().ClientAttached {
		t.Fatal("expected attached client")
	}

	relay.SetControlPaused(true)
	_ = client.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := readFramedIPv6(br); !errors.Is(err, io.EOF) {
		t.Fatalf("expected the Mac connection to close immediately, got %v", err)
	}
	if st := relay.Status(); st.ClientAttached || !st.ControlPaused || !st.InnerConnected {
		t.Fatalf("unexpected status after pause: %+v", st)
	}
	attach := fmt.Sprintf("{\"op\":\"attach\",\"token\":\"%s\"}\n", token)
	if got := runRelayRawRequest(t, relay, "100.64.0.10", attach); !strings.Contains(got, "control_paused") {
		t.Fatal("reattach allowed during pause")
	}
	relay.SetControlPaused(false)
	resumed, _ := connect()
	defer resumed.Close()
}

func TestProxyConcurrentConfigureAndEnsureInnerRaceFree(t *testing.T) {
	rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
	dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)
	relay := NewRelay(dev.dial, nil)
	defer relay.Close()

	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		for i := 1; i <= 10; i++ {
			_ = relay.Configure(rawTrust, []uint16{49152}, nil)
			time.Sleep(2 * time.Millisecond)
		}
	}()
	go func() {
		defer wg.Done()
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = relay.EnsureInner(ctx, nil)
	}()
	wg.Wait()
	if !relay.Status().InnerConnected {
		t.Fatal("expected inner tunnel connected after concurrent configure")
	}
}

func TestProxyStatusExposesListenError(t *testing.T) {
	relay := NewRelay(nil, nil)
	defer relay.Close()
	relay.SetListenError("tcp4:49202: address already in use")
	st := relay.Status()
	if st.ListenError != "tcp4:49202: address already in use" {
		t.Fatalf("unexpected listen error: %+v", st)
	}
	raw, err := json.Marshal(st)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(raw, []byte(`"listen_error":"tcp4:49202: address already in use"`)) {
		t.Fatalf("expected listen_error in JSON, got %s", string(raw))
	}
}

func runRelayRawRequest(t *testing.T, relay *Relay, remoteIP, payload string) string {
	t.Helper()
	client, server := net.Pipe()
	defer func() { _ = client.Close() }()
	wrapped := &spoofedAddrConn{
		Conn:   server,
		remote: &net.TCPAddr{IP: net.ParseIP(remoteIP), Port: 54321},
	}
	go relay.handleConn(wrapped)
	if _, err := client.Write([]byte(payload)); err != nil {
		t.Fatal(err)
	}
	out, err := io.ReadAll(client)
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}

func parseHTTPResponseBody(t *testing.T, raw string) (string, string) {
	t.Helper()
	head, body, ok := bytes.Cut([]byte(raw), []byte("\r\n\r\n"))
	if !ok {
		t.Fatalf("malformed HTTP response: %q", raw)
	}
	return string(head), string(body)
}

func TestProxyPerMacClaimIsolationExpiryAndRevoke(t *testing.T) {
	rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
	dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)

	var clockMu sync.Mutex
	now := time.Unix(1800000000, 0)
	getNow := func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return now
	}
	advance := func(d time.Duration) {
		clockMu.Lock()
		now = now.Add(d)
		clockMu.Unlock()
	}

	var storeMu sync.Mutex
	var persisted []byte
	loadStore := func() ([]byte, error) {
		storeMu.Lock()
		defer storeMu.Unlock()
		return bytes.Clone(persisted), nil
	}
	saveStore := func(data []byte) error {
		storeMu.Lock()
		defer storeMu.Unlock()
		persisted = bytes.Clone(data)
		return nil
	}

	relay := NewRelay(dev.dial, nil)
	relay.now = getNow
	relay.SetPeerStore(loadStore, saveStore)
	defer relay.Close()

	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatalf("trust-only configure failed: %v", err)
	}
	if !relay.Status().Configured {
		t.Fatal("expected Configured=true with trust-only config")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := relay.EnsureInner(ctx, nil); err != nil {
		t.Fatalf("EnsureInner failed: %v", err)
	}

	mac1IP := "100.64.0.10"
	mac2IP := "100.64.0.20"
	mac3IP := "100.64.0.30"

	unopened := runRelayRawRequest(t, relay, mac1IP, "POST /proxy/claim HTTP/1.1\r\nHost: proxy\r\nContent-Length: 0\r\n\r\n")
	if !bytes.Contains([]byte(unopened), []byte("403 Forbidden")) || !bytes.Contains([]byte(unopened), []byte(`"claim_not_open"`)) {
		t.Fatalf("expected 403 claim_not_open before authorize, got %q", unopened)
	}

	exp1, err := relay.AuthorizeMacPeer(mac1IP, DefaultClaimTTL)
	if err != nil {
		t.Fatalf("AuthorizeMacPeer mac1 failed: %v", err)
	}
	if exp1 != getNow().Add(DefaultClaimTTL).Unix() {
		t.Fatalf("unexpected expiresAt: %d", exp1)
	}
	stPending := relay.Status()
	if stPending.PendingClaimIPs[mac1IP] != exp1 || len(stPending.AuthorizedMacIPs) != 0 {
		t.Fatalf("unexpected status while pending: %+v", stPending)
	}

	wrongIPResp := runRelayRawRequest(t, relay, mac3IP, "POST /proxy/claim HTTP/1.1\r\nHost: proxy\r\nContent-Length: 0\r\n\r\n")
	if !bytes.Contains([]byte(wrongIPResp), []byte("403 Forbidden")) || !bytes.Contains([]byte(wrongIPResp), []byte(`"claim_not_open"`)) {
		t.Fatalf("expected 403 for wrong IP claim, got %q", wrongIPResp)
	}

	claim1Raw := runRelayRawRequest(t, relay, mac1IP, "POST /proxy/claim HTTP/1.1\r\nHost: proxy\r\nContent-Length: 0\r\n\r\n")
	claim1Head, claim1Body := parseHTTPResponseBody(t, claim1Raw)
	if !bytes.Contains([]byte(claim1Head), []byte("200 OK")) || !bytes.Contains([]byte(claim1Head), []byte("Cache-Control: no-store")) {
		t.Fatalf("expected 200 OK + no-store for mac1 claim, got %q", claim1Head)
	}
	var c1 claimResponse
	if err := json.Unmarshal([]byte(claim1Body), &c1); err != nil {
		t.Fatalf("decode claim1 body: %v (%q)", err, claim1Body)
	}
	if len(c1.Token) != 64 || !c1.InnerConnected || c1.ListenPort != DefaultListenPort {
		t.Fatalf("unexpected claim1 payload: %+v", c1)
	}

	replayRaw := runRelayRawRequest(t, relay, mac1IP, "POST /proxy/claim HTTP/1.1\r\nHost: proxy\r\nContent-Length: 0\r\n\r\n")
	if !bytes.Contains([]byte(replayRaw), []byte("403 Forbidden")) || !bytes.Contains([]byte(replayRaw), []byte(`"claim_not_open"`)) {
		t.Fatalf("expected one-time claim replay 403, got %q", replayRaw)
	}

	if _, err := relay.AuthorizeMacPeer(mac2IP, DefaultClaimTTL); err != nil {
		t.Fatalf("AuthorizeMacPeer mac2 failed: %v", err)
	}
	advance(DefaultClaimTTL + time.Second)
	expiredRaw := runRelayRawRequest(t, relay, mac2IP, "POST /proxy/claim HTTP/1.1\r\nHost: proxy\r\nContent-Length: 0\r\n\r\n")
	if !bytes.Contains([]byte(expiredRaw), []byte("403 Forbidden")) || !bytes.Contains([]byte(expiredRaw), []byte(`"claim_not_open"`)) {
		t.Fatalf("expected 403 after >10m expiry, got %q", expiredRaw)
	}
	if len(relay.Status().PendingClaimIPs) != 0 {
		t.Fatalf("expected expired pending claim pruned, got %+v", relay.Status().PendingClaimIPs)
	}

	if _, err := relay.AuthorizeMacPeer(mac2IP, DefaultClaimTTL); err != nil {
		t.Fatalf("re-authorize mac2 failed: %v", err)
	}
	claim2Raw := runRelayRawRequest(t, relay, mac2IP, "POST /proxy/claim HTTP/1.1\r\nHost: proxy\r\nContent-Length: 0\r\n\r\n")
	_, claim2Body := parseHTTPResponseBody(t, claim2Raw)
	var c2 claimResponse
	if err := json.Unmarshal([]byte(claim2Body), &c2); err != nil || len(c2.Token) != 64 {
		t.Fatalf("decode claim2 body failed: %v (%q)", err, claim2Body)
	}
	if c1.Token == c2.Token {
		t.Fatal("expected distinct per-peer tokens for mac1 and mac2")
	}

	h1OK := runRelayRawRequest(t, relay, mac1IP, "GET /proxy/health HTTP/1.1\r\nHost: proxy\r\nAuthorization: Bearer "+c1.Token+"\r\n\r\n")
	if !bytes.Contains([]byte(h1OK), []byte("200 OK")) {
		t.Fatalf("expected 200 for mac1 + tok1, got %q", h1OK)
	}
	h1MappedOK := runRelayRawRequest(t, relay, "::ffff:"+mac1IP, "GET /proxy/health HTTP/1.1\r\nHost: proxy\r\nAuthorization: Bearer "+c1.Token+"\r\n\r\n")
	if !bytes.Contains([]byte(h1MappedOK), []byte("200 OK")) {
		t.Fatalf("expected 200 for mapped mac1 + tok1, got %q", h1MappedOK)
	}
	h2OK := runRelayRawRequest(t, relay, mac2IP, "GET /proxy/health HTTP/1.1\r\nHost: proxy\r\nAuthorization: Bearer "+c2.Token+"\r\n\r\n")
	if !bytes.Contains([]byte(h2OK), []byte("200 OK")) {
		t.Fatalf("expected 200 for mac2 + tok2, got %q", h2OK)
	}
	h1Cross := runRelayRawRequest(t, relay, mac1IP, "GET /proxy/health HTTP/1.1\r\nHost: proxy\r\nAuthorization: Bearer "+c2.Token+"\r\n\r\n")
	if !bytes.Contains([]byte(h1Cross), []byte("401 Unauthorized")) {
		t.Fatalf("expected 401 when mac1 uses mac2 token, got %q", h1Cross)
	}
	h2Cross := runRelayRawRequest(t, relay, mac2IP, "GET /proxy/health HTTP/1.1\r\nHost: proxy\r\nAuthorization: Bearer "+c1.Token+"\r\n\r\n")
	if !bytes.Contains([]byte(h2Cross), []byte("401 Unauthorized")) {
		t.Fatalf("expected 401 when mac2 uses mac1 token, got %q", h2Cross)
	}
	h3Blocked := runRelayRawRequest(t, relay, mac3IP, "GET /proxy/health HTTP/1.1\r\nHost: proxy\r\nAuthorization: Bearer "+c1.Token+"\r\n\r\n")
	if !bytes.Contains([]byte(h3Blocked), []byte("403 Forbidden")) || !bytes.Contains([]byte(h3Blocked), []byte(`"peer_not_allowed"`)) {
		t.Fatalf("expected 403 peer_not_allowed for mac3, got %q", h3Blocked)
	}

	client, server := net.Pipe()
	defer func() { _ = client.Close() }()
	wrapped := &spoofedAddrConn{
		Conn:   server,
		remote: &net.TCPAddr{IP: net.ParseIP(mac1IP), Port: 55001},
	}
	go relay.handleConn(wrapped)
	if _, err := client.Write([]byte(`{"op":"attach","token":"` + c1.Token + `"}` + "\n")); err != nil {
		t.Fatal(err)
	}
	br := bufio.NewReader(client)
	hdrLine, err := br.ReadString('\n')
	if err != nil || !bytes.Contains([]byte(hdrLine), []byte(`"server_rsd_port"`)) {
		t.Fatalf("expected attach header for mac1, got %q (%v)", hdrLine, err)
	}
	waitAttach := time.Now().Add(1 * time.Second)
	for (!relay.Status().ClientAttached || relay.Status().AttachedPeerIP != mac1IP) && time.Now().Before(waitAttach) {
		time.Sleep(5 * time.Millisecond)
	}
	if !relay.Status().ClientAttached || relay.Status().AttachedPeerIP != mac1IP {
		t.Fatalf("expected mac1 attached, got %+v", relay.Status())
	}

	if err := relay.RevokeMacPeer(mac1IP); err != nil {
		t.Fatalf("RevokeMacPeer mac1 failed: %v", err)
	}
	_ = client.SetReadDeadline(time.Now().Add(1 * time.Second))
	if _, err := readFramedIPv6(br); err == nil {
		t.Fatal("expected revoked mac1 to be disconnected immediately")
	}
	waitDetach := time.Now().Add(1 * time.Second)
	for relay.Status().ClientAttached && time.Now().Before(waitDetach) {
		time.Sleep(5 * time.Millisecond)
	}
	if relay.Status().ClientAttached {
		t.Fatal("expected client detached after RevokeMacPeer")
	}
	h1Revoked := runRelayRawRequest(t, relay, mac1IP, "GET /proxy/health HTTP/1.1\r\nHost: proxy\r\nAuthorization: Bearer "+c1.Token+"\r\n\r\n")
	if !bytes.Contains([]byte(h1Revoked), []byte("403 Forbidden")) || !bytes.Contains([]byte(h1Revoked), []byte(`"peer_not_allowed"`)) {
		t.Fatalf("expected 403 after revoke, got %q", h1Revoked)
	}

	relay2 := NewRelay(dev.dial, nil)
	relay2.now = getNow
	relay2.SetPeerStore(loadStore, saveStore)
	defer relay2.Close()
	if err := relay2.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}
	st2 := relay2.Status()
	if len(st2.AuthorizedMacIPs) != 1 || st2.AuthorizedMacIPs[0] != mac2IP {
		t.Fatalf("expected only mac2 restored from peer store, got %+v", st2.AuthorizedMacIPs)
	}
	h2Restored := runRelayRawRequest(t, relay2, mac2IP, "GET /proxy/health HTTP/1.1\r\nHost: proxy\r\nAuthorization: Bearer "+c2.Token+"\r\n\r\n")
	if !bytes.Contains([]byte(h2Restored), []byte("200 OK")) {
		t.Fatalf("expected mac2 to authenticate after restart, got %q", h2Restored)
	}
}

func TestProxyClearPreservesAuthorizedMacPeersAndPendingClaims(t *testing.T) {
	rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
	dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)

	var storeMu sync.Mutex
	var persisted []byte
	var saveCount atomic.Int32
	loadStore := func() ([]byte, error) {
		storeMu.Lock()
		defer storeMu.Unlock()
		return bytes.Clone(persisted), nil
	}
	saveStore := func(data []byte) error {
		saveCount.Add(1)
		storeMu.Lock()
		defer storeMu.Unlock()
		persisted = bytes.Clone(data)
		return nil
	}

	relay := NewRelay(dev.dial, nil)
	relay.SetPeerStore(loadStore, saveStore)
	defer relay.Close()

	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	if err := relay.EnsureInner(ctx, nil); err != nil {
		cancel()
		t.Fatal(err)
	}
	cancel()

	mac1IP := "100.64.0.10"
	mac2IP := "100.64.0.20"

	if _, err := relay.AuthorizeMacPeer(mac1IP, DefaultClaimTTL); err != nil {
		t.Fatal(err)
	}
	claim1Raw := runRelayRawRequest(t, relay, mac1IP, "POST /proxy/claim HTTP/1.1\r\nHost: proxy\r\nContent-Length: 0\r\n\r\n")
	_, claim1Body := parseHTTPResponseBody(t, claim1Raw)
	var c1 claimResponse
	if err := json.Unmarshal([]byte(claim1Body), &c1); err != nil || len(c1.Token) != 64 {
		t.Fatalf("claim1 failed: %v (%q)", err, claim1Body)
	}
	if _, err := relay.AuthorizeMacPeer(mac2IP, DefaultClaimTTL); err != nil {
		t.Fatal(err)
	}

	savesBeforeClear := saveCount.Load()
	relay.Clear()
	if saveCount.Load() != savesBeforeClear {
		t.Fatalf("Clear must not overwrite peer store: before=%d after=%d", savesBeforeClear, saveCount.Load())
	}

	stAfterClear := relay.Status()
	if stAfterClear.Configured || stAfterClear.InnerConnected || stAfterClear.ClientAttached {
		t.Fatalf("expected trust and inner cleared, got %+v", stAfterClear)
	}
	if len(stAfterClear.AuthorizedMacIPs) != 1 || stAfterClear.AuthorizedMacIPs[0] != mac1IP {
		t.Fatalf("expected authorized mac1 to survive Clear, got %+v", stAfterClear.AuthorizedMacIPs)
	}
	if _, ok := stAfterClear.PendingClaimIPs[mac2IP]; !ok {
		t.Fatalf("expected pending claim mac2 to survive Clear, got %+v", stAfterClear.PendingClaimIPs)
	}

	attachWhileCleared := runRelayRawRequest(t, relay, mac1IP, fmt.Sprintf(`{"op":"attach","token":"%s"}`+"\n", c1.Token))
	if !bytes.Contains([]byte(attachWhileCleared), []byte(`"inner_unavailable"`)) {
		t.Fatalf("expected inner_unavailable for authorized Mac while trust cleared, got %q", attachWhileCleared)
	}

	claim2Raw := runRelayRawRequest(t, relay, mac2IP, "POST /proxy/claim HTTP/1.1\r\nHost: proxy\r\nContent-Length: 0\r\n\r\n")
	claim2Head, claim2Body := parseHTTPResponseBody(t, claim2Raw)
	if !bytes.Contains([]byte(claim2Head), []byte("200 OK")) {
		t.Fatalf("expected pending claim to remain claimable after Clear, got %q", claim2Head)
	}
	var c2 claimResponse
	if err := json.Unmarshal([]byte(claim2Body), &c2); err != nil || len(c2.Token) != 64 || c2.InnerConnected {
		t.Fatalf("unexpected claim2 after Clear: %+v (%v)", c2, err)
	}

	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}
	client, server := net.Pipe()
	defer func() { _ = client.Close() }()
	wrapped := &spoofedAddrConn{
		Conn:   server,
		remote: &net.TCPAddr{IP: net.ParseIP(mac1IP), Port: 55101},
	}
	go relay.handleConn(wrapped)
	if _, err := client.Write([]byte(fmt.Sprintf(`{"op":"attach","token":"%s"}`+"\n", c1.Token))); err != nil {
		t.Fatal(err)
	}
	br := bufio.NewReader(client)
	hdrLine, err := br.ReadString('\n')
	if err != nil || !bytes.Contains([]byte(hdrLine), []byte(`"server_rsd_port"`)) {
		t.Fatalf("expected attach to succeed after trust re-provisioned, got %q (%v)", hdrLine, err)
	}
}

func TestProxyAttachRejectsPeerRevokedDuringEnsureInner(t *testing.T) {
	rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
	dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)

	dialEntered := make(chan struct{}, 1)
	releaseDial := make(chan struct{})
	var firstDial atomic.Bool
	gatedDial := func(ctx context.Context, port uint16) (net.Conn, error) {
		if firstDial.CompareAndSwap(false, true) {
			dialEntered <- struct{}{}
			select {
			case <-releaseDial:
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		}
		return dev.dial(ctx, port)
	}

	relay := NewRelay(gatedDial, nil)
	defer relay.Close()

	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}

	mac1IP := "100.64.0.10"
	if _, err := relay.AuthorizeMacPeer(mac1IP, DefaultClaimTTL); err != nil {
		t.Fatal(err)
	}
	claimRaw := runRelayRawRequest(t, relay, mac1IP, "POST /proxy/claim HTTP/1.1\r\nHost: proxy\r\nContent-Length: 0\r\n\r\n")
	_, claimBody := parseHTTPResponseBody(t, claimRaw)
	var claimed claimResponse
	if err := json.Unmarshal([]byte(claimBody), &claimed); err != nil || len(claimed.Token) != 64 {
		t.Fatalf("claim failed: %v (%q)", err, claimBody)
	}

	client, server := net.Pipe()
	defer func() { _ = client.Close() }()
	wrapped := &spoofedAddrConn{
		Conn:   server,
		remote: &net.TCPAddr{IP: net.ParseIP(mac1IP), Port: 55201},
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		relay.handleConn(wrapped)
	}()

	if _, err := client.Write([]byte(fmt.Sprintf(`{"op":"attach","token":"%s"}`+"\n", claimed.Token))); err != nil {
		t.Fatal(err)
	}

	select {
	case <-dialEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for handleAttach to enter EnsureInner")
	}

	if err := relay.RevokeMacPeer(mac1IP); err != nil {
		t.Fatalf("RevokeMacPeer failed: %v", err)
	}
	close(releaseDial)

	_ = client.SetReadDeadline(time.Now().Add(3 * time.Second))
	respBytes, err := io.ReadAll(client)
	if err != nil {
		t.Fatalf("read attach response after mid-dial revoke: %v", err)
	}
	if !bytes.Contains(respBytes, []byte(`"peer_not_allowed"`)) {
		t.Fatalf("expected peer_not_allowed after mid-dial revoke, got %q", string(respBytes))
	}
	if bytes.Contains(respBytes, []byte(`"server_rsd_port"`)) {
		t.Fatalf("revoked peer must not receive attach header, got %q", string(respBytes))
	}

	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("handleConn did not exit after rejecting revoked peer")
	}
	if relay.Status().ClientAttached {
		t.Fatal("expected revoked peer not to remain attached")
	}
}

func makeRawNotifyHTTP(token string, body string) string {
	var b strings.Builder
	b.WriteString("POST /proxy/notify HTTP/1.1\r\n")
	b.WriteString("Host: 100.64.0.1:49202\r\n")
	if token != "" {
		b.WriteString("Authorization: Bearer " + token + "\r\n")
	}
	b.WriteString("Content-Type: application/json\r\n")
	b.WriteString(fmt.Sprintf("Content-Length: %d\r\n", len(body)))
	b.WriteString("Connection: close\r\n\r\n")
	b.WriteString(body)
	return b.String()
}

func TestRelayNotifyAuthAndDelivery(t *testing.T) {
	relay := NewRelay(nil, func() (uint64, uint64) {
		return 14_500_000, 19_200_000
	})
	defer relay.Close()

	var receivedMu sync.Mutex
	var received []NotifyRequest
	relay.SetNotifyHandler(func(req NotifyRequest) error {
		receivedMu.Lock()
		received = append(received, req)
		receivedMu.Unlock()
		return nil
	})

	mac1IP := "100.64.0.10"
	mac2IP := "100.64.0.20"
	if _, err := relay.AuthorizeMacPeer(mac1IP, DefaultClaimTTL); err != nil {
		t.Fatal(err)
	}
	claimRaw := runRelayRawRequest(t, relay, mac1IP, "POST /proxy/claim HTTP/1.1\r\nHost: proxy\r\nContent-Length: 0\r\n\r\n")
	_, claimBody := parseHTTPResponseBody(t, claimRaw)
	var claimed claimResponse
	if err := json.Unmarshal([]byte(claimBody), &claimed); err != nil || len(claimed.Token) != 64 {
		t.Fatalf("claim failed: %v (%q)", err, claimBody)
	}

	validPayload := `{"id":"dec-1","kind":"decision","agent_id":"alpha","channel_id":"111222333444555666","title":"Deploy Approval","body":"Approve staging rollout?"}`

	unauthPeerRaw := runRelayRawRequest(t, relay, mac2IP, makeRawNotifyHTTP(claimed.Token, validPayload))
	statusLine, body := parseHTTPResponseBody(t, unauthPeerRaw)
	if !strings.Contains(statusLine, "403") || !strings.Contains(body, `"peer_not_allowed"`) {
		t.Fatalf("expected 403 peer_not_allowed for unknown peer, got %q %q", statusLine, body)
	}

	wrongTokenRaw := runRelayRawRequest(t, relay, mac1IP, makeRawNotifyHTTP("wrong-token", validPayload))
	statusLine, body = parseHTTPResponseBody(t, wrongTokenRaw)
	if !strings.Contains(statusLine, "401") || !strings.Contains(body, `"unauthorized"`) {
		t.Fatalf("expected 401 unauthorized for wrong token, got %q %q", statusLine, body)
	}

	missingTokenRaw := runRelayRawRequest(t, relay, mac1IP, makeRawNotifyHTTP("", validPayload))
	statusLine, body = parseHTTPResponseBody(t, missingTokenRaw)
	if !strings.Contains(statusLine, "401") || !strings.Contains(body, `"unauthorized"`) {
		t.Fatalf("expected 401 unauthorized for missing token, got %q %q", statusLine, body)
	}

	okRaw := runRelayRawRequest(t, relay, mac1IP, makeRawNotifyHTTP(claimed.Token, validPayload))
	statusLine, body = parseHTTPResponseBody(t, okRaw)
	if !strings.Contains(statusLine, "200") {
		t.Fatalf("expected 200 OK, got %q %q", statusLine, body)
	}
	var okResp notifySuccessResponse
	if err := json.Unmarshal([]byte(body), &okResp); err != nil {
		t.Fatalf("unmarshal response: %v (%q)", err, body)
	}
	if !okResp.OK || !okResp.Delivered || okResp.Footprint != 14_500_000 || okResp.PeakFootprint != 19_200_000 {
		t.Fatalf("unexpected notify response: %+v", okResp)
	}

	dupRaw := runRelayRawRequest(t, relay, mac1IP, makeRawNotifyHTTP(claimed.Token, validPayload))
	statusLine, body = parseHTTPResponseBody(t, dupRaw)
	if !strings.Contains(statusLine, "200") {
		t.Fatalf("expected 200 OK on dedup, got %q %q", statusLine, body)
	}
	var dupResp notifySuccessResponse
	if err := json.Unmarshal([]byte(body), &dupResp); err != nil {
		t.Fatalf("unmarshal dedup response: %v (%q)", err, body)
	}
	if !dupResp.OK || dupResp.Delivered {
		t.Fatalf("expected ok=true delivered=false on duplicate id, got %+v", dupResp)
	}

	receivedMu.Lock()
	defer receivedMu.Unlock()
	if len(received) != 1 {
		t.Fatalf("expected handler invoked once, got %d", len(received))
	}
	got := received[0]
	if got.ID != "dec-1" || got.Kind != "decision" || got.AgentID != "alpha" ||
		got.ChannelID != "111222333444555666" || got.Title != "Deploy Approval" || got.Body != "Approve staging rollout?" {
		t.Fatalf("unexpected handler payload: %+v", got)
	}
}

func TestRelayNotifyDedupRingEvictionAndErrorRetry(t *testing.T) {
	relay := NewRelay(nil, func() (uint64, uint64) { return 1024, 2048 })
	defer relay.Close()

	macIP := "100.64.0.10"
	if _, err := relay.AuthorizeMacPeer(macIP, DefaultClaimTTL); err != nil {
		t.Fatal(err)
	}
	claimRaw := runRelayRawRequest(t, relay, macIP, "POST /proxy/claim HTTP/1.1\r\nHost: proxy\r\nContent-Length: 0\r\n\r\n")
	_, claimBody := parseHTTPResponseBody(t, claimRaw)
	var claimed claimResponse
	if err := json.Unmarshal([]byte(claimBody), &claimed); err != nil {
		t.Fatal(err)
	}

	var failNext atomic.Bool
	failNext.Store(true)
	var callCount atomic.Int32
	relay.SetNotifyHandler(func(req NotifyRequest) error {
		callCount.Add(1)
		if failNext.Load() {
			return errors.New("notifications_denied")
		}
		return nil
	})

	payload0 := `{"id":"ev-0","kind":"failed","agent_id":"a","channel_id":"c","title":"Build Failed","body":"Exit 1"}`
	errRaw := runRelayRawRequest(t, relay, macIP, makeRawNotifyHTTP(claimed.Token, payload0))
	statusLine, body := parseHTTPResponseBody(t, errRaw)
	if !strings.Contains(statusLine, "500") {
		t.Fatalf("expected 500 on handler error, got %q %q", statusLine, body)
	}
	var errResp notifyErrorResponse
	if err := json.Unmarshal([]byte(body), &errResp); err != nil {
		t.Fatalf("unmarshal error response: %v (%q)", err, body)
	}
	if errResp.OK || errResp.Error != "notifications_denied" || errResp.Footprint != 1024 || errResp.PeakFootprint != 2048 {
		t.Fatalf("unexpected error response: %+v", errResp)
	}

	failNext.Store(false)
	for i := 0; i < notifyDedupCapacity; i++ {
		payload := fmt.Sprintf(`{"id":"ev-%d","kind":"completed","agent_id":"a","channel_id":"","title":"Done %d","body":"ok"}`, i, i)
		raw := runRelayRawRequest(t, relay, macIP, makeRawNotifyHTTP(claimed.Token, payload))
		st, b := parseHTTPResponseBody(t, raw)
		var resp notifySuccessResponse
		if !strings.Contains(st, "200") || json.Unmarshal([]byte(b), &resp) != nil || !resp.OK || !resp.Delivered {
			t.Fatalf("expected delivery for ev-%d, got %q %q", i, st, b)
		}
	}

	rawDup := runRelayRawRequest(t, relay, macIP, makeRawNotifyHTTP(claimed.Token, payload0))
	_, bDup := parseHTTPResponseBody(t, rawDup)
	var respDup notifySuccessResponse
	if json.Unmarshal([]byte(bDup), &respDup) != nil || !respDup.OK || respDup.Delivered {
		t.Fatalf("expected ev-0 still deduped inside 64-entry ring, got %q", bDup)
	}

	payload64 := `{"id":"ev-64","kind":"completed","agent_id":"a","channel_id":"","title":"Done 64","body":"ok"}`
	raw64 := runRelayRawRequest(t, relay, macIP, makeRawNotifyHTTP(claimed.Token, payload64))
	_, b64 := parseHTTPResponseBody(t, raw64)
	var resp64 notifySuccessResponse
	if json.Unmarshal([]byte(b64), &resp64) != nil || !resp64.OK || !resp64.Delivered {
		t.Fatalf("expected ev-64 delivered, got %q", b64)
	}

	rawEvicted := runRelayRawRequest(t, relay, macIP, makeRawNotifyHTTP(claimed.Token, payload0))
	_, bEvicted := parseHTTPResponseBody(t, rawEvicted)
	var respEvicted notifySuccessResponse
	if json.Unmarshal([]byte(bEvicted), &respEvicted) != nil || !respEvicted.OK || !respEvicted.Delivered {
		t.Fatalf("expected ev-0 evicted after 65th unique id, got %q", bEvicted)
	}
	if callCount.Load() != int32(1+notifyDedupCapacity+2) {
		t.Fatalf("unexpected total handler calls: %d", callCount.Load())
	}
}

func TestRelayNotifyOversizedAndSanitization(t *testing.T) {
	relay := NewRelay(nil, nil)
	defer relay.Close()

	var captured NotifyRequest
	relay.SetNotifyHandler(func(req NotifyRequest) error {
		captured = req
		return nil
	})

	macIP := "100.64.0.10"
	if _, err := relay.AuthorizeMacPeer(macIP, DefaultClaimTTL); err != nil {
		t.Fatal(err)
	}
	claimRaw := runRelayRawRequest(t, relay, macIP, "POST /proxy/claim HTTP/1.1\r\nHost: proxy\r\nContent-Length: 0\r\n\r\n")
	_, claimBody := parseHTTPResponseBody(t, claimRaw)
	var claimed claimResponse
	if err := json.Unmarshal([]byte(claimBody), &claimed); err != nil {
		t.Fatal(err)
	}

	oversized := fmt.Sprintf(`{"id":"big","kind":"completed","title":"t","body":"%s"}`, strings.Repeat("x", notifyMaxBodyBytes+100))
	clientBig, serverBig := net.Pipe()
	defer func() { _ = clientBig.Close() }()
	go relay.handleConn(&spoofedAddrConn{
		Conn:   serverBig,
		remote: &net.TCPAddr{IP: net.ParseIP(macIP), Port: 54321},
	})
	go func() {
		_, _ = clientBig.Write([]byte(makeRawNotifyHTTP(claimed.Token, oversized)))
	}()
	bigBytes, err := io.ReadAll(clientBig)
	if err != nil {
		t.Fatalf("read 413 response: %v", err)
	}
	st, b := parseHTTPResponseBody(t, string(bigBytes))
	if !strings.Contains(st, "413") || !strings.Contains(b, `"payload_too_large"`) {
		t.Fatalf("expected 413 payload_too_large, got %q %q", st, b)
	}

	customKindRaw := runRelayRawRequest(t, relay, macIP, makeRawNotifyHTTP(claimed.Token, `{"id":"k1","kind":"custom_event","title":"T","body":"B"}`))
	st, b = parseHTTPResponseBody(t, customKindRaw)
	if !strings.Contains(st, "200") || captured.Kind != "custom_event" {
		t.Fatalf("expected 200 OK passing custom kind through, got %q %q (captured %+v)", st, b, captured)
	}

	emptyRaw := runRelayRawRequest(t, relay, macIP, makeRawNotifyHTTP(claimed.Token, `{"id":"e1","kind":"decision","title":"  ","body":"\n\t"}`))
	st, b = parseHTTPResponseBody(t, emptyRaw)
	if !strings.Contains(st, "400") || !strings.Contains(b, `"empty_notification"`) {
		t.Fatalf("expected 400 empty_notification, got %q %q", st, b)
	}

	longID := "id-" + strings.Repeat("a", 200)
	longTitle := "Title-" + strings.Repeat("t", 200)
	longKorean := strings.Repeat("가", 600)
	sanitizePayload, err := json.Marshal(NotifyRequest{
		ID:        "  " + longID + "\r\n ",
		Kind:      "DECISION",
		AgentID:   "alpha\x00",
		ChannelID: " 12345\t",
		Title:     longTitle,
		Body:      longKorean,
		Options:   []NotifyOption{{Ordinal: 1, Label: " 지금\n배포 "}, {Ordinal: 3, Label: "Wait"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	sanRaw := runRelayRawRequest(t, relay, macIP, makeRawNotifyHTTP(claimed.Token, string(sanitizePayload)))
	st, b = parseHTTPResponseBody(t, sanRaw)
	if !strings.Contains(st, "200") {
		t.Fatalf("expected 200 OK for sanitized payload, got %q %q", st, b)
	}
	if captured.ID != longID || captured.Kind != "DECISION" || captured.AgentID != "alpha" ||
		captured.ChannelID != "12345" || captured.Title != longTitle || captured.Body != longKorean {
		t.Fatalf("unexpected sanitized fields (no truncation expected): id_len=%d title_len=%d body_runes=%d kind=%q",
			len(captured.ID), len(captured.Title), len([]rune(captured.Body)), captured.Kind)
	}
	if want := []NotifyOption{{Ordinal: 1, Label: "지금 배포"}, {Ordinal: 3, Label: "Wait"}}; !slices.Equal(captured.Options, want) {
		t.Fatalf("unexpected options: %+v", captured.Options)
	}
}

func newOwnershipRelay(t *testing.T) (*Relay, *mockRemotePairingDevice, *atomic.Int64) {
	t.Helper()
	rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
	dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)
	relay := NewRelay(dev.dial, nil)
	base := time.Unix(1700000000, 0)
	elapsed := new(atomic.Int64)
	relay.now = func() time.Time { return base.Add(time.Duration(elapsed.Load())) }
	t.Cleanup(relay.Close)
	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}
	return relay, dev, elapsed
}

func startAttach(t *testing.T, handle func(net.Conn), ip, token string) (net.Conn, *bufio.Reader, string) {
	t.Helper()
	return sendAttach(t, handle, ip, fmt.Sprintf("{\"op\":\"attach\",\"token\":\"%s\"}", token))
}

func sendAttach(t *testing.T, handle func(net.Conn), ip, request string) (net.Conn, *bufio.Reader, string) {
	t.Helper()
	client, server := net.Pipe()
	t.Cleanup(func() { _ = client.Close() })
	_ = client.SetDeadline(time.Now().Add(5 * time.Second))
	go handle(&spoofedAddrConn{Conn: server, remote: &net.TCPAddr{IP: net.ParseIP(ip), Port: 50001}})
	if _, err := fmt.Fprintln(client, request); err != nil {
		t.Fatal(err)
	}
	br := bufio.NewReader(client)
	line, err := br.ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	return client, br, strings.TrimSpace(line)
}

func attachApp(t *testing.T, relay *Relay) (net.Conn, *bufio.Reader, string) {
	t.Helper()
	credential, err := relay.IssueLocalAttach()
	if err != nil {
		t.Fatal(err)
	}
	return startAttach(t, relay.handleLocalConn, "10.7.0.2", credential.Token)
}

func requireEcho(t *testing.T, conn net.Conn, br *bufio.Reader, message string) {
	t.Helper()
	if err := writeFramedIPv6(conn, makeIPv6Packet(17, []byte(message))); err != nil {
		t.Fatal(err)
	}
	pkt, err := readFramedIPv6(br)
	if err != nil || string(pkt[40:]) != message {
		t.Fatalf("expected echo %q, got %v (%v)", message, pkt, err)
	}
}

func requireAttached(t *testing.T, line string) {
	t.Helper()
	var header AttachHeader
	if err := json.Unmarshal([]byte(line), &header); err != nil || header.ServerRSDPort != 58783 {
		t.Fatalf("expected attach header, got %q (%v)", line, err)
	}
}

func waitForOwner(t *testing.T, relay *Relay, owner string) {
	t.Helper()
	limit := time.Now().Add(2 * time.Second)
	for relay.Status().AttachedOwner != owner {
		if time.Now().After(limit) {
			t.Fatalf("expected owner %q, got %+v", owner, relay.Status())
		}
		time.Sleep(time.Millisecond)
	}
}

func TestLiveAppAttachRejectsMacAsBusy(t *testing.T) {
	relay, dev, elapsed := newOwnershipRelay(t)
	macToken := claimTestMac(t, relay, "100.64.0.10")
	app, appReader, line := attachApp(t, relay)
	requireAttached(t, line)
	requireEcho(t, app, appReader, "call-before")

	for range 3 {
		_, macReader, line := startAttach(t, relay.handleConn, "100.64.0.10", macToken)
		if line != `{"error":"busy","owner":"app"}` {
			t.Fatalf("expected explicit busy, got %q", line)
		}
		if _, err := macReader.ReadByte(); !errors.Is(err, io.EOF) {
			t.Fatalf("expected busy connection to close, got %v", err)
		}
	}
	requireEcho(t, app, appReader, "call-after")

	for range 4 {
		elapsed.Add(int64(20 * time.Second))
		if _, err := app.Write([]byte{0, 0, 0, 0}); err != nil {
			t.Fatal(err)
		}
		requireEcho(t, app, appReader, "alive")
		if _, _, line := startAttach(t, relay.handleConn, "100.64.0.10", macToken); line != `{"error":"busy","owner":"app"}` {
			t.Fatalf("heartbeat did not keep ownership: %q", line)
		}
	}
	if st := relay.Status(); st.AttachedOwner != OwnerApp || st.AttachedPeerIP != "10.7.0.2" || dev.tunnelCount.Load() != 1 {
		t.Fatalf("unexpected owner state: %+v tunnels=%d", st, dev.tunnelCount.Load())
	}
}

func TestHeartbeatAloneKeepsOwnership(t *testing.T) {
	relay, _, elapsed := newOwnershipRelay(t)
	macToken := claimTestMac(t, relay, "100.64.0.10")
	app, _, line := attachApp(t, relay)
	requireAttached(t, line)
	elapsed.Add(int64(attachStaleAfter - time.Second))
	if _, err := app.Write([]byte{0, 0, 0, 0}); err != nil {
		t.Fatal(err)
	}
	relay.mu.Lock()
	client := relay.attached
	relay.mu.Unlock()
	limit := time.Now().Add(2 * time.Second)
	for client.lastSeen.Load() != relay.now().UnixNano() {
		if time.Now().After(limit) {
			t.Fatal("heartbeat was not recorded")
		}
		time.Sleep(time.Millisecond)
	}
	elapsed.Add(int64(attachStaleAfter - time.Second))
	if _, _, line := startAttach(t, relay.handleConn, "100.64.0.10", macToken); !strings.Contains(line, `"busy"`) {
		t.Fatalf("expected busy after heartbeat, got %q", line)
	}
}

func TestStaleAppAttachIsReplacedByMac(t *testing.T) {
	relay, dev, elapsed := newOwnershipRelay(t)
	macToken := claimTestMac(t, relay, "100.64.0.10")
	app, appReader, line := attachApp(t, relay)
	requireAttached(t, line)
	requireEcho(t, app, appReader, "before-suspend")

	elapsed.Add(int64(attachStaleAfter))
	mac, macReader, line := startAttach(t, relay.handleConn, "100.64.0.10", macToken)
	requireAttached(t, line)
	if _, err := appReader.ReadByte(); !errors.Is(err, io.EOF) {
		t.Fatalf("expected stale app connection to close, got %v", err)
	}
	requireEcho(t, mac, macReader, "mac-took-over")
	if st := relay.Status(); st.AttachedOwner != OwnerMac || dev.tunnelCount.Load() != 1 {
		t.Fatalf("replacement did not reuse the inner tunnel: %+v tunnels=%d", st, dev.tunnelCount.Load())
	}
}

func TestAppReleaseFreesOwnershipForMac(t *testing.T) {
	relay, dev, _ := newOwnershipRelay(t)
	macToken := claimTestMac(t, relay, "100.64.0.10")
	app, appReader, line := attachApp(t, relay)
	requireAttached(t, line)
	requireEcho(t, app, appReader, "in-call")
	_ = app.Close()
	waitForOwner(t, relay, "")

	mac, macReader, line := startAttach(t, relay.handleConn, "100.64.0.10", macToken)
	requireAttached(t, line)
	requireEcho(t, mac, macReader, "after-call")
	if dev.tunnelCount.Load() != 1 {
		t.Fatalf("expected one inner tunnel, got %d", dev.tunnelCount.Load())
	}
}

func TestLiveMacBlocksOtherOwnersButCanReattach(t *testing.T) {
	relay, _, elapsed := newOwnershipRelay(t)
	first := claimTestMac(t, relay, "100.64.0.10")
	second := claimTestMac(t, relay, "100.64.0.11")
	mac, macReader, line := startAttach(t, relay.handleConn, "100.64.0.10", first)
	requireAttached(t, line)
	requireEcho(t, mac, macReader, "batch")

	if _, _, line := attachApp(t, relay); line != `{"error":"busy","owner":"mac"}` {
		t.Fatalf("expected app to see the Mac owner, got %q", line)
	}
	if _, _, line := startAttach(t, relay.handleConn, "100.64.0.11", second); line != `{"error":"busy","owner":"mac"}` {
		t.Fatalf("expected the other Mac to see busy, got %q", line)
	}
	again, againReader, line := startAttach(t, relay.handleConn, "100.64.0.10", first)
	requireAttached(t, line)
	if _, err := macReader.ReadByte(); !errors.Is(err, io.EOF) {
		t.Fatalf("expected the old session of the same Mac to close, got %v", err)
	}
	requireEcho(t, again, againReader, "reattached")

	elapsed.Add(int64(attachStaleAfter))
	app, appReader, line := attachApp(t, relay)
	requireAttached(t, line)
	requireEcho(t, app, appReader, "app-after-stale-mac")
}

func TestMacPauseAndRevokeLeaveAppAttached(t *testing.T) {
	relay, _, _ := newOwnershipRelay(t)
	macToken := claimTestMac(t, relay, "100.64.0.10")
	app, appReader, line := attachApp(t, relay)
	requireAttached(t, line)
	relay.SetControlPaused(true)
	if _, _, line := startAttach(t, relay.handleConn, "100.64.0.10", macToken); line != `{"error":"control_paused"}` {
		t.Fatalf("expected pause to take priority for a Mac, got %q", line)
	}
	if err := relay.RevokeMacPeer("100.64.0.10"); err != nil {
		t.Fatal(err)
	}
	if err := relay.RevokeMacPeer("10.7.0.2"); err != nil {
		t.Fatal(err)
	}
	requireEcho(t, app, appReader, "still-attached")
	relay.Clear()
	if _, err := appReader.ReadByte(); !errors.Is(err, io.EOF) {
		t.Fatalf("expected clearing the trust record to end the app session, got %v", err)
	}
}

func TestLocalAttachCredentialIsPerSession(t *testing.T) {
	unconfigured := NewRelay(nil, nil)
	defer unconfigured.Close()
	if _, err := unconfigured.IssueLocalAttach(); !errors.Is(err, ErrNotConfigured) {
		t.Fatalf("expected not configured, got %v", err)
	}
	relay, _, _ := newOwnershipRelay(t)
	macToken := claimTestMac(t, relay, "10.7.0.2")
	const unauthorized = `{"error":"unauthorized"}`
	deny := func(token string) {
		t.Helper()
		if _, _, line := startAttach(t, relay.handleLocalConn, "10.7.0.2", token); line != unauthorized {
			t.Fatalf("expected unauthorized, got %q", line)
		}
	}
	deny("")
	deny(macToken)
	old, err := relay.IssueLocalAttach()
	if err != nil {
		t.Fatal(err)
	}
	current, err := relay.IssueLocalAttach()
	if err != nil {
		t.Fatal(err)
	}
	if len(current.Token) != 64 || current.Token == old.Token || current.Port != DefaultListenPort {
		t.Fatal("expected a fresh 256-bit token for the default port")
	}
	deny(old.Token)
	if _, _, line := startAttach(t, relay.handleConn, "100.64.0.10", current.Token); line != `{"error":"peer_not_allowed"}` {
		t.Fatalf("local credential must not work from the tailnet, got %q", line)
	}
	_, _, line := startAttach(t, relay.handleLocalConn, "10.7.0.2", current.Token)
	requireAttached(t, line)
	deny(current.Token)
	raw, err := json.Marshal(relay.Status())
	if err != nil || bytes.Contains(raw, []byte(current.Token)) {
		t.Fatal("status must not expose the credential")
	}
	cleared, err := relay.IssueLocalAttach()
	if err != nil {
		t.Fatal(err)
	}
	relay.Clear()
	deny(cleared.Token)
}

func TestConcurrentOwnersNeverPreemptEachOther(t *testing.T) {
	relay, dev, _ := newOwnershipRelay(t)
	tokens := make([]string, 8)
	for i := range tokens {
		tokens[i] = claimTestMac(t, relay, fmt.Sprintf("100.64.0.%d", i+1))
	}
	credential, err := relay.IssueLocalAttach()
	if err != nil {
		t.Fatal(err)
	}
	type outcome struct {
		conn net.Conn
		line string
		err  error
	}
	results := make(chan outcome, len(tokens)+1)
	start := make(chan struct{})
	attempt := func(handle func(net.Conn), ip, token string) {
		client, server := net.Pipe()
		_ = client.SetDeadline(time.Now().Add(10 * time.Second))
		go handle(&spoofedAddrConn{Conn: server, remote: &net.TCPAddr{IP: net.ParseIP(ip), Port: 50001}})
		<-start
		_, err := fmt.Fprintf(client, "{\"op\":\"attach\",\"token\":\"%s\"}\n", token)
		var line string
		if err == nil {
			line, err = bufio.NewReader(client).ReadString('\n')
		}
		results <- outcome{client, line, err}
	}
	for i, token := range tokens {
		go attempt(relay.handleConn, fmt.Sprintf("100.64.0.%d", i+1), token)
	}
	go attempt(relay.handleLocalConn, "10.7.0.2", credential.Token)
	close(start)
	winners := 0
	for range len(tokens) + 1 {
		result := <-results
		defer func() { _ = result.conn.Close() }()
		if result.err != nil {
			t.Fatal(result.err)
		}
		if strings.Contains(result.line, `"server_rsd_port"`) {
			winners++
		} else if !strings.Contains(result.line, `"busy"`) {
			t.Fatalf("unexpected loser response %q", result.line)
		}
	}
	if winners != 1 || dev.tunnelCount.Load() != 1 {
		t.Fatalf("expected one owner and one tunnel, got %d and %d", winners, dev.tunnelCount.Load())
	}
}

func TestLocalListenerServesAppOverVirtualInterface(t *testing.T) {
	relay, _, _ := newOwnershipRelay(t)
	device := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol},
	})
	defer device.Close()
	link := channel.New(256, 1280, "")
	defer link.Close()
	if err := device.CreateNIC(1, link); err != nil {
		t.Fatal(err)
	}
	address := tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddressWithPrefix{Address: tcpip.AddrFrom4(localDeviceIP), PrefixLen: 32},
	}
	if err := device.AddProtocolAddress(1, address, stack.AddressProperties{}); err != nil {
		t.Fatal(err)
	}
	device.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}})
	dialer, err := NewLocalDialer(func(raw []byte, _ int) bool {
		pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(raw)})
		link.InjectInbound(ipv4.ProtocolNumber, pkt)
		pkt.DecRef()
		return true
	})
	if err != nil {
		t.Fatal(err)
	}
	defer dialer.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	go func() {
		for {
			pkt := link.ReadContext(ctx)
			if pkt == nil {
				return
			}
			view := pkt.ToView()
			dialer.Inject(view.AsSlice())
			view.Release()
			pkt.DecRef()
		}
	}()
	ln, err := dialer.Listen(DefaultListenPort)
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = relay.ServeLocal(ln) }()
	dial := func(payload string) (net.Conn, *bufio.Reader, string) {
		t.Helper()
		conn, err := gonet.DialContextTCP(ctx, device, tcpip.FullAddress{
			NIC: 1, Addr: tcpip.AddrFrom4(localVirtualPeerIP), Port: DefaultListenPort,
		}, ipv4.ProtocolNumber)
		if err != nil {
			t.Fatal(err)
		}
		_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
		if _, err := io.WriteString(conn, payload); err != nil {
			t.Fatal(err)
		}
		br := bufio.NewReader(conn)
		line, err := br.ReadString('\n')
		if err != nil {
			t.Fatal(err)
		}
		return conn, br, strings.TrimSpace(line)
	}
	if _, err := relay.AuthorizeMacPeer("10.7.0.2", DefaultClaimTTL); err != nil {
		t.Fatal(err)
	}
	for _, payload := range []string{
		"{\"op\":\"attach\",\"token\":\"guess\"}\n",
		"{\"op\":\"health\",\"token\":\"\"}\n",
		"POST /proxy/claim HTTP/1.1\r\n\r\n",
		"GET /proxy/health HTTP/1.1\r\n\r\n",
	} {
		conn, _, line := dial(payload)
		_ = conn.Close()
		if line != `{"error":"unauthorized"}` {
			t.Fatalf("unexpected local response to %q: %q", payload, line)
		}
	}
	credential, err := relay.IssueLocalAttach()
	if err != nil {
		t.Fatal(err)
	}
	app, br, line := dial(fmt.Sprintf("{\"op\":\"attach\",\"token\":\"%s\"}\n", credential.Token))
	requireAttached(t, line)
	requireEcho(t, app, br, strings.Repeat("x", 8000))
	waitForOwner(t, relay, OwnerApp)
	_ = app.Close()
	waitForOwner(t, relay, "")
}

type closeTrackingConn struct {
	net.Conn
	closed atomic.Bool
}

func (c *closeTrackingConn) Close() error {
	c.closed.Store(true)
	return c.Conn.Close()
}

func TestEnsureInnerDropsSessionWhenConfigChangesMidDial(t *testing.T) {
	for _, tc := range []struct {
		name           string
		clear          bool
		reconfigure    bool
		changePorts    bool
		changeTrust    bool
		wantErr        error
		wantStaleClose bool
		wantConnected  bool
	}{
		{name: "clear", clear: true, wantErr: ErrNotConfigured, wantStaleClose: true, wantConnected: false},
		{name: "configure same", reconfigure: true, wantStaleClose: false, wantConnected: true},
		{name: "configure changed ports", reconfigure: true, changePorts: true, wantStaleClose: true, wantConnected: true},
		{name: "configure changed trust", reconfigure: true, changeTrust: true, wantStaleClose: true, wantConnected: true},
		{name: "clear then configure", clear: true, reconfigure: true, wantStaleClose: true, wantConnected: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
			dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)
			dialEntered := make(chan struct{})
			releaseDial := make(chan struct{})
			var stale atomic.Pointer[closeTrackingConn]
			var activeDev atomic.Pointer[mockRemotePairingDevice]
			activeDev.Store(dev)
			relay := NewRelay(func(ctx context.Context, port uint16) (net.Conn, error) {
				conn, err := activeDev.Load().dial(ctx, port)
				if err != nil || port != activeDev.Load().tunnelPort {
					return conn, err
				}
				tracked := &closeTrackingConn{Conn: conn}
				if stale.CompareAndSwap(nil, tracked) {
					close(dialEntered)
					<-releaseDial
				}
				return tracked, nil
			}, nil)
			defer relay.Close()
			if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
				t.Fatal(err)
			}

			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			done := make(chan error, 1)
			go func() { done <- relay.EnsureInner(ctx, nil) }()
			select {
			case <-dialEntered:
			case <-ctx.Done():
				t.Fatal("tunnel dial did not start")
			}
			if tc.clear {
				relay.Clear()
			}
			if tc.reconfigure {
				nextTrust := rawTrust
				nextPorts := []uint16{49152}
				if tc.changePorts {
					nextPorts = []uint16{49152, 55000}
				}
				if tc.changeTrust {
					var nextHostPub ed25519.PublicKey
					var nextPeerPriv ed25519.PrivateKey
					var nextHostID, nextPeerID string
					nextTrust, nextHostPub, nextPeerPriv, nextHostID, nextPeerID = makeTestTrust(t)
					activeDev.Store(newMockDevice(nextHostPub, nextPeerPriv, nextHostID, nextPeerID, cipherPSKAES256CBCSSH384))
				}
				if err := relay.Configure(nextTrust, nextPorts, nil); err != nil {
					t.Fatal(err)
				}
			}
			close(releaseDial)

			if err := <-done; !errors.Is(err, tc.wantErr) {
				t.Fatalf("EnsureInner = %v, want %v", err, tc.wantErr)
			}
			if got := stale.Load().closed.Load(); got != tc.wantStaleClose {
				t.Fatalf("stale closed = %v, want %v", got, tc.wantStaleClose)
			}
			if got := relay.Status().InnerConnected; got != tc.wantConnected {
				t.Fatalf("InnerConnected = %v, want %v", got, tc.wantConnected)
			}
		})
	}
}

func TestTLSPSKCloseWaitsForConcurrentIO(t *testing.T) {
	for _, drain := range []bool{true, false} {
		t.Run(fmt.Sprintf("drain=%v", drain), func(t *testing.T) {
			client, server := net.Pipe()
			defer func() { _ = server.Close() }()
			psk := bytes.Repeat([]byte{7}, 32)
			accepted := make(chan *mockTLSPSKServer, 1)
			go func() {
				srv, _ := acceptTLSPSK(server, psk, cipherPSKAES256CBCSSH384)
				accepted <- srv
			}()
			conn, err := DialTLSPSK(client, psk)
			if err != nil {
				t.Fatal(err)
			}
			srv := <-accepted
			if srv == nil {
				t.Fatal("handshake failed")
			}

			pkt := makeIPv6Packet(17, []byte("payload"))
			var wg sync.WaitGroup
			run := func(step func() error) {
				wg.Add(1)
				go func() {
					defer wg.Done()
					for step() == nil {
					}
				}()
			}
			run(func() error { return conn.WriteIPv6Packet(pkt) })
			run(func() error { _, err := conn.ReadIPv6Packet(); return err })
			if drain {
				run(func() error { _, err := srv.readIPv6Packet(); return err })
				run(func() error { return srv.writeAppData(pkt) })
			}
			time.Sleep(20 * time.Millisecond)

			finished := make(chan struct{})
			go func() {
				defer close(finished)
				_ = conn.Close()
				wg.Wait()
			}()
			select {
			case <-finished:
			case <-time.After(3 * time.Second):
				t.Fatal("Close did not unblock pending reads and writes")
			}
			for _, key := range [][]byte{
				conn.keys.clientMACKey, conn.keys.serverMACKey, conn.keys.clientWriteKey, conn.keys.serverWriteKey,
			} {
				if !bytes.Equal(key, make([]byte, len(key))) {
					t.Fatal("key material survived Close")
				}
			}
		})
	}
}

func TestTLSPSKCloseKeepsKeysUntilIOFinishes(t *testing.T) {
	for _, side := range []string{"read", "write"} {
		t.Run(side, func(t *testing.T) {
			client, server := net.Pipe()
			defer func() { _ = server.Close() }()
			tracked := &closeTrackingConn{Conn: client}
			key := bytes.Repeat([]byte{7}, 32)
			conn := &TLSPSKConn{conn: tracked}
			busy := &conn.readMu
			if side == "read" {
				conn.keys.serverWriteKey = key
			} else {
				conn.keys.clientWriteKey = key
				busy = &conn.writeMu
			}

			busy.Lock()
			done := make(chan struct{})
			go func() {
				defer close(done)
				_ = conn.Close()
			}()
			limit := time.Now().Add(3 * time.Second)
			for !tracked.closed.Load() {
				if time.Now().After(limit) {
					t.Fatal("Close did not close the socket before waiting for I/O")
				}
				time.Sleep(time.Millisecond)
			}
			time.Sleep(20 * time.Millisecond)
			intact := bytes.Equal(key, bytes.Repeat([]byte{7}, 32))
			busy.Unlock()
			<-done
			if !intact {
				t.Fatal("key material was cleared while I/O was in progress")
			}
			if !bytes.Equal(key, make([]byte, 32)) {
				t.Fatal("key material survived Close")
			}
		})
	}
}

type faultInjectConn struct {
	net.Conn
	failWrites atomic.Bool
	writeErr   error
}

func (c *faultInjectConn) Write(p []byte) (int, error) {
	if c.failWrites.Load() {
		return 0, c.writeErr
	}
	return c.Conn.Write(p)
}

func waitForInnerState(t *testing.T, relay *Relay, connected bool) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if relay.Status().InnerConnected == connected {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for InnerConnected=%v", connected)
}

func TestLinkEndReasonsPersistenceAndHealth(t *testing.T) {
	rawTrust, hostPub, peerPriv, hostID, peerID := makeTestTrust(t)
	dev := newMockDevice(hostPub, peerPriv, hostID, peerID, cipherPSKAES256CBCSSH384)

	var clockMu sync.Mutex
	now := time.Unix(1_800_000_000, 0)
	getNow := func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return now
	}
	advance := func(d time.Duration) {
		clockMu.Lock()
		now = now.Add(d)
		clockMu.Unlock()
	}

	var storeMu sync.Mutex
	var persisted []byte
	loadStore := func() ([]byte, error) {
		storeMu.Lock()
		defer storeMu.Unlock()
		return bytes.Clone(persisted), nil
	}
	saveStore := func(data []byte) error {
		storeMu.Lock()
		defer storeMu.Unlock()
		persisted = bytes.Clone(data)
		return nil
	}

	var activeFault atomic.Pointer[faultInjectConn]
	dial := func(ctx context.Context, port uint16) (net.Conn, error) {
		conn, err := dev.dial(ctx, port)
		if err != nil || port != dev.tunnelPort {
			return conn, err
		}
		wrapped := &faultInjectConn{
			Conn:     conn,
			writeErr: errors.New("write failed on 10.7.0.1:55100"),
		}
		activeFault.Store(wrapped)
		return wrapped, nil
	}

	relay := NewRelay(dial, nil)
	relay.now = getNow
	relay.SetHistoryStore(loadStore, saveStore)
	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	if err := relay.EnsureInner(ctx, nil); err != nil {
		t.Fatal(err)
	}
	advance(95 * time.Second)
	dev.mu.Lock()
	innerSrv := dev.activeInner
	dev.mu.Unlock()
	_ = innerSrv.conn.Close()
	waitForInnerState(t, relay, false)

	ends := relay.Status().LinkEnds
	if len(ends) != 1 || ends[0].Reason != LinkEndReasonPeerClosed || ends[0].Detail != "" || ends[0].LifetimeSecs != 95 || ends[0].Approximate {
		t.Fatalf("unexpected peer_closed record: %+v", ends)
	}

	if err := relay.EnsureInner(ctx, nil); err != nil {
		t.Fatal(err)
	}
	advance(42 * time.Second)
	relay.Clear()
	ends = relay.Status().LinkEnds
	if len(ends) != 2 || ends[0].Reason != LinkEndReasonConfigurationCleared || ends[0].LifetimeSecs != 42 {
		t.Fatalf("unexpected configuration_cleared record: %+v", ends)
	}

	if err := relay.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}
	if err := relay.EnsureInner(ctx, nil); err != nil {
		t.Fatal(err)
	}
	advance(30 * time.Second)
	activeFault.Load().failWrites.Store(true)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = relay.Serve(ln) }()
	if _, err := relay.AuthorizeMacPeer("127.0.0.1", time.Minute); err != nil {
		t.Fatal(err)
	}
	claimReq, _ := http.NewRequest(http.MethodPost, "http://"+ln.Addr().String()+"/proxy/claim", nil)
	claimResp, err := http.DefaultClient.Do(claimReq)
	if err != nil {
		t.Fatal(err)
	}
	var claimed claimResponse
	if err := json.NewDecoder(claimResp.Body).Decode(&claimed); err != nil {
		t.Fatal(err)
	}
	_ = claimResp.Body.Close()

	attachConn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	_, _ = fmt.Fprintf(attachConn, "{\"op\":\"attach\",\"token\":%q}\n", claimed.Token)
	br := bufio.NewReader(attachConn)
	if _, err := br.ReadString('\n'); err != nil {
		t.Fatal(err)
	}
	pkt := makeIPv6Packet(17, []byte("trigger-write-fail"))
	var lenBuf [4]byte
	binary.BigEndian.PutUint32(lenBuf[:], uint32(len(pkt)))
	_, _ = attachConn.Write(lenBuf[:])
	_, _ = attachConn.Write(pkt)
	_ = attachConn.Close()
	waitForInnerState(t, relay, false)

	ends = relay.Status().LinkEnds
	if len(ends) != 3 || ends[0].Reason != LinkEndReasonError || ends[0].Detail != LinkEndDetailWrite || ends[0].LifetimeSecs != 30 {
		t.Fatalf("expected write error not overwritten by read close, got: %+v", ends)
	}

	if err := relay.EnsureInner(ctx, nil); err != nil {
		t.Fatal(err)
	}
	advance(120 * time.Second)
	relay.CloseWithReason("user")
	ends = relay.Status().LinkEnds
	if len(ends) != 4 || ends[0].Reason != LinkEndReasonVPNStopped || ends[0].Detail != "user" || ends[0].LifetimeSecs != 120 {
		t.Fatalf("unexpected vpn_stopped record: %+v", ends)
	}

	relay2 := NewRelay(dial, nil)
	relay2.now = getNow
	relay2.SetHistoryStore(loadStore, saveStore)
	if err := relay2.Configure(rawTrust, []uint16{49152}, nil); err != nil {
		t.Fatal(err)
	}
	if got := len(relay2.Status().LinkEnds); got != 4 {
		t.Fatalf("expected 4 persisted link_ends on restart, got %d", got)
	}
	for i := 0; i < 8; i++ {
		if err := relay2.EnsureInner(ctx, nil); err != nil {
			t.Fatal(err)
		}
		advance(10 * time.Second)
		relay2.Clear()
		if err := relay2.Configure(rawTrust, []uint16{49152}, nil); err != nil {
			t.Fatal(err)
		}
	}
	if got := len(relay2.Status().LinkEnds); got != maxLinkEndHistory {
		t.Fatalf("expected link_ends capped at %d, got %d", maxLinkEndHistory, got)
	}

	if err := relay2.EnsureInner(ctx, nil); err != nil {
		t.Fatal(err)
	}
	openedAt := getNow().Unix()
	advance(300 * time.Second)
	relay3 := NewRelay(dial, nil)
	relay3.now = getNow
	relay3.SetHistoryStore(loadStore, saveStore)
	ends3 := relay3.Status().LinkEnds
	if len(ends3) != maxLinkEndHistory {
		t.Fatalf("expected %d records, got %d", maxLinkEndHistory, len(ends3))
	}
	if ends3[0].Reason != LinkEndReasonExtensionRestarted || !ends3[0].Approximate || ends3[0].OpenedAt != openedAt || ends3[0].LifetimeSecs != 300 {
		t.Fatalf("unexpected extension_restarted record: %+v", ends3[0])
	}

	ln3, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = relay3.Serve(ln3) }()
	defer relay3.Close()
	if _, err := relay3.AuthorizeMacPeer("127.0.0.1", time.Minute); err != nil {
		t.Fatal(err)
	}
	cReq, _ := http.NewRequest(http.MethodPost, "http://"+ln3.Addr().String()+"/proxy/claim", nil)
	cResp, err := http.DefaultClient.Do(cReq)
	if err != nil {
		t.Fatal(err)
	}
	var cData claimResponse
	_ = json.NewDecoder(cResp.Body).Decode(&cData)
	_ = cResp.Body.Close()

	hReq, _ := http.NewRequest(http.MethodGet, "http://"+ln3.Addr().String()+"/proxy/health", nil)
	hReq.Header.Set("Authorization", "Bearer "+cData.Token)
	hResp, err := http.DefaultClient.Do(hReq)
	if err != nil {
		t.Fatal(err)
	}
	rawBody, _ := io.ReadAll(hResp.Body)
	_ = hResp.Body.Close()
	if hResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 from /proxy/health, got %d: %s", hResp.StatusCode, string(rawBody))
	}
	var health Status
	if err := json.Unmarshal(rawBody, &health); err != nil {
		t.Fatalf("invalid /proxy/health JSON: %v", err)
	}
	if len(health.LinkEnds) != maxLinkEndHistory || health.LinkEnds[0].Reason != LinkEndReasonExtensionRestarted {
		t.Fatalf("unexpected /proxy/health link_ends: %+v", health.LinkEnds)
	}
	endsJSON, _ := json.Marshal(health.LinkEnds)
	if strings.Contains(string(endsJSON), "10.7.0.1") || strings.Contains(string(endsJSON), "127.0.0.1") || strings.Contains(string(endsJSON), "55100") {
		t.Fatalf("link_ends leaked address or raw error text: %s", string(endsJSON))
	}
	relay2.Close()
}

func TestClassifyInnerErrors(t *testing.T) {
	if r, d := classifyInnerReadError(io.EOF); r != LinkEndReasonPeerClosed || d != "" {
		t.Fatalf("EOF -> %q %q", r, d)
	}
	if r, d := classifyInnerReadError(syscall.ECONNRESET); r != LinkEndReasonPeerClosed || d != "" {
		t.Fatalf("ECONNRESET -> %q %q", r, d)
	}
	if r, d := classifyInnerReadError(context.DeadlineExceeded); r != LinkEndReasonError || d != LinkEndDetailTimeout {
		t.Fatalf("DeadlineExceeded -> %q %q", r, d)
	}
	if r, d := classifyInnerReadError(ErrProtocol); r != LinkEndReasonError || d != LinkEndDetailProtocol {
		t.Fatalf("ErrProtocol -> %q %q", r, d)
	}
	if r, d := classifyInnerReadError(errors.New("custom")); r != LinkEndReasonError || d != LinkEndDetailOther {
		t.Fatalf("other -> %q %q", r, d)
	}
	if r, d := classifyInnerWriteError(errors.New("broken")); r != LinkEndReasonError || d != LinkEndDetailWrite {
		t.Fatalf("write -> %q %q", r, d)
	}
	if sanitizeStopDetail("user") != "user" || sanitizeStopDetail("other_vpn") != "other_vpn" || sanitizeStopDetail("raw secret detail") != "other" {
		t.Fatalf("sanitizeStopDetail failed")
	}
}
