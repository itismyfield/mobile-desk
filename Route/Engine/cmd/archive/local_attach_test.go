package main

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"testing"

	"example.org/mobile-desk/route/mux"
	"example.org/mobile-desk/route/proxy"
)

func syntheticTrust() []byte {
	host := ed25519.NewKeyFromSeed(bytes.Repeat([]byte{1}, ed25519.SeedSize))
	peer := ed25519.NewKeyFromSeed(bytes.Repeat([]byte{2}, ed25519.SeedSize))
	plist := fmt.Sprintf(
		`<plist version="1.0"><dict><key>identifier</key><string>host-test</string><key>public_key</key><data>%s</data><key>private_key</key><data>%s</data></dict></plist>`,
		base64.StdEncoding.EncodeToString(host.Public().(ed25519.PublicKey)),
		base64.StdEncoding.EncodeToString(host.Seed()),
	)
	record := binary.BigEndian.AppendUint16([]byte{1}, uint16(len(plist)))
	record = append(record, plist...)
	record = append(record, peer.Public().(ed25519.PublicKey)...)
	return append(record, "device-test"...)
}

func TestIssueLocalAttach(t *testing.T) {
	var mu sync.Mutex
	store := memoryCallbackStore(map[string][]byte{}, &mu)
	n, err := newNode(mux.New(func([]byte, int) bool { return true }), store, func(networkConfig) {})
	if err != nil {
		t.Fatal("init", err)
	}
	defer n.shutdown()

	if _, err := n.issueLocalAttach(); !errors.Is(err, proxy.ErrNotConfigured) {
		t.Fatalf("expected not configured before trust, got %v", err)
	}
	if err := n.relay.Configure(syntheticTrust(), nil, nil); err != nil {
		t.Fatal("configure", err)
	}
	credential, err := n.issueLocalAttach()
	if err != nil {
		t.Fatal("issue", err)
	}
	if raw, err := hex.DecodeString(credential.Token); err != nil || len(raw) != 32 || credential.Port != proxy.DefaultListenPort {
		t.Fatal("expected a 256-bit hex token for the default port")
	}
	encoded, err := json.Marshal(credential)
	if err != nil || string(encoded) != fmt.Sprintf(`{"port":%d,"token":"%s"}`, credential.Port, credential.Token) {
		t.Fatal("unexpected credential JSON")
	}
	status, err := json.Marshal(n.relay.Status())
	if err != nil {
		t.Fatal(err)
	}
	snapshot, err := json.Marshal(n.snapshot())
	if err != nil {
		t.Fatal(err)
	}
	for _, text := range []string{fmt.Sprint(credential), fmt.Sprintf("%+v", credential), fmt.Sprintf("%#v", credential), string(status), string(snapshot)} {
		if strings.Contains(text, credential.Token) {
			t.Fatal("token exposed outside the credential JSON")
		}
	}
	next, err := n.issueLocalAttach()
	if err != nil || next.Token == credential.Token {
		t.Fatal("expected a fresh token per issue")
	}
	n.relay.Clear()
	if _, err := n.issueLocalAttach(); !errors.Is(err, proxy.ErrNotConfigured) {
		t.Fatalf("expected not configured after clear, got %v", err)
	}
}
