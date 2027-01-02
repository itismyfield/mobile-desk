package main

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"example.org/mobile-desk/route/mux"
	"example.org/mobile-desk/route/proxy"
	"example.org/mobile-desk/route/taildrop"
	"tailscale.com/control/controlclient"
	_ "tailscale.com/feature/condregister/portmapper"
	upstream "tailscale.com/feature/taildrop"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnauth"
	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/net/dns"
	"tailscale.com/net/netmon"
	"tailscale.com/net/tsdial"
	"tailscale.com/tsd"
	"tailscale.com/types/logger"
	"tailscale.com/types/logid"
	"tailscale.com/types/netmap"
	"tailscale.com/wgengine"
	"tailscale.com/wgengine/netstack"
	"tailscale.com/wgengine/router"
)

type callbackStore struct {
	mu    sync.Mutex
	read  func(key string) ([]byte, error)
	write func(key string, data []byte) error
}

func (s *callbackStore) String() string { return "callbackStore" }

func (s *callbackStore) ReadState(id ipn.StateKey) ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.read(string(id))
}

func (s *callbackStore) WriteState(id ipn.StateKey, bs []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.write(string(id), bs)
}

type networkConfig struct {
	Addresses []netip.Addr   `json:"addresses"`
	Routes    []netip.Prefix `json:"routes"`
	Servers   []netip.Addr   `json:"servers"`
	Search    []string       `json:"searchDomains"`
	Match     []string       `json:"matchDomains"`
}

func configuration(r *router.Config, d *dns.OSConfig) networkConfig {
	cfg := networkConfig{[]netip.Addr{}, []netip.Prefix{}, []netip.Addr{}, []string{}, []string{}}
	if r != nil {
		for _, a := range r.LocalAddrs {
			cfg.Addresses = append(cfg.Addresses, a.Addr())
		}
		for _, p := range r.Routes {
			if p.IsValid() && p.Bits() > 0 {
				cfg.Routes = append(cfg.Routes, p.Masked())
			}
		}
	}
	if d != nil {
		cfg.Servers = append(cfg.Servers, d.Nameservers...)
		for _, s := range d.SearchDomains {
			cfg.Search = append(cfg.Search, s.WithoutTrailingDot())
		}
		for _, m := range d.MatchDomains {
			cfg.Match = append(cfg.Match, m.WithoutTrailingDot())
		}
	}
	return cfg
}

const (
	proxyPeersStateKey       ipn.StateKey = "proxy.peers.v1"
	proxyLinkHistoryStateKey ipn.StateKey = "proxy.link_history.v1"
	taildropEnabledStateKey  ipn.StateKey = "taildrop.enabled.v1"
)

type TailscalePeer struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	DNSName string `json:"dnsName,omitempty"`
	IP      string `json:"ip"`
	OS      string `json:"os"`
	Online  bool   `json:"online"`
}

type backendState struct {
	State        string          `json:"state"`
	BrowseURL    string          `json:"browseURL"`
	TailscaleIPs []netip.Addr    `json:"tailscaleIPs"`
	Peers        int             `json:"peers"`
	PeerList     []TailscalePeer `json:"peerList"`
	SelfName     string          `json:"selfName"`
}

func extractPeers(nm *netmap.NetworkMap) []TailscalePeer {
	peers := []TailscalePeer{}
	if nm == nil {
		return peers
	}
	var selfID int64
	hasSelf := nm.SelfNode.Valid()
	if hasSelf {
		selfID = int64(nm.SelfNode.ID())
	}
	for _, p := range nm.Peers {
		if !p.Valid() {
			continue
		}
		if hasSelf && int64(p.ID()) == selfID {
			continue
		}
		var firstV4, firstAny netip.Addr
		for _, prefix := range p.Addresses().All() {
			addr := prefix.Addr().Unmap()
			if !addr.IsValid() {
				continue
			}
			if !firstAny.IsValid() {
				firstAny = addr
			}
			if addr.Is4() && !firstV4.IsValid() {
				firstV4 = addr
				break
			}
		}
		chosen := firstV4
		if !chosen.IsValid() {
			chosen = firstAny
		}
		if !chosen.IsValid() {
			continue
		}
		ipStr := chosen.String()
		id := strings.TrimSpace(string(p.StableID()))
		if id == "" {
			id = fmt.Sprintf("%d", p.ID())
		}
		dnsName := strings.TrimSuffix(strings.TrimSpace(p.Name()), ".")
		var name, osName string
		if hi := p.Hostinfo(); hi.Valid() {
			name = strings.TrimSpace(hi.Hostname())
			osName = strings.TrimSpace(hi.OS())
		}
		if name == "" && dnsName != "" {
			first, _, _ := strings.Cut(dnsName, ".")
			name = strings.TrimSpace(first)
		}
		if name == "" {
			name = strings.TrimSpace(p.ComputedName())
		}
		if name == "" {
			name = ipStr
		}
		peers = append(peers, TailscalePeer{
			ID:      id,
			Name:    name,
			DNSName: dnsName,
			IP:      ipStr,
			OS:      osName,
			Online:  p.Online().GetOr(false),
		})
	}
	slices.SortFunc(peers, func(a, b TailscalePeer) int {
		if a.Online != b.Online {
			if a.Online {
				return -1
			}
			return 1
		}
		if c := cmp.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name)); c != 0 {
			return c
		}
		if c := cmp.Compare(a.IP, b.IP); c != 0 {
			return c
		}
		return cmp.Compare(a.ID, b.ID)
	})
	return peers
}

type node struct {
	dev         *mux.Device
	sys         *tsd.System
	mon         *netmon.Monitor
	dial        *tsdial.Dialer
	engine      wgengine.Engine
	stack       *netstack.Impl
	backend     *ipnlocal.LocalBackend
	localDialer *proxy.LocalDialer
	relay       *proxy.Relay
	files       *taildrop.Store
	closing     atomic.Bool
	hostname    string
	stateMu     sync.Mutex
	last        backendState
	report      func(backendState)
}

func newNode(dev *mux.Device, store ipn.StateStore, apply func(networkConfig)) (_ *node, err error) {
	sys := tsd.NewSystem()
	n := &node{dev: dev, sys: sys, last: backendState{TailscaleIPs: []netip.Addr{}, PeerList: []TailscalePeer{}}}
	defer func() {
		if err != nil {
			n.shutdown()
		}
	}()
	logf := logger.Discard
	n.mon, err = netmon.New(sys.Bus.Get(), logf)
	if err != nil {
		n.mon = netmon.NewStatic()
	}
	n.dial = tsdial.NewDialer(n.mon)
	n.dial.Logf = logf
	r := &router.CallbackRouter{SplitDNS: true, InitialMTU: 1280, SetBoth: func(rc *router.Config, dc *dns.OSConfig) error {
		if !n.closing.Load() {
			apply(configuration(rc, dc))
		}
		return nil
	}}
	n.engine, err = wgengine.NewUserspaceEngine(logf, wgengine.Config{
		Tun: dev, Router: r, DNS: r, NetMon: n.mon, Dialer: n.dial, SetSubsystem: sys.Set,
		ControlKnobs: sys.ControlKnobs(), HealthTracker: sys.HealthTracker.Get(),
		EventBus: sys.Bus.Get(), Metrics: sys.UserMetricsRegistry(),
	})
	if err != nil {
		return nil, err
	}
	sys.Set(n.engine)
	sys.Set(store)
	sys.HealthTracker.Get().SetMetricsRegistry(sys.UserMetricsRegistry())
	n.stack, err = netstack.Create(logf, sys.Tun.Get(), n.engine, sys.MagicSock.Get(), n.dial, sys.DNSManager.Get(), sys.ProxyMapper())
	if err != nil {
		return nil, err
	}
	n.stack.CheckLocalTransportEndpoints = true
	n.stack.SetMetricsRegistry(sys.UserMetricsRegistry())
	sys.Set(n.stack)
	sys.Tun.Get().Start()
	n.backend, err = ipnlocal.NewLocalBackend(logf, logid.PublicID{}, sys, controlclient.LoginDefault)
	if err != nil {
		return nil, err
	}
	if err = n.stack.Start(n.backend); err != nil {
		return nil, err
	}
	n.localDialer, err = proxy.NewLocalDialer(dev.WriteLocal)
	if err != nil {
		return nil, err
	}
	n.relay = proxy.NewRelay(n.localDialer.DialContext, nil)
	if store != nil {
		n.relay.SetPeerStore(
			func() ([]byte, error) {
				data, readErr := store.ReadState(proxyPeersStateKey)
				if errors.Is(readErr, ipn.ErrStateNotExist) {
					return nil, nil
				}
				return data, readErr
			},
			func(data []byte) error {
				return store.WriteState(proxyPeersStateKey, data)
			},
		)
		n.relay.SetHistoryStore(
			func() ([]byte, error) {
				data, readErr := store.ReadState(proxyLinkHistoryStateKey)
				if errors.Is(readErr, ipn.ErrStateNotExist) {
					return nil, nil
				}
				return data, readErr
			},
			func(data []byte) error {
				return store.WriteState(proxyLinkHistoryStateKey, data)
			},
		)
	}
	if ln6, err6 := n.stack.ListenTCP("tcp6", fmt.Sprintf("[::]:%d", proxy.DefaultListenPort)); err6 == nil {
		go func() { _ = n.relay.Serve(ln6) }()
	} else if ln4, err4 := n.stack.ListenTCP("tcp4", fmt.Sprintf("0.0.0.0:%d", proxy.DefaultListenPort)); err4 == nil {
		go func() { _ = n.relay.Serve(ln4) }()
	} else {
		n.relay.SetListenError(fmt.Sprintf("tcp6:%d: %v; tcp4:%d: %v", proxy.DefaultListenPort, err6, proxy.DefaultListenPort, err4))
	}
	localListener, err := n.localDialer.Listen(proxy.DefaultListenPort)
	if err != nil {
		return nil, err
	}
	go func() { _ = n.relay.ServeLocal(localListener) }()
	return n, nil
}

func (n *node) enableTaildrop(dir string, received func(taildrop.File)) error {
	extension, ok := ipnlocal.GetExt[*upstream.Extension](n.backend)
	if !ok {
		return errors.New("taildrop unavailable")
	}
	setting, err := n.sys.StateStore.Get().ReadState(taildropEnabledStateKey)
	if err != nil && !errors.Is(err, ipn.ErrStateNotExist) {
		return err
	}
	files, err := taildrop.Open(dir, string(setting) != "0", n.peerName, received)
	if err != nil {
		return err
	}
	extension.SetFileOps(files)
	n.files = files
	return nil
}

func (n *node) setTaildropEnabled(enabled bool) error {
	setting := "0"
	if enabled {
		setting = "1"
	}
	if err := n.sys.StateStore.Get().WriteState(taildropEnabledStateKey, []byte(setting)); err != nil {
		return err
	}
	n.files.SetEnabled(enabled)
	return nil
}

func (n *node) peerName(id string) string {
	for _, peer := range extractPeers(n.backend.NetMapWithPeers()) {
		if peer.ID == id {
			return peer.Name
		}
	}
	return ""
}

func (n *node) defaultPrefs() *ipn.Prefs {
	prefs := ipn.NewPrefs()
	prefs.Hostname = n.hostname
	prefs.WantRunning = true
	prefs.ControlURL = ipn.DefaultControlURL
	prefs.CorpDNS = true
	prefs.RouteAll = false
	return prefs
}

func (n *node) applyNetMap(next *backendState, nm *netmap.NetworkMap) {
	if nm != nil {
		next.TailscaleIPs = []netip.Addr{}
		for _, p := range nm.GetAddresses().All() {
			next.TailscaleIPs = append(next.TailscaleIPs, p.Addr())
		}
		next.Peers = len(nm.Peers)
		next.PeerList = extractPeers(nm)
		if nm.SelfNode.Valid() {
			name := strings.TrimSuffix(nm.SelfNode.Name(), ".")
			if name == "" {
				name = nm.SelfNode.ComputedName()
			}
			next.SelfName = name
		} else {
			next.SelfName = ""
		}
	} else {
		next.TailscaleIPs = []netip.Addr{}
		next.Peers = 0
		next.PeerList = []TailscalePeer{}
		next.SelfName = ""
	}
}

func (n *node) snapshot() backendState {
	n.stateMu.Lock()
	next := n.last
	n.stateMu.Unlock()
	if n.backend != nil {
		if next.State == "" {
			next.State = n.backend.State().String()
		}
		n.applyNetMap(&next, n.backend.NetMapWithPeers())
	} else {
		if next.TailscaleIPs == nil {
			next.TailscaleIPs = []netip.Addr{}
		}
		if next.PeerList == nil {
			next.PeerList = []TailscalePeer{}
		}
	}
	return next
}

func (n *node) emitState(next backendState) {
	if next.TailscaleIPs == nil {
		next.TailscaleIPs = []netip.Addr{}
	}
	if next.PeerList == nil {
		next.PeerList = []TailscalePeer{}
	}
	n.stateMu.Lock()
	changed := next.State != n.last.State ||
		next.BrowseURL != n.last.BrowseURL ||
		next.Peers != n.last.Peers ||
		next.SelfName != n.last.SelfName ||
		!slices.Equal(next.TailscaleIPs, n.last.TailscaleIPs) ||
		!slices.Equal(next.PeerList, n.last.PeerList)
	if changed {
		n.last = next
	}
	report := n.report
	n.stateMu.Unlock()
	if changed && report != nil && !n.closing.Load() {
		report(next)
	}
}

func (n *node) start(hostname string, report func(backendState)) error {
	b := n.backend
	n.hostname = hostname
	n.stateMu.Lock()
	n.report = report
	n.last = backendState{TailscaleIPs: []netip.Addr{}, PeerList: []TailscalePeer{}}
	n.stateMu.Unlock()
	b.SetNotifyCallback(func(note ipn.Notify) {
		if n.closing.Load() {
			return
		}
		if note.State == nil && note.BrowseToURL == nil && note.LoginFinished == nil && note.SelfChange == nil && note.Engine == nil &&
			len(note.PeersChanged) == 0 && len(note.PeersRemoved) == 0 && len(note.PeerChangedPatch) == 0 {
			return
		}
		n.stateMu.Lock()
		next := n.last
		n.stateMu.Unlock()
		if note.State != nil {
			next.State = note.State.String()
		}
		if note.BrowseToURL != nil {
			next.BrowseURL = *note.BrowseToURL
		}
		if note.LoginFinished != nil || next.State == "Running" || next.State == "Stopped" {
			next.BrowseURL = ""
		}
		n.applyNetMap(&next, b.NetMapWithPeers())
		n.emitState(next)
	})
	return b.Start(ipn.Options{UpdatePrefs: n.defaultPrefs()})
}

func (n *node) startLogin() error {
	if n.closing.Load() {
		return errors.New("closing")
	}
	prefs := n.backend.Prefs()
	if !prefs.WantRunning() || prefs.LoggedOut() || prefs.Hostname() != n.hostname {
		if err := n.backend.Start(ipn.Options{UpdatePrefs: n.defaultPrefs()}); err != nil {
			return err
		}
	}
	return n.backend.StartLoginInteractive(context.Background())
}

func (n *node) issueLocalAttach() (proxy.LocalAttachCredential, error) {
	if n.relay == nil {
		return proxy.LocalAttachCredential{}, proxy.ErrNotConfigured
	}
	return n.relay.IssueLocalAttach()
}

type logoutResult int

const (
	logoutServerConfirmed logoutResult = 0
	logoutLocalOnly       logoutResult = 1
	logoutFailed          logoutResult = 2
)

func (n *node) logout() logoutResult {
	if n.closing.Load() {
		return logoutFailed
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	err := n.backend.Logout(ctx, ipnauth.Self)
	result := logoutServerConfirmed
	if err != nil {
		if id := n.backend.CurrentProfile().ID(); id != "" {
			if delErr := n.backend.DeleteProfile(id); delErr == nil {
				result = logoutLocalOnly
			} else {
				result = logoutFailed
			}
		} else if !n.backend.Prefs().Persist().Valid() {
			result = logoutLocalOnly
		} else {
			result = logoutFailed
		}
	}
	if result != logoutFailed {
		n.emitState(backendState{
			State:        n.backend.State().String(),
			TailscaleIPs: []netip.Addr{},
			PeerList:     []TailscalePeer{},
		})
	}
	return result
}

func (n *node) shutdown() {
	n.shutdownWithReason("")
}

func (n *node) shutdownWithReason(reason string) {
	n.closing.Store(true)
	if n.relay != nil {
		n.relay.CloseWithReason(reason)
	}
	if n.localDialer != nil {
		n.localDialer.Close()
	}
	if n.stack != nil {
		n.stack.Close()
	}
	if n.backend != nil {
		n.backend.Shutdown()
	} else if n.engine != nil {
		n.engine.Close()
	}
	if n.files != nil {
		n.files.Close()
	}
	n.dev.Close()
	n.mon.Close()
	n.dial.Close()
	n.sys.Bus.Get().Close()
}
