package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"net/netip"
	"slices"
	"sync"
	"syscall"
	"testing"
	"time"

	"example.org/mobile-desk/route/mux"
	"example.org/mobile-desk/route/vectors"
	"golang.org/x/net/dns/dnsmessage"
	"tailscale.com/ipn"
	"tailscale.com/net/dns"
	"tailscale.com/tailcfg"
	"tailscale.com/types/dnstype"
	"tailscale.com/types/key"
	"tailscale.com/types/netmap"
	"tailscale.com/types/persist"
	"tailscale.com/util/dnsname"
	"tailscale.com/wgengine/router"
)

func memoryCallbackStore(backing map[string][]byte, mu *sync.Mutex) *callbackStore {
	return &callbackStore{
		read: func(key string) ([]byte, error) {
			mu.Lock()
			defer mu.Unlock()
			val, ok := backing[key]
			if !ok {
				return nil, ipn.ErrStateNotExist
			}
			return bytes.Clone(val), nil
		},
		write: func(key string, data []byte) error {
			mu.Lock()
			defer mu.Unlock()
			if data == nil {
				delete(backing, key)
			} else {
				backing[key] = bytes.Clone(data)
			}
			return nil
		},
	}
}

func tailRouter() *router.Config {
	return &router.Config{
		LocalAddrs: []netip.Prefix{netip.PrefixFrom(vectors.Self4, 32), netip.PrefixFrom(vectors.Self6, 128)},
		Routes:     []netip.Prefix{vectors.Range4, vectors.Range6},
	}
}

func TestNetworkConfig(t *testing.T) {
	r := tailRouter()
	r.Routes = append(r.Routes, netip.MustParsePrefix("0.0.0.0/0"), netip.MustParsePrefix("::/0"))
	d := &dns.OSConfig{
		Nameservers:   []netip.Addr{vectors.DNS4},
		SearchDomains: []dnsname.FQDN{"lab.test."},
		MatchDomains:  []dnsname.FQDN{"lab.test.", "100.in-addr.arpa."},
	}
	c := configuration(r, d)
	if !slices.Equal(c.Addresses, []netip.Addr{vectors.Self4, vectors.Self6}) ||
		!slices.Equal(c.Routes, []netip.Prefix{vectors.Range4, vectors.Range6}) ||
		!slices.Equal(c.Search, []string{"lab.test"}) ||
		!slices.Equal(c.Match, []string{"lab.test", "100.in-addr.arpa"}) ||
		!slices.Equal(c.Servers, d.Nameservers) {
		t.Fatal("settings")
	}
}

func TestOfflineNode(t *testing.T) {
	replies := make(chan []byte, 4)
	d := mux.New(func(p []byte, family int) bool {
		replies <- bytes.Clone(p)
		return true
	})
	var latest networkConfig
	var mu sync.Mutex
	store := memoryCallbackStore(map[string][]byte{}, &mu)
	n, err := newNode(d, store, func(c networkConfig) { latest = c })
	if err != nil {
		t.Fatal("offline init", err)
	}
	if _, ok := n.sys.StateStore.Get().(*callbackStore); !ok {
		t.Fatal("non-callback store")
	}
	live.Store(n)
	defer RouteEngineStop(nil)
	if err = n.sys.Router.Get().Set(tailRouter()); err != nil {
		t.Fatal("router", err)
	}
	cfg := dns.Config{
		AcceptDNS: true,
		Hosts:     map[dnsname.FQDN][]netip.Addr{"node.lab.test.": {vectors.Peer4}},
		Routes:    map[dnsname.FQDN][]*dnstype.Resolver{"lab.test.": nil},
	}
	if err = n.sys.DNSManager.Get().Set(cfg); err != nil {
		t.Fatal("DNS", err)
	}
	if !slices.Contains(latest.Servers, vectors.DNS4) || !slices.Contains(latest.Match, "lab.test") || !slices.Contains(latest.Addresses, vectors.Self4) {
		t.Fatal("expected split DNS callback")
	}
	for _, pair := range [][2]netip.Addr{{vectors.Self4, vectors.DNS4}, {vectors.Self6, vectors.DNS6}} {
		family := syscall.AF_INET
		if pair[0].Is6() {
			family = syscall.AF_INET6
		}
		query := vectors.UDP(pair[0], pair[1], 53000, 53, vectors.Query)
		if !d.Push(query, family) {
			t.Fatal("DNS push")
		}
		select {
		case resp := <-replies:
			offset := 28
			if pair[0].Is6() {
				offset = 48
			}
			var msg dnsmessage.Message
			if len(resp) < offset || msg.Unpack(resp[offset:]) != nil || msg.ID != 0x1234 || !msg.Response || len(msg.Answers) != 1 {
				t.Fatal("DNS response")
			}
			answer, ok := msg.Answers[0].Body.(*dnsmessage.AResource)
			if !ok || answer.A != vectors.Peer4.As4() {
				t.Fatal("DNS answer")
			}
		case <-time.After(3 * time.Second):
			t.Fatal("DNS timeout")
		}
	}
	RouteEngineStop(nil)
	if live.Load() != nil || d.Push(vectors.UDP(vectors.Self4, vectors.Peer4, 53000, 53, nil), syscall.AF_INET) {
		t.Fatal("device open")
	}
}

func TestCallbackStorePersistence(t *testing.T) {
	var mu sync.Mutex
	backing := map[string][]byte{}

	store1 := memoryCallbackStore(backing, &mu)
	if _, err := store1.ReadState("missing"); err != ipn.ErrStateNotExist {
		t.Fatalf("expected ErrStateNotExist, got %v", err)
	}
	if err := store1.WriteState("ephemeral", []byte("val")); err != nil {
		t.Fatal(err)
	}
	if got, err := store1.ReadState("ephemeral"); err != nil || string(got) != "val" {
		t.Fatalf("read back failed: %q %v", got, err)
	}
	if err := store1.WriteState("ephemeral", nil); err != nil {
		t.Fatal(err)
	}
	if _, err := store1.ReadState("ephemeral"); err != ipn.ErrStateNotExist {
		t.Fatalf("expected ErrStateNotExist after delete, got %v", err)
	}

	states1 := make(chan backendState, 8)
	d1 := mux.New(func(p []byte, family int) bool { return true })
	n1, err := newNode(d1, store1, func(networkConfig) {})
	if err != nil {
		t.Fatal("node1 init", err)
	}
	if err := n1.start("mobile-desk-test", func(s backendState) {
		select {
		case states1 <- s:
		default:
		}
	}); err != nil {
		n1.shutdown()
		t.Fatal("node1 start", err)
	}

	deadline := time.After(3 * time.Second)
	var sawNeedsLogin bool
	for !sawNeedsLogin {
		select {
		case st := <-states1:
			if st.BrowseURL != "" {
				n1.shutdown()
				t.Fatalf("unexpected interactive login URL on start: %s", st.BrowseURL)
			}
			if st.State == "NeedsLogin" {
				sawNeedsLogin = true
			}
		case <-deadline:
			n1.shutdown()
			t.Fatal("timed out waiting for NeedsLogin on node1")
		}
	}
	n1.shutdown()

	mu.Lock()
	machineKey1 := bytes.Clone(backing[string(ipn.MachineKeyStateKey)])
	keyCount := len(backing)
	mu.Unlock()
	if len(machineKey1) == 0 || keyCount == 0 {
		t.Fatalf("expected persisted state after node1 start, got %d keys", keyCount)
	}

	store2 := memoryCallbackStore(backing, &mu)
	d2 := mux.New(func(p []byte, family int) bool { return true })
	n2, err := newNode(d2, store2, func(networkConfig) {})
	if err != nil {
		t.Fatal("node2 init", err)
	}
	defer n2.shutdown()
	if err := n2.start("mobile-desk-test", func(backendState) {}); err != nil {
		t.Fatal("node2 start", err)
	}
	reloadedKey, err := store2.ReadState(ipn.MachineKeyStateKey)
	if err != nil || !bytes.Equal(reloadedKey, machineKey1) {
		t.Fatalf("machine key not preserved across restart: err=%v", err)
	}
	if n2.backend.Prefs().Hostname() != "mobile-desk-test" {
		t.Fatalf("unexpected hostname after reload: %q", n2.backend.Prefs().Hostname())
	}
	if res := n2.logout(); res != logoutServerConfirmed {
		t.Fatalf("expected logoutServerConfirmed when already logged out, got %v", res)
	}

	raw, err := json.Marshal(backendState{
		State:        "Running",
		TailscaleIPs: []netip.Addr{vectors.Self4},
		Peers:        2,
		SelfName:     "mobile-desk.tail.ts.net",
	})
	if err != nil {
		t.Fatal(err)
	}
	var decoded map[string]any
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded["selfName"] != "mobile-desk.tail.ts.net" {
		t.Fatalf("expected selfName in JSON, got %v", decoded["selfName"])
	}
}

func TestLogoutOfflineReturnsLocalOnly(t *testing.T) {
	var mu sync.Mutex
	profile := ipn.LoginProfile{
		ID:   "testprof",
		Name: "test@example.com",
		Key:  "profile-testprof",
	}
	profilesJSON, err := json.Marshal(map[ipn.ProfileID]ipn.LoginProfile{profile.ID: profile})
	if err != nil {
		t.Fatal(err)
	}
	saved := ipn.NewPrefs()
	saved.Hostname = "mobile-desk-offline"
	saved.WantRunning = true
	saved.ControlURL = "http://127.0.0.1:1"
	saved.Persist = &persist.Persist{
		PrivateNodeKey: key.NewNode(),
	}
	backing := map[string][]byte{
		string(ipn.KnownProfilesStateKey):  profilesJSON,
		string(ipn.CurrentProfileStateKey): []byte(profile.Key),
		string(profile.Key):                saved.ToBytes(),
	}
	store := memoryCallbackStore(backing, &mu)
	d := mux.New(func(p []byte, family int) bool { return true })
	n, err := newNode(d, store, func(networkConfig) {})
	if err != nil {
		t.Fatal("init", err)
	}
	defer n.shutdown()
	if err := n.backend.Start(ipn.Options{}); err != nil {
		t.Fatal("start", err)
	}
	if n.backend.CurrentProfile().ID() != profile.ID {
		t.Fatalf("expected restored profile %q, got %q", profile.ID, n.backend.CurrentProfile().ID())
	}
	res := n.logout()
	if res != logoutLocalOnly {
		t.Fatalf("expected logoutLocalOnly when control plane unreachable, got %v", res)
	}
	mu.Lock()
	_, hasMachineKey := backing[string(ipn.MachineKeyStateKey)]
	_, hasProfile := backing[string(profile.Key)]
	mu.Unlock()
	if !hasMachineKey {
		t.Fatal("machine key should remain in store after logout")
	}
	if hasProfile {
		t.Fatal("profile should be removed from store after logout")
	}
}

func TestOfflineNodeProxyListenersReady(t *testing.T) {
	var mu sync.Mutex
	store := memoryCallbackStore(map[string][]byte{}, &mu)
	d := mux.New(func(p []byte, family int) bool { return true })
	n, err := newNode(d, store, func(networkConfig) {})
	if err != nil {
		t.Fatal("init", err)
	}
	defer n.shutdown()
	if !n.stack.CheckLocalTransportEndpoints {
		t.Fatal("expected CheckLocalTransportEndpoints enabled")
	}
	if n.localDialer == nil || n.relay == nil {
		t.Fatal("expected localDialer and relay initialized")
	}
	st := n.relay.Status()
	if st.Configured || st.InnerConnected || st.ListenPort != 49202 || st.ListenError != "" {
		t.Fatalf("unexpected initial proxy status: %+v", st)
	}
	n.stack.UpdateNetstackIPs(&netmap.NetworkMap{
		SelfNode: (&tailcfg.Node{
			Addresses: []netip.Prefix{
				netip.PrefixFrom(vectors.Self4, 32),
				netip.PrefixFrom(vectors.Self6, 128),
			},
		}).View(),
	})
	for _, dst := range []netip.Addr{vectors.Self4, vectors.Self6} {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		conn, err := n.stack.DialContextTCP(ctx, netip.AddrPortFrom(dst, 49202))
		cancel()
		if err != nil {
			t.Fatalf("dial %s:49202 failed: %v", dst, err)
		}
		_, _ = conn.Write([]byte(`{"op":"health","token":"wrong"}` + "\n"))
		line, err := bufio.NewReader(conn).ReadString('\n')
		_ = conn.Close()
		if err != nil || !bytes.Contains([]byte(line), []byte(`"peer_not_allowed"`)) {
			t.Fatalf("unexpected response from %s:49202: %q (%v)", dst, line, err)
		}
	}
}

func TestExtractPeers(t *testing.T) {
	onlineTrue := true
	onlineFalse := false
	nm := &netmap.NetworkMap{
		SelfNode: (&tailcfg.Node{
			ID:        1,
			StableID:  "self-1",
			Name:      "iphone.tail.ts.net.",
			Addresses: []netip.Prefix{netip.MustParsePrefix("100.64.0.1/32")},
		}).View(),
		Peers: []tailcfg.NodeView{
			(&tailcfg.Node{
				ID:        1,
				StableID:  "self-1",
				Name:      "iphone.tail.ts.net.",
				Addresses: []netip.Prefix{netip.MustParsePrefix("100.64.0.1/32")},
			}).View(),
			(&tailcfg.Node{
				ID:       2,
				StableID: "peer-macmini",
				Name:     "mac-mini.tail.ts.net.",
				Hostinfo: (&tailcfg.Hostinfo{Hostname: "Mac-mini", OS: "macOS"}).View(),
				Addresses: []netip.Prefix{
					netip.MustParsePrefix("fd7a:115c:a1e0::20/128"),
					netip.MustParsePrefix("100.64.0.20/32"),
				},
				Online: &onlineFalse,
			}).View(),
			(&tailcfg.Node{
				ID:        3,
				StableID:  "peer-mbp",
				Name:      "macbook-a.tail.ts.net.",
				Hostinfo:  (&tailcfg.Hostinfo{Hostname: "MacBook-A", OS: "macOS"}).View(),
				Addresses: []netip.Prefix{netip.MustParsePrefix("100.64.0.10/32")},
				Online:    &onlineTrue,
			}).View(),
			(&tailcfg.Node{
				ID:        4,
				StableID:  "peer-dns-only",
				Name:      "linux-box.tail.ts.net.",
				Addresses: []netip.Prefix{netip.MustParsePrefix("100.64.0.30/32")},
				Online:    &onlineTrue,
			}).View(),
			(&tailcfg.Node{
				ID:       5,
				StableID: "peer-no-ip",
				Name:     "no-ip.tail.ts.net.",
			}).View(),
		},
	}

	got := extractPeers(nm)
	if len(got) != 3 {
		t.Fatalf("expected 3 peers (excluding self and no-ip), got %+v", got)
	}
	if got[0].ID != "peer-dns-only" || got[0].Name != "linux-box" || got[0].DNSName != "linux-box.tail.ts.net" || got[0].IP != "100.64.0.30" || !got[0].Online {
		t.Fatalf("unexpected peer[0]: %+v", got[0])
	}
	if got[1].ID != "peer-mbp" || got[1].Name != "MacBook-A" || got[1].DNSName != "macbook-a.tail.ts.net" || got[1].IP != "100.64.0.10" || got[1].OS != "macOS" || !got[1].Online {
		t.Fatalf("unexpected peer[1]: %+v", got[1])
	}
	if got[2].ID != "peer-macmini" || got[2].Name != "Mac-mini" || got[2].DNSName != "mac-mini.tail.ts.net" || got[2].IP != "100.64.0.20" || got[2].OS != "macOS" || got[2].Online {
		t.Fatalf("unexpected peer[2]: %+v", got[2])
	}

	raw, err := json.Marshal(backendState{
		State:        "Running",
		TailscaleIPs: []netip.Addr{vectors.Self4},
		Peers:        len(got),
		PeerList:     got,
		SelfName:     "iphone.tail.ts.net",
	})
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(raw, []byte(`"peerList"`)) || !bytes.Contains(raw, []byte(`"MacBook-A"`)) || !bytes.Contains(raw, []byte(`"dnsName":"macbook-a.tail.ts.net"`)) {
		t.Fatalf("expected peerList with dnsName in JSON, got %s", string(raw))
	}
}

func TestNodePeerStorePersistence(t *testing.T) {
	var mu sync.Mutex
	backing := map[string][]byte{}
	store1 := memoryCallbackStore(backing, &mu)
	d1 := mux.New(func(p []byte, family int) bool { return true })
	n1, err := newNode(d1, store1, func(networkConfig) {})
	if err != nil {
		t.Fatal(err)
	}
	exp, err := n1.relay.AuthorizeMacPeer("100.64.0.10", 10*time.Minute)
	if err != nil || exp <= 0 {
		n1.shutdown()
		t.Fatalf("AuthorizeMacPeer failed: %v", err)
	}
	n1.shutdown()

	store2 := memoryCallbackStore(backing, &mu)
	d2 := mux.New(func(p []byte, family int) bool { return true })
	n2, err := newNode(d2, store2, func(networkConfig) {})
	if err != nil {
		t.Fatal(err)
	}
	defer n2.shutdown()
	st := n2.relay.Status()
	if st.PendingClaimIPs["100.64.0.10"] != exp {
		t.Fatalf("expected pending claim restored from callbackStore, got %+v", st.PendingClaimIPs)
	}
}

func TestNodeLinkHistoryStoreWired(t *testing.T) {
	var mu sync.Mutex
	backing := map[string][]byte{
		string(proxyLinkHistoryStateKey): []byte(`{"open_since":1700000000,"link_ends":[]}`),
	}
	store := memoryCallbackStore(backing, &mu)
	d := mux.New(func(p []byte, family int) bool { return true })
	n, err := newNode(d, store, func(networkConfig) {})
	if err != nil {
		t.Fatal(err)
	}
	defer n.shutdownWithReason("user")
	st := n.relay.Status()
	if len(st.LinkEnds) != 1 || st.LinkEnds[0].Reason != "extension_restarted" || !st.LinkEnds[0].Approximate {
		t.Fatalf("expected extension_restarted loaded from callbackStore, got %+v", st.LinkEnds)
	}
}
