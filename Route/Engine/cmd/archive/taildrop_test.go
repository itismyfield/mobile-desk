package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"runtime"
	"sync"
	"testing"
	"time"

	"example.org/mobile-desk/route/mux"
	"example.org/mobile-desk/route/taildrop"
	"tailscale.com/ipn"
	"tailscale.com/net/netns"
	"tailscale.com/tailcfg"
	"tailscale.com/tstest/integration/testcontrol"
)

func waitFor(t *testing.T, what string, ready func() bool) {
	t.Helper()
	deadline := time.Now().Add(30 * time.Second)
	for !ready() {
		if time.Now().After(deadline) {
			t.Fatal("timed out: ", what)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func controlledNode(t *testing.T, controlURL, hostname string, state map[string][]byte, dir string, received func(taildrop.File)) *node {
	t.Helper()
	var mu sync.Mutex
	n, err := newNode(mux.New(func([]byte, int) bool { return true }), memoryCallbackStore(state, &mu), func(networkConfig) {})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(n.shutdown)
	if dir != "" {
		if err := n.enableTaildrop(dir, received); err != nil {
			t.Fatal(err)
		}
	}
	n.hostname = hostname
	prefs := n.defaultPrefs()
	prefs.ControlURL = controlURL
	if err := n.backend.Start(ipn.Options{UpdatePrefs: prefs}); err != nil {
		t.Fatal(err)
	}
	waitFor(t, "login "+hostname, func() bool {
		if n.backend.State() == ipn.NeedsLogin {
			_ = n.backend.StartLoginInteractive(context.Background())
			time.Sleep(200 * time.Millisecond)
		}
		nm := n.backend.NetMapNoPeers()
		return nm != nil && nm.GetAddresses().Len() > 0
	})
	return n
}

func TestTaildropBetweenNodes(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("peer API port reservation is specific to Darwin")
	}
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	control := &testcontrol.Server{AllNodesSameUser: true, DERPMap: &tailcfg.DERPMap{}, Logf: t.Logf}
	control.HTTPTestServer = httptest.NewUnstartedServer(control)
	control.HTTPTestServer.Start()
	t.Cleanup(control.HTTPTestServer.Close)

	received := make(chan taildrop.File, 4)
	state := map[string][]byte{}
	receiver := controlledNode(t, control.HTTPTestServer.URL, "receiver", state, t.TempDir(), func(f taildrop.File) { received <- f })
	sender := controlledNode(t, control.HTTPTestServer.URL, "sender", map[string][]byte{}, "", nil)
	sender.dial.UseNetstackForIP = func(netip.Addr) bool { return true }
	sender.dial.NetstackDialTCP = func(ctx context.Context, target netip.AddrPort) (net.Conn, error) {
		return sender.stack.DialContextTCP(ctx, target)
	}

	self := receiver.backend.NetMapNoPeers().SelfNode
	address := self.Addresses().At(0).Addr()
	waitFor(t, "peer API port", func() bool {
		_, ok := receiver.backend.GetPeerAPIPort(address)
		return ok
	})
	port, _ := receiver.backend.GetPeerAPIPort(address)
	if listener, err := net.Listen("tcp4", fmt.Sprintf(":%d", port)); err == nil {
		listener.Close()
		t.Fatal("peer API port is not reserved")
	}
	waitFor(t, "peers", func() bool {
		return len(sender.backend.NetMapWithPeers().Peers) == 1 && len(receiver.backend.NetMapWithPeers().Peers) == 1
	})
	client := &http.Client{Transport: sender.dial.PeerAPITransport(), Timeout: 30 * time.Second}
	base := fmt.Sprintf("http://%s/v0/put/", netip.AddrPortFrom(address, port))
	send := func(name string, body io.Reader, offset, length int64) int {
		t.Helper()
		request, err := http.NewRequest("PUT", base+name, body)
		if err != nil {
			t.Fatal(err)
		}
		request.ContentLength = length
		if offset > 0 {
			request.Header.Set("Range", fmt.Sprintf("bytes=%d-", offset))
		}
		response, err := client.Do(request)
		if err != nil {
			t.Log("send ", name, ": ", err)
			return 0
		}
		response.Body.Close()
		return response.StatusCode
	}

	payload := bytes.Repeat([]byte("taildrop payload"), 512<<10)
	if code := send("photo.jpg", bytes.NewReader(payload), 0, int64(len(payload))); code != http.StatusOK {
		t.Fatal("first transfer status ", code)
	}
	file := <-received
	if file.Name != "photo.jpg" || file.Size != int64(len(payload)) || file.Sender != "sender" || file.ID == "" {
		t.Fatalf("received %+v", file)
	}
	if data, err := os.ReadFile(file.Path); err != nil || sha256.Sum256(data) != sha256.Sum256(payload) {
		t.Fatal("contents differ ", err)
	}
	if code := send("photo.jpg", bytes.NewReader(payload), 0, int64(len(payload))); code != http.StatusOK || (<-received).Name != "photo (1).jpg" {
		t.Fatal("collision status ", code)
	}
	for _, name := range []string{"..%2Fescape.txt", "%2Fetc%2Fescape", "a%5Cb.txt", "a%00b.txt", "..", "%2E%2E"} {
		if code := send(name, bytes.NewReader(payload[:16]), 0, 16); code == http.StatusOK {
			t.Fatal("accepted ", name)
		}
	}

	half := int64(len(payload) / 2)
	broken := io.MultiReader(bytes.NewReader(payload[:half]), brokenReader{})
	if code := send("movie.mov", broken, 0, int64(len(payload))); code == http.StatusOK {
		t.Fatal("accepted interrupted transfer")
	}
	waitFor(t, "interrupted transfer to settle", func() bool {
		status, err := receiver.files.Status()
		return err == nil && status.Receiving == 0
	})
	response, err := client.Get(base + "movie.mov")
	if err != nil {
		t.Fatal(err)
	}
	var offset int64
	for decoder := json.NewDecoder(response.Body); ; {
		var block struct {
			Checksum string `json:"checksum"`
			Size     int64  `json:"size"`
		}
		if err := decoder.Decode(&block); err == io.EOF {
			break
		} else if err != nil {
			t.Fatal(err)
		}
		if block.Checksum != fmt.Sprintf("%x", sha256.Sum256(payload[offset:offset+block.Size])) {
			t.Fatal("partial block differs at ", offset)
		}
		offset += block.Size
	}
	response.Body.Close()
	if offset == 0 {
		t.Fatal("nothing to resume")
	}
	if code := send("movie.mov", bytes.NewReader(payload[offset:]), offset, int64(len(payload))-offset); code != http.StatusOK {
		t.Fatal("resume status ", code)
	}
	file = <-received
	if data, err := os.ReadFile(file.Path); err != nil || !bytes.Equal(data, payload) {
		t.Fatal("resumed contents differ ", err)
	}

	if err := receiver.setTaildropEnabled(false); err != nil || string(state[string(taildropEnabledStateKey)]) != "0" {
		t.Fatal("disable ", err)
	}
	if code := send("blocked.txt", bytes.NewReader(payload[:16]), 0, 16); code != http.StatusForbidden {
		t.Fatal("disabled status ", code)
	}
	if err := receiver.setTaildropEnabled(true); err != nil {
		t.Fatal(err)
	}
	if code := send("allowed.txt", bytes.NewReader(payload[:16]), 0, 16); code != http.StatusOK || (<-received).Name != "allowed.txt" {
		t.Fatal("enabled status ", code)
	}
	if status, err := receiver.files.Status(); err != nil || len(status.Files) != 4 || !status.Enabled || status.Receiving != 0 {
		t.Fatalf("status %+v %v", status, err)
	}
}

type brokenReader struct{}

func (brokenReader) Read([]byte) (int, error) { return 0, io.ErrUnexpectedEOF }
