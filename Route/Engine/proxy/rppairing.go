package proxy

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha512"
	"crypto/subtle"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"

	"golang.org/x/crypto/chacha20poly1305"
	"golang.org/x/crypto/hkdf"
)

const (
	rpMagic            = "RPPairing"
	rpProtocolVersion  = 19
	tlvTagIdentifier   = 0x01
	tlvTagPublicKey    = 0x03
	tlvTagEncrypted    = 0x05
	tlvTagState        = 0x06
	tlvTagError        = 0x07
	tlvTagSignature    = 0x0a
	maxRPFrameBodySize = 65535
)

var (
	ErrProtocol      = errors.New("protocol error")
	ErrPeerMismatch  = errors.New("peer identity mismatch")
	ErrTrustRejected = errors.New("pairing trust rejected")
)

type tlvItem struct {
	Tag  byte
	Data []byte
}

func encodeTLV8(items []tlvItem) []byte {
	var out []byte
	for _, item := range items {
		data := item.Data
		if len(data) == 0 {
			out = append(out, item.Tag, 0)
			continue
		}
		for len(data) > 0 {
			n := len(data)
			if n > 255 {
				n = 255
			}
			out = append(out, item.Tag, byte(n))
			out = append(out, data[:n]...)
			data = data[n:]
		}
	}
	return out
}

func decodeTLV8(raw []byte) (map[byte][]byte, error) {
	fields := make(map[byte][]byte)
	hasLast := false
	var lastTag byte
	for len(raw) > 0 {
		if len(raw) < 2 {
			return nil, ErrProtocol
		}
		tag := raw[0]
		size := int(raw[1])
		raw = raw[2:]
		if len(raw) < size {
			return nil, ErrProtocol
		}
		if hasLast && tag != lastTag {
			if _, exists := fields[tag]; exists {
				return nil, ErrProtocol
			}
		}
		fields[tag] = append(fields[tag], raw[:size]...)
		raw = raw[size:]
		lastTag = tag
		hasLast = true
	}
	return fields, nil
}

func deriveHKDF32(secret, salt, info []byte) ([]byte, error) {
	if len(secret) == 0 || isAllZero(secret) {
		return nil, ErrProtocol
	}
	r := hkdf.New(sha512.New, secret, salt, info)
	out := make([]byte, 32)
	if _, err := io.ReadFull(r, out); err != nil {
		return nil, err
	}
	return out, nil
}

func writeRPFrame(w io.Writer, payload any) error {
	body, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	if len(body) > maxRPFrameBodySize {
		return ErrProtocol
	}
	frame := make([]byte, len(rpMagic)+2+len(body))
	copy(frame, rpMagic)
	binary.BigEndian.PutUint16(frame[len(rpMagic):], uint16(len(body)))
	copy(frame[len(rpMagic)+2:], body)
	_, err = w.Write(frame)
	return err
}

func readRPFrame(r io.Reader) (map[string]any, error) {
	var hdr [len(rpMagic) + 2]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	if string(hdr[:len(rpMagic)]) != rpMagic {
		return nil, ErrProtocol
	}
	size := int(binary.BigEndian.Uint16(hdr[len(rpMagic):]))
	body := make([]byte, size)
	if _, err := io.ReadFull(r, body); err != nil {
		return nil, err
	}
	var env map[string]any
	if err := json.Unmarshal(body, &env); err != nil {
		return nil, ErrProtocol
	}
	return env, nil
}

func mapPath(m map[string]any, keys ...string) (any, bool) {
	var cur any = m
	for _, k := range keys {
		obj, ok := cur.(map[string]any)
		if !ok {
			return nil, false
		}
		cur, ok = obj[k]
		if !ok {
			return nil, false
		}
	}
	return cur, true
}

func jsonUint64(v any) (uint64, bool) {
	switch n := v.(type) {
	case float64:
		if n < 0 || n != float64(uint64(n)) {
			return 0, false
		}
		return uint64(n), true
	default:
		return 0, false
	}
}

func sendRPPlain(w io.Writer, seq int, value any) error {
	env := map[string]any{
		"message": map[string]any{
			"plain": map[string]any{
				"_0": value,
			},
		},
		"originatedBy":   "host",
		"sequenceNumber": seq,
	}
	return writeRPFrame(w, env)
}

func sendRPEncrypted(w io.Writer, seq int, ciphertext []byte) error {
	env := map[string]any{
		"message": map[string]any{
			"streamEncrypted": map[string]any{
				"_0": base64.StdEncoding.EncodeToString(ciphertext),
			},
		},
		"originatedBy":   "host",
		"sequenceNumber": seq,
	}
	return writeRPFrame(w, env)
}

func extractPairingData(env map[string]any) ([]byte, error) {
	raw, ok := mapPath(env, "message", "plain", "_0", "event", "_0", "pairingData", "_0", "data")
	if !ok {
		return nil, ErrProtocol
	}
	str, ok := raw.(string)
	if !ok {
		return nil, ErrProtocol
	}
	return base64.StdEncoding.DecodeString(str)
}

func checkTLVState(raw []byte, expectedState byte) (map[byte][]byte, error) {
	fields, err := decodeTLV8(raw)
	if err != nil {
		return nil, err
	}
	if errField, hasErr := fields[tlvTagError]; hasErr {
		if (expectedState == 2 || expectedState == 4) && len(errField) == 1 {
			return nil, ErrTrustRejected
		}
		return nil, ErrProtocol
	}
	state := fields[tlvTagState]
	if len(state) != 1 || state[0] != expectedState {
		return nil, ErrProtocol
	}
	return fields, nil
}

func PortAllowed(port uint16) bool {
	return port >= 49152 && port != 62078
}

func AuthenticateAndCreateListener(ctx context.Context, conn net.Conn, trust *Trust, primaryPort uint16) (uint16, []byte, error) {
	if trust == nil {
		return 0, nil, ErrInvalidTrust
	}
	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
		defer func() { _ = conn.SetDeadline(zeroTime) }()
	}
	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-ctx.Done():
			_ = conn.Close()
		case <-done:
		}
	}()

	seq := 0
	handshakeReq := map[string]any{
		"request": map[string]any{
			"_0": map[string]any{
				"handshake": map[string]any{
					"_0": map[string]any{
						"hostOptions": map[string]any{
							"attemptPairVerify": true,
						},
						"wireProtocolVersion": rpProtocolVersion,
					},
				},
			},
		},
	}
	if err := sendRPPlain(conn, seq, handshakeReq); err != nil {
		return 0, nil, err
	}
	seq++

	hsEnv, err := readRPFrame(conn)
	if err != nil {
		return 0, nil, err
	}
	hsInfo, ok := mapPath(hsEnv, "message", "plain", "_0", "response", "_1", "handshake", "_0")
	if !ok {
		return 0, nil, ErrProtocol
	}
	hsMap, ok := hsInfo.(map[string]any)
	if !ok {
		return 0, nil, ErrProtocol
	}
	ver, ok := jsonUint64(hsMap["wireProtocolVersion"])
	if !ok || ver < 8 {
		return 0, nil, ErrProtocol
	}
	if minRaw, exists := hsMap["minimumSupportedWireProtocolVersion"]; exists {
		minVer, ok := jsonUint64(minRaw)
		if !ok || minVer > rpProtocolVersion {
			return 0, nil, ErrProtocol
		}
	}

	xPriv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return 0, nil, err
	}
	clientXPub := xPriv.PublicKey().Bytes()

	m1 := encodeTLV8([]tlvItem{
		{Tag: tlvTagState, Data: []byte{0x01}},
		{Tag: tlvTagPublicKey, Data: clientXPub},
	})
	m1Req := map[string]any{
		"event": map[string]any{
			"_0": map[string]any{
				"pairingData": map[string]any{
					"_0": map[string]any{
						"data":            base64.StdEncoding.EncodeToString(m1),
						"kind":            "verifyManualPairing",
						"startNewSession": true,
					},
				},
			},
		},
	}
	if err := sendRPPlain(conn, seq, m1Req); err != nil {
		return 0, nil, err
	}
	seq++

	m2Env, err := readRPFrame(conn)
	if err != nil {
		return 0, nil, err
	}
	m2Bytes, err := extractPairingData(m2Env)
	if err != nil {
		return 0, nil, err
	}
	m2Fields, err := checkTLVState(m2Bytes, 2)
	if err != nil {
		return 0, nil, err
	}
	serverXPubBytes := m2Fields[tlvTagPublicKey]
	m2Enc := m2Fields[tlvTagEncrypted]
	if len(serverXPubBytes) != 32 || len(m2Enc) <= chacha20poly1305.Overhead {
		return 0, nil, ErrProtocol
	}
	serverXPub, err := ecdh.X25519().NewPublicKey(serverXPubBytes)
	if err != nil {
		return 0, nil, ErrProtocol
	}
	sharedSecret, err := xPriv.ECDH(serverXPub)
	if err != nil || isAllZero(sharedSecret) {
		return 0, nil, ErrProtocol
	}

	pvKey, err := deriveHKDF32(sharedSecret, []byte("Pair-Verify-Encrypt-Salt"), []byte("Pair-Verify-Encrypt-Info"))
	if err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}
	defer clear(pvKey)

	pvCipher, err := chacha20poly1305.New(pvKey)
	if err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}
	m2Plain, err := pvCipher.Open(nil, []byte("\x00\x00\x00\x00PV-Msg02"), m2Enc, nil)
	if err != nil {
		clear(sharedSecret)
		return 0, nil, ErrPeerMismatch
	}
	defer clear(m2Plain)

	m2Proof, err := decodeTLV8(m2Plain)
	if err != nil {
		clear(sharedSecret)
		return 0, nil, ErrPeerMismatch
	}
	if _, hasErr := m2Proof[tlvTagError]; hasErr {
		clear(sharedSecret)
		return 0, nil, ErrPeerMismatch
	}
	gotPeerID := m2Proof[tlvTagIdentifier]
	if len(gotPeerID) == 0 || subtle.ConstantTimeCompare(gotPeerID, trust.PeerID) != 1 {
		clear(sharedSecret)
		return 0, nil, ErrPeerMismatch
	}
	gotSig := m2Proof[tlvTagSignature]
	if len(gotSig) != ed25519.SignatureSize {
		clear(sharedSecret)
		return 0, nil, ErrPeerMismatch
	}
	signedByServer := make([]byte, 0, len(serverXPubBytes)+len(gotPeerID)+len(clientXPub))
	signedByServer = append(signedByServer, serverXPubBytes...)
	signedByServer = append(signedByServer, gotPeerID...)
	signedByServer = append(signedByServer, clientXPub...)
	if !ed25519.Verify(trust.PeerPublicKey, signedByServer, gotSig) {
		clear(sharedSecret)
		return 0, nil, ErrPeerMismatch
	}

	signedByHost := make([]byte, 0, len(clientXPub)+len(trust.HostID)+len(serverXPubBytes))
	signedByHost = append(signedByHost, clientXPub...)
	signedByHost = append(signedByHost, trust.HostID...)
	signedByHost = append(signedByHost, serverXPubBytes...)
	hostSig := ed25519.Sign(trust.HostPrivateKey, signedByHost)

	m3Plain := encodeTLV8([]tlvItem{
		{Tag: tlvTagIdentifier, Data: []byte(trust.HostID)},
		{Tag: tlvTagSignature, Data: hostSig},
	})
	defer clear(m3Plain)
	m3Enc := pvCipher.Seal(nil, []byte("\x00\x00\x00\x00PV-Msg03"), m3Plain, nil)
	m3 := encodeTLV8([]tlvItem{
		{Tag: tlvTagState, Data: []byte{0x03}},
		{Tag: tlvTagEncrypted, Data: m3Enc},
	})
	m3Req := map[string]any{
		"event": map[string]any{
			"_0": map[string]any{
				"pairingData": map[string]any{
					"_0": map[string]any{
						"data":            base64.StdEncoding.EncodeToString(m3),
						"kind":            "verifyManualPairing",
						"startNewSession": false,
					},
				},
			},
		},
	}
	if err := sendRPPlain(conn, seq, m3Req); err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}
	seq++

	m4Env, err := readRPFrame(conn)
	if err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}
	m4Bytes, err := extractPairingData(m4Env)
	if err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}
	if _, err := checkTLVState(m4Bytes, 4); err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}

	clientMainKey, err := deriveHKDF32(sharedSecret, nil, []byte("ClientEncrypt-main"))
	if err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}
	defer clear(clientMainKey)
	serverMainKey, err := deriveHKDF32(sharedSecret, nil, []byte("ServerEncrypt-main"))
	if err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}
	defer clear(serverMainKey)

	clientCipher, err := chacha20poly1305.New(clientMainKey)
	if err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}
	serverCipher, err := chacha20poly1305.New(serverMainKey)
	if err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}

	var zeroNonce [12]byte
	listenerReq, err := json.Marshal(map[string]any{
		"request": map[string]any{
			"_0": map[string]any{
				"createListener": map[string]any{
					"key":                   base64.StdEncoding.EncodeToString(sharedSecret),
					"transportProtocolType": "tcp",
				},
			},
		},
	})
	if err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}
	defer clear(listenerReq)
	encReq := clientCipher.Seal(nil, zeroNonce[:], listenerReq, nil)
	if err := sendRPEncrypted(conn, seq, encReq); err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}

	respEnv, err := readRPFrame(conn)
	if err != nil {
		clear(sharedSecret)
		return 0, nil, err
	}
	encRespRaw, ok := mapPath(respEnv, "message", "streamEncrypted", "_0")
	if !ok {
		clear(sharedSecret)
		return 0, nil, ErrProtocol
	}
	encRespStr, ok := encRespRaw.(string)
	if !ok {
		clear(sharedSecret)
		return 0, nil, ErrProtocol
	}
	encRespBytes, err := base64.StdEncoding.DecodeString(encRespStr)
	if err != nil {
		clear(sharedSecret)
		return 0, nil, ErrProtocol
	}
	respPlain, err := serverCipher.Open(nil, zeroNonce[:], encRespBytes, nil)
	if err != nil {
		clear(sharedSecret)
		return 0, nil, ErrProtocol
	}
	defer clear(respPlain)

	var respObj map[string]any
	if err := json.Unmarshal(respPlain, &respObj); err != nil {
		clear(sharedSecret)
		return 0, nil, ErrProtocol
	}
	valRaw, ok := mapPath(respObj, "response", "_1")
	if !ok {
		clear(sharedSecret)
		return 0, nil, ErrProtocol
	}
	valMap, ok := valRaw.(map[string]any)
	if !ok || len(valMap) != 1 {
		clear(sharedSecret)
		return 0, nil, ErrProtocol
	}
	portRaw, ok := mapPath(respObj, "response", "_1", "createListener", "port")
	if !ok {
		clear(sharedSecret)
		return 0, nil, ErrProtocol
	}
	portNum, ok := jsonUint64(portRaw)
	if !ok || portNum > 65535 {
		clear(sharedSecret)
		return 0, nil, ErrProtocol
	}
	port := uint16(portNum)
	if !PortAllowed(port) || port == primaryPort {
		clear(sharedSecret)
		return 0, nil, ErrProtocol
	}
	return port, bytes.Clone(sharedSecret), nil
}
