package proxy

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http/httputil"
	"net/netip"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unicode"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
)

const (
	DefaultListenPort          uint16 = 49202
	DefaultClaimTTL                   = 10 * time.Minute
	handshakeReadLimit                = 4096
	notifyMaxBodyBytes                = 8192
	notifyDedupCapacity               = 64
	notifyDeliveryTimeout             = 10 * time.Second
	macSendQueueCapacity              = 32
	handshakeTimeout                  = 5 * time.Second
	innerDialTimeout                  = 8 * time.Second
	attachInnerDialTimeout            = 5 * time.Second
	macSendBackpressureTimeout        = 35 * time.Second
	attachStaleAfter                  = 30 * time.Second
	maxLinkEndHistory                 = 10
	OwnerApp                          = "app"
	OwnerMac                          = "mac"

	LinkEndReasonVPNStopped           = "vpn_stopped"
	LinkEndReasonExtensionRestarted   = "extension_restarted"
	LinkEndReasonPeerClosed           = "peer_closed"
	LinkEndReasonConfigurationCleared = "configuration_cleared"
	LinkEndReasonError                = "error"

	LinkEndDetailTimeout  = "timeout"
	LinkEndDetailProtocol = "protocol"
	LinkEndDetailWrite    = "write"
	LinkEndDetailOther    = "other"
)

type LinkEndRecord struct {
	Reason       string `json:"reason"`
	Detail       string `json:"detail,omitempty"`
	OpenedAt     int64  `json:"opened_at"`
	EndedAt      int64  `json:"ended_at"`
	LifetimeSecs uint64 `json:"lifetime_secs"`
	Approximate  bool   `json:"approximate,omitempty"`
}

type persistedLinkHistory struct {
	OpenSince int64           `json:"open_since,omitempty"`
	LinkEnds  []LinkEndRecord `json:"link_ends,omitempty"`
}

var (
	zeroTime            time.Time
	ErrNotConfigured    = errors.New("proxy not configured")
	ErrInnerUnavailable = errors.New("inner tunnel unavailable")
	errConfigChanged    = errors.New("proxy configuration changed")
)

type Status struct {
	InnerConnected   bool             `json:"inner_connected"`
	InnerUptimeSecs  uint64           `json:"inner_uptime_secs"`
	ReconnectCount   uint64           `json:"reconnect_count"`
	ClientAttached   bool             `json:"client_attached"`
	ControlPaused    bool             `json:"control_paused"`
	AttachedPeerIP   string           `json:"attached_peer_ip,omitempty"`
	AttachedOwner    string           `json:"attached_owner,omitempty"`
	Turn             *TurnHolder      `json:"turn,omitempty"`
	Waiting          int              `json:"waiting,omitempty"`
	Configured       bool             `json:"configured"`
	ListenPort       uint16           `json:"listen_port"`
	ListenError      string           `json:"listen_error,omitempty"`
	Footprint        uint64           `json:"footprint"`
	PeakFootprint    uint64           `json:"peak_footprint"`
	AuthorizedMacIPs []string         `json:"authorized_mac_ips"`
	PendingClaimIPs  map[string]int64 `json:"pending_claim_ips"`
	LinkEnds         []LinkEndRecord  `json:"link_ends"`
}

type claimEntry struct {
	token     []byte
	expiresAt time.Time
}

type persistedClaim struct {
	Token     string `json:"token"`
	ExpiresAt int64  `json:"expires_at"`
}

type persistedPeers struct {
	PeerTokens    map[string]string         `json:"peer_tokens,omitempty"`
	PendingClaims map[string]persistedClaim `json:"pending_claims,omitempty"`
	ControlPaused bool                      `json:"control_paused,omitempty"`
}

type claimResponse struct {
	Token          string `json:"token"`
	InnerConnected bool   `json:"inner_connected"`
	ListenPort     uint16 `json:"listen_port"`
}

type AttachHeader struct {
	ClientAddress string `json:"client_address"`
	ServerAddress string `json:"server_address"`
	MTU           uint16 `json:"mtu"`
	ServerRSDPort uint16 `json:"server_rsd_port"`
	Footprint     uint64 `json:"footprint"`
	PeakFootprint uint64 `json:"peak_footprint"`
}

type LocalAttachCredential struct {
	Port  uint16 `json:"port"`
	Token string `json:"token"`
}

func (LocalAttachCredential) String() string   { return "LocalAttachCredential(redacted)" }
func (LocalAttachCredential) GoString() string { return "LocalAttachCredential(redacted)" }

type attachErrorResponse struct {
	Error  string      `json:"error"`
	Owner  string      `json:"owner,omitempty"`
	Holder *TurnHolder `json:"holder,omitempty"`
	Ahead  int         `json:"ahead,omitempty"`
}

type DialInnerFunc func(ctx context.Context, port uint16) (net.Conn, error)
type MemoryStatsFunc func() (uint64, uint64)
type NotifyHandlerFunc func(req NotifyRequest) error

type NotifyOption struct {
	Ordinal uint32 `json:"ordinal"`
	Label   string `json:"label"`
}

type NotifyRequest struct {
	ID        string         `json:"id"`
	Kind      string         `json:"kind"`
	AgentID   string         `json:"agent_id"`
	ChannelID string         `json:"channel_id"`
	Title     string         `json:"title"`
	Body      string         `json:"body"`
	Options   []NotifyOption `json:"options,omitempty"`
}

type notifySuccessResponse struct {
	OK            bool   `json:"ok"`
	Delivered     bool   `json:"delivered"`
	Footprint     uint64 `json:"footprint"`
	PeakFootprint uint64 `json:"peak_footprint"`
}

type notifyErrorResponse struct {
	OK            bool   `json:"ok"`
	Error         string `json:"error"`
	Footprint     uint64 `json:"footprint"`
	PeakFootprint uint64 `json:"peak_footprint"`
}

type notifyDedupRing struct {
	entries [notifyDedupCapacity]string
	next    int
	set     map[string]struct{}
}

func (d *notifyDedupRing) has(id string) bool {
	if d.set == nil {
		return false
	}
	_, ok := d.set[id]
	return ok
}

func (d *notifyDedupRing) add(id string) {
	if id == "" {
		return
	}
	if d.set == nil {
		d.set = make(map[string]struct{}, notifyDedupCapacity)
	}
	if _, exists := d.set[id]; exists {
		return
	}
	if old := d.entries[d.next]; old != "" {
		delete(d.set, old)
	}
	d.entries[d.next] = id
	d.set[id] = struct{}{}
	d.next = (d.next + 1) % notifyDedupCapacity
}

func (d *notifyDedupRing) reset() {
	clear(d.entries[:])
	d.next = 0
	d.set = nil
}

type innerSession struct {
	id        uint64
	tls       *TLSPSKConn
	info      TunnelInfo
	opened    time.Time
	writeMu   sync.Mutex
	closed    chan struct{}
	once      sync.Once
	endMu     sync.Mutex
	endSet    bool
	endReason string
	endDetail string
	recorded  bool
}

func (s *innerSession) close() {
	s.once.Do(func() {
		close(s.closed)
		_ = s.tls.Close()
	})
}

func (s *innerSession) closeWithReason(reason, detail string) {
	s.endMu.Lock()
	if !s.endSet {
		s.endSet = true
		s.endReason = reason
		s.endDetail = detail
	}
	s.endMu.Unlock()
	s.close()
}

func (s *innerSession) takeEndRecord(fallbackReason, fallbackDetail string) (string, string, bool) {
	s.endMu.Lock()
	defer s.endMu.Unlock()
	if s.recorded {
		return "", "", false
	}
	if !s.endSet {
		s.endSet = true
		s.endReason = fallbackReason
		s.endDetail = fallbackDetail
	}
	s.recorded = true
	return s.endReason, s.endDetail, true
}

func (s *innerSession) writePacket(pkt []byte) error {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	return s.tls.WriteIPv6Packet(pkt)
}

type attachClient struct {
	conn     net.Conn
	owner    string
	lastSeen atomic.Int64
	sendCh   chan []byte
	done     chan struct{}
	once     sync.Once
}

func (c *attachClient) close() {
	c.once.Do(func() {
		close(c.done)
		_ = c.conn.Close()
	})
}

type Relay struct {
	dialInner              DialInnerFunc
	listenPort             uint16
	now                    func() time.Time
	handshakeTimeout       time.Duration
	attachInnerDialTimeout time.Duration
	reopenDelay            time.Duration

	mu               sync.Mutex
	goalMu           sync.Mutex
	persistMu        sync.Mutex
	historyPersistMu sync.Mutex
	savePeers        func([]byte) error
	saveHistory      func([]byte) error
	memStats         MemoryStatsFunc
	notifyHandler    NotifyHandlerFunc
	goalHandler      GoalHandlerFunc
	activeGoal       string
	goalOwnerIP      netip.Addr
	goalSeq          uint64
	goalPresented    bool
	callActive       bool
	activityTokens   ActivityPushTokens
	endedActivity    string
	notifyDedup      notifyDedupRing
	notifyInflight   map[string]struct{}
	trust            *Trust
	configGen        uint64
	controlPaused    bool
	candidatePorts   []uint16
	peerTokens       map[netip.Addr][]byte
	localToken       []byte
	pendingClaims    map[netip.Addr]claimEntry
	innerEligible    bool
	listenError      string
	inner            *innerSession
	attached         *attachClient
	turn             *controlTurn
	parked           *controlTurn
	waiting          []turnWaiter
	stoppedTurns     []string
	turnTimer        *time.Timer
	displayTurn      string
	nextInnerID      uint64
	hadInnerOnce     bool
	reconnectCount   uint64
	linkEnds         []LinkEndRecord
	closing          bool
	listeners        []net.Listener
	openMu           sync.Mutex
	wifiReopenBusy   atomic.Bool
}

func NewRelay(dialInner DialInnerFunc, memStats MemoryStatsFunc) *Relay {
	return &Relay{
		dialInner:              dialInner,
		listenPort:             DefaultListenPort,
		now:                    time.Now,
		handshakeTimeout:       handshakeTimeout,
		attachInnerDialTimeout: attachInnerDialTimeout,
		reopenDelay:            1500 * time.Millisecond,
		memStats:               memStats,
		candidatePorts:         []uint16{49152},
		peerTokens:             make(map[netip.Addr][]byte),
		pendingClaims:          make(map[netip.Addr]claimEntry),
	}
}

func sanitizeStopDetail(detail string) string {
	switch strings.TrimSpace(detail) {
	case "user", "other_vpn", "app_update", "configuration", "no_network", "other":
		return strings.TrimSpace(detail)
	case "":
		return ""
	default:
		return "other"
	}
}

func sanitizeLinkEndReason(reason, detail string) (string, string, bool) {
	switch reason {
	case LinkEndReasonVPNStopped:
		return reason, sanitizeStopDetail(detail), true
	case LinkEndReasonExtensionRestarted, LinkEndReasonPeerClosed, LinkEndReasonConfigurationCleared:
		return reason, "", true
	case LinkEndReasonError:
		switch detail {
		case LinkEndDetailTimeout, LinkEndDetailProtocol, LinkEndDetailWrite, LinkEndDetailOther:
			return reason, detail, true
		default:
			return reason, LinkEndDetailOther, true
		}
	default:
		return "", "", false
	}
}

func isTimeoutErr(err error) bool {
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, os.ErrDeadlineExceeded) {
		return true
	}
	var netErr net.Error
	return errors.As(err, &netErr) && netErr.Timeout()
}

func isPeerCloseErr(err error) bool {
	return errors.Is(err, io.EOF) ||
		errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.ECONNABORTED) ||
		errors.Is(err, syscall.EPIPE)
}

func classifyInnerReadError(err error) (string, string) {
	if isPeerCloseErr(err) {
		return LinkEndReasonPeerClosed, ""
	}
	if isTimeoutErr(err) {
		return LinkEndReasonError, LinkEndDetailTimeout
	}
	if errors.Is(err, ErrProtocol) {
		return LinkEndReasonError, LinkEndDetailProtocol
	}
	return LinkEndReasonError, LinkEndDetailOther
}

func classifyInnerWriteError(err error) (string, string) {
	if isTimeoutErr(err) {
		return LinkEndReasonError, LinkEndDetailTimeout
	}
	if errors.Is(err, ErrProtocol) {
		return LinkEndReasonError, LinkEndDetailProtocol
	}
	return LinkEndReasonError, LinkEndDetailWrite
}

func (r *Relay) prependLinkEndLocked(rec LinkEndRecord) {
	next := make([]LinkEndRecord, 0, min(len(r.linkEnds)+1, maxLinkEndHistory))
	next = append(next, rec)
	for i := 0; i < len(r.linkEnds) && len(next) < maxLinkEndHistory; i++ {
		next = append(next, r.linkEnds[i])
	}
	r.linkEnds = next
}

func (r *Relay) recordSessionEndLocked(sess *innerSession, fallbackReason, fallbackDetail string) bool {
	if sess == nil {
		return false
	}
	reason, detail, ok := sess.takeEndRecord(fallbackReason, fallbackDetail)
	if !ok {
		return false
	}
	now := r.now()
	openedAt := sess.opened.Unix()
	endedAt := now.Unix()
	var lifetime uint64
	if d := now.Sub(sess.opened); d > 0 {
		lifetime = uint64(d / time.Second)
	}
	r.prependLinkEndLocked(LinkEndRecord{
		Reason:       reason,
		Detail:       detail,
		OpenedAt:     openedAt,
		EndedAt:      endedAt,
		LifetimeSecs: lifetime,
	})
	return true
}

func (r *Relay) saveHistorySnapshot() {
	r.historyPersistMu.Lock()
	defer r.historyPersistMu.Unlock()
	r.mu.Lock()
	saveFn := r.saveHistory
	if saveFn == nil {
		r.mu.Unlock()
		return
	}
	var openSince int64
	if r.inner != nil {
		openSince = r.inner.opened.Unix()
	}
	state := persistedLinkHistory{
		OpenSince: openSince,
		LinkEnds:  append([]LinkEndRecord(nil), r.linkEnds...),
	}
	r.mu.Unlock()
	data, err := json.Marshal(state)
	if err != nil {
		return
	}
	_ = saveFn(data)
}

func (r *Relay) SetHistoryStore(load func() ([]byte, error), save func([]byte) error) {
	r.historyPersistMu.Lock()
	defer r.historyPersistMu.Unlock()
	r.mu.Lock()
	r.saveHistory = save
	r.mu.Unlock()
	if load == nil {
		return
	}
	raw, err := load()
	if err != nil || len(raw) == 0 {
		return
	}
	var state persistedLinkHistory
	if err := json.Unmarshal(raw, &state); err != nil {
		return
	}
	now := r.now()
	loaded := make([]LinkEndRecord, 0, maxLinkEndHistory)
	for _, rec := range state.LinkEnds {
		if len(loaded) >= maxLinkEndHistory {
			break
		}
		reason, detail, ok := sanitizeLinkEndReason(rec.Reason, rec.Detail)
		if !ok {
			continue
		}
		loaded = append(loaded, LinkEndRecord{
			Reason:       reason,
			Detail:       detail,
			OpenedAt:     rec.OpenedAt,
			EndedAt:      rec.EndedAt,
			LifetimeSecs: rec.LifetimeSecs,
			Approximate:  rec.Approximate,
		})
	}

	needSave := false
	r.mu.Lock()
	r.linkEnds = loaded
	if state.OpenSince > 0 {
		endedAt := now.Unix()
		var lifetime uint64
		if endedAt > state.OpenSince {
			lifetime = uint64(endedAt - state.OpenSince)
		}
		r.prependLinkEndLocked(LinkEndRecord{
			Reason:       LinkEndReasonExtensionRestarted,
			OpenedAt:     state.OpenSince,
			EndedAt:      endedAt,
			LifetimeSecs: lifetime,
			Approximate:  true,
		})
		needSave = true
	}
	var openSince int64
	if r.inner != nil {
		openSince = r.inner.opened.Unix()
	}
	snapshot := persistedLinkHistory{
		OpenSince: openSince,
		LinkEnds:  append([]LinkEndRecord(nil), r.linkEnds...),
	}
	saveFn := r.saveHistory
	r.mu.Unlock()

	if needSave && saveFn != nil {
		if data, err := json.Marshal(snapshot); err == nil {
			_ = saveFn(data)
		}
	}
}

func (r *Relay) SetPeerStore(load func() ([]byte, error), save func([]byte) error) {
	r.persistMu.Lock()
	defer r.persistMu.Unlock()
	r.mu.Lock()
	r.savePeers = save
	r.mu.Unlock()
	if load == nil {
		return
	}
	raw, err := load()
	if err != nil || len(raw) == 0 {
		return
	}
	defer clear(raw)
	var state persistedPeers
	if err := json.Unmarshal(raw, &state); err != nil {
		return
	}
	now := r.now()
	r.mu.Lock()
	r.controlPaused = state.ControlPaused
	for ipStr, tok := range state.PeerTokens {
		addr, err := netip.ParseAddr(strings.TrimSpace(ipStr))
		if err != nil || !isValidToken(tok) {
			continue
		}
		r.peerTokens[addr.Unmap()] = []byte(tok)
	}
	for ipStr, entry := range state.PendingClaims {
		addr, err := netip.ParseAddr(strings.TrimSpace(ipStr))
		if err != nil || !isValidToken(entry.Token) {
			continue
		}
		exp := time.Unix(entry.ExpiresAt, 0)
		if now.After(exp) {
			continue
		}
		r.pendingClaims[addr.Unmap()] = claimEntry{
			token:     []byte(entry.Token),
			expiresAt: exp,
		}
	}
	r.mu.Unlock()
}

func isValidToken(token string) bool {
	return len(token) > 0 && len(token) <= 1024 && !strings.ContainsAny(token, "\r\n")
}

func generateRandomHexToken() ([]byte, error) {
	raw := make([]byte, 32)
	defer clear(raw)
	if _, err := io.ReadFull(rand.Reader, raw); err != nil {
		return nil, err
	}
	out := make([]byte, hex.EncodedLen(len(raw)))
	hex.Encode(out, raw)
	return out, nil
}

func (r *Relay) pruneExpiredClaimsLocked(now time.Time) bool {
	pruned := false
	for ip, entry := range r.pendingClaims {
		if now.After(entry.expiresAt) {
			clear(entry.token)
			delete(r.pendingClaims, ip)
			pruned = true
		}
	}
	return pruned
}

func (r *Relay) marshalPeersLocked() ([]byte, error) {
	if len(r.peerTokens) == 0 && len(r.pendingClaims) == 0 && !r.controlPaused {
		return nil, nil
	}
	state := persistedPeers{ControlPaused: r.controlPaused}
	if len(r.peerTokens) > 0 {
		state.PeerTokens = make(map[string]string, len(r.peerTokens))
		for ip, tok := range r.peerTokens {
			state.PeerTokens[ip.String()] = string(tok)
		}
	}
	if len(r.pendingClaims) > 0 {
		state.PendingClaims = make(map[string]persistedClaim, len(r.pendingClaims))
		for ip, entry := range r.pendingClaims {
			state.PendingClaims[ip.String()] = persistedClaim{
				Token:     string(entry.token),
				ExpiresAt: entry.expiresAt.Unix(),
			}
		}
	}
	return json.Marshal(state)
}

func (r *Relay) AuthorizeMacPeer(peerIP string, ttl time.Duration) (int64, error) {
	addr, err := netip.ParseAddr(strings.TrimSpace(peerIP))
	if err != nil {
		return 0, errors.New("invalid peer IP")
	}
	ip := addr.Unmap()
	if ttl <= 0 {
		ttl = DefaultClaimTTL
	}
	tokenBytes, err := generateRandomHexToken()
	if err != nil {
		return 0, err
	}

	r.persistMu.Lock()
	defer r.persistMu.Unlock()

	r.mu.Lock()
	if r.closing {
		r.mu.Unlock()
		clear(tokenBytes)
		return 0, net.ErrClosed
	}
	now := r.now()
	r.pruneExpiredClaimsLocked(now)
	expiresAt := now.Add(ttl)
	prevClaim, hadPrev := r.pendingClaims[ip]
	r.pendingClaims[ip] = claimEntry{
		token:     tokenBytes,
		expiresAt: expiresAt,
	}
	saveFn := r.savePeers
	snapshot, marshalErr := r.marshalPeersLocked()
	r.mu.Unlock()

	if marshalErr != nil {
		r.mu.Lock()
		if hadPrev {
			r.pendingClaims[ip] = prevClaim
		} else {
			delete(r.pendingClaims, ip)
		}
		r.mu.Unlock()
		clear(tokenBytes)
		return 0, marshalErr
	}
	if saveFn != nil {
		saveErr := saveFn(snapshot)
		clear(snapshot)
		if saveErr != nil {
			r.mu.Lock()
			if hadPrev {
				r.pendingClaims[ip] = prevClaim
			} else {
				delete(r.pendingClaims, ip)
			}
			r.mu.Unlock()
			clear(tokenBytes)
			return 0, saveErr
		}
	} else {
		clear(snapshot)
	}
	if hadPrev {
		clear(prevClaim.token)
	}
	return expiresAt.Unix(), nil
}

func (r *Relay) RevokeMacPeer(peerIP string) error {
	addr, err := netip.ParseAddr(strings.TrimSpace(peerIP))
	if err != nil {
		return errors.New("invalid peer IP")
	}
	ip := addr.Unmap()

	r.persistMu.Lock()
	r.mu.Lock()
	if r.closing {
		r.mu.Unlock()
		r.persistMu.Unlock()
		return net.ErrClosed
	}
	if tok, ok := r.peerTokens[ip]; ok {
		clear(tok)
		delete(r.peerTokens, ip)
	}
	if entry, ok := r.pendingClaims[ip]; ok {
		clear(entry.token)
		delete(r.pendingClaims, ip)
	}
	fromPeer := func(t *turnRequest) bool { return t.owner == OwnerMac && t.remoteIP == ip }
	var clearSeq uint64
	clearGoal := false
	held := r.turn != nil && fromPeer(&r.turn.turnRequest)
	evicted := r.dropTurnsLocked(fromPeer)
	if held {
		clearSeq, clearGoal = r.clearGoalLocked()
	}
	saveFn := r.savePeers
	snapshot, marshalErr := r.marshalPeersLocked()
	r.mu.Unlock()

	var saveErr error
	if marshalErr == nil && saveFn != nil {
		saveErr = saveFn(snapshot)
	}
	clear(snapshot)
	r.persistMu.Unlock()

	if evicted != nil {
		evicted.close()
	}
	if clearGoal {
		go r.dispatchGoalClear(clearSeq)
	}
	if marshalErr != nil {
		return marshalErr
	}
	return saveErr
}

func (r *Relay) claimPeer(addr net.Addr) (string, bool, uint16, bool) {
	ip, ok := extractRemoteAddr(addr)
	if !ok {
		return "", false, 0, false
	}

	r.persistMu.Lock()
	defer r.persistMu.Unlock()

	r.mu.Lock()
	if r.closing {
		r.mu.Unlock()
		return "", false, 0, false
	}
	now := r.now()
	entry, exists := r.pendingClaims[ip]
	if !exists {
		r.mu.Unlock()
		return "", false, 0, false
	}
	if now.After(entry.expiresAt) {
		clear(entry.token)
		delete(r.pendingClaims, ip)
		saveFn := r.savePeers
		snapshot, marshalErr := r.marshalPeersLocked()
		r.mu.Unlock()
		if marshalErr == nil && saveFn != nil {
			_ = saveFn(snapshot)
		}
		clear(snapshot)
		return "", false, 0, false
	}

	claimedStr := string(entry.token)
	claimedCopy := bytes.Clone(entry.token)
	prevPeerTok, hadPrevPeer := r.peerTokens[ip]
	delete(r.pendingClaims, ip)
	r.peerTokens[ip] = claimedCopy
	innerConnected := r.inner != nil
	listenPort := r.listenPort
	saveFn := r.savePeers
	snapshot, marshalErr := r.marshalPeersLocked()
	r.mu.Unlock()

	if marshalErr != nil {
		r.mu.Lock()
		r.pendingClaims[ip] = entry
		if hadPrevPeer {
			r.peerTokens[ip] = prevPeerTok
		} else {
			delete(r.peerTokens, ip)
		}
		r.mu.Unlock()
		clear(claimedCopy)
		return "", false, 0, false
	}
	if saveFn != nil {
		saveErr := saveFn(snapshot)
		clear(snapshot)
		if saveErr != nil {
			r.mu.Lock()
			r.pendingClaims[ip] = entry
			if hadPrevPeer {
				r.peerTokens[ip] = prevPeerTok
			} else {
				delete(r.peerTokens, ip)
			}
			r.mu.Unlock()
			clear(claimedCopy)
			return "", false, 0, false
		}
	} else {
		clear(snapshot)
	}
	clear(entry.token)
	if hadPrevPeer {
		clear(prevPeerTok)
	}
	return claimedStr, innerConnected, listenPort, true
}

func (r *Relay) SetListenError(err string) {
	r.mu.Lock()
	r.listenError = strings.TrimSpace(err)
	r.mu.Unlock()
}

func (r *Relay) SetMemoryStats(memStats MemoryStatsFunc) {
	r.mu.Lock()
	r.memStats = memStats
	r.mu.Unlock()
}

func (r *Relay) SetNotifyHandler(handler NotifyHandlerFunc) {
	r.mu.Lock()
	r.notifyHandler = handler
	r.mu.Unlock()
}

func (r *Relay) readMemoryStats() (uint64, uint64) {
	r.mu.Lock()
	memFn := r.memStats
	r.mu.Unlock()
	if memFn == nil {
		return 0, 0
	}
	return memFn()
}

func (r *Relay) effectiveHandshakeTimeout() time.Duration {
	if r.handshakeTimeout > 0 {
		return r.handshakeTimeout
	}
	return handshakeTimeout
}

func (r *Relay) effectiveAttachInnerDialTimeout() time.Duration {
	if r.attachInnerDialTimeout > 0 {
		return r.attachInnerDialTimeout
	}
	return attachInnerDialTimeout
}

func sanitizePorts(ports []uint16) []uint16 {
	seen := make(map[uint16]struct{}, len(ports)+1)
	var out []uint16
	for _, p := range ports {
		if PortAllowed(p) {
			if _, ok := seen[p]; !ok {
				seen[p] = struct{}{}
				out = append(out, p)
			}
		}
	}
	if _, ok := seen[49152]; !ok {
		out = append(out, 49152)
	}
	return out
}

func extractRemoteAddr(addr net.Addr) (netip.Addr, bool) {
	if addr == nil {
		return netip.Addr{}, false
	}
	if tcpAddr, ok := addr.(*net.TCPAddr); ok {
		if ip, ok := netip.AddrFromSlice(tcpAddr.IP); ok {
			return ip.Unmap(), true
		}
		return netip.Addr{}, false
	}
	host, _, err := net.SplitHostPort(addr.String())
	if err != nil {
		host = addr.String()
	}
	ip, err := netip.ParseAddr(host)
	if err != nil {
		return netip.Addr{}, false
	}
	return ip.Unmap(), true
}

type peerAuthResult int

const (
	peerAuthOK peerAuthResult = iota
	peerAuthNotAllowed
	peerAuthUnauthorized
)

func (r *Relay) isPeerPermittedLocked(ip netip.Addr, hasIP bool) bool {
	_, ok := r.peerTokens[ip]
	return hasIP && ok
}

func (r *Relay) isPeerAllowed(addr net.Addr) bool {
	ip, hasIP := extractRemoteAddr(addr)
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.isPeerPermittedLocked(ip, hasIP)
}

func (r *Relay) authenticatePeer(addr net.Addr, candidate string) peerAuthResult {
	ip, hasIP := extractRemoteAddr(addr)
	r.mu.Lock()
	defer r.mu.Unlock()
	if hasIP {
		if peerTok, ok := r.peerTokens[ip]; ok {
			if candidate != "" && subtle.ConstantTimeCompare([]byte(candidate), peerTok) == 1 {
				return peerAuthOK
			}
			return peerAuthUnauthorized
		}
	}
	return peerAuthNotAllowed
}

func (r *Relay) IssueLocalAttach() (LocalAttachCredential, error) {
	token, err := generateRandomHexToken()
	if err != nil {
		return LocalAttachCredential{}, err
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closing || r.trust == nil {
		clear(token)
		return LocalAttachCredential{}, ErrNotConfigured
	}
	clear(r.localToken)
	r.localToken = token
	return LocalAttachCredential{Port: r.listenPort, Token: string(token)}, nil
}

func (r *Relay) consumeLocalToken(candidate string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.localToken) == 0 || subtle.ConstantTimeCompare([]byte(candidate), r.localToken) != 1 {
		return false
	}
	clear(r.localToken)
	r.localToken = nil
	return true
}

func (r *Relay) attachDenialLocked(req *turnRequest) string {
	if req.owner == OwnerApp {
		return ""
	}
	if r.controlPaused && !r.isCallLocked(req) {
		return "control_paused"
	}
	if !r.isPeerPermittedLocked(req.remoteIP, req.remoteIP.IsValid()) {
		return "peer_not_allowed"
	}
	if req.id != "" && slices.Contains(r.stoppedTurns, req.id) {
		return "turn_stopped"
	}
	return ""
}

func (r *Relay) SetControlPaused(paused bool) error {
	_, err := r.setControlPaused(paused, false)
	return err
}

func (r *Relay) setControlPaused(paused, onlyUnnamed bool) (bool, error) {
	r.persistMu.Lock()
	r.mu.Lock()
	if onlyUnnamed && (!r.turnLiveLocked(r.now()) || r.turn.owner != OwnerMac || r.turn.named() || r.turn.call) {
		r.mu.Unlock()
		r.persistMu.Unlock()
		return false, nil
	}
	previous := r.controlPaused
	r.controlPaused = paused
	var client *attachClient
	var clearSeq uint64
	clearGoal := false
	if paused {
		client = r.dropTurnsLocked(func(t *turnRequest) bool { return t.owner == OwnerMac && !t.call })
		clearSeq, clearGoal = r.clearGoalLocked()
	}
	saveFn := r.savePeers
	snapshot, err := r.marshalPeersLocked()
	r.mu.Unlock()
	if err == nil && saveFn != nil && previous != paused {
		err = saveFn(snapshot)
	}
	clear(snapshot)
	if err != nil {
		r.mu.Lock()
		r.controlPaused = previous
		r.mu.Unlock()
		err = ErrStateNotSaved
	}
	r.persistMu.Unlock()
	if client != nil {
		client.close()
	}
	if clearGoal {
		go r.dispatchGoalClear(clearSeq)
	}
	return err == nil, err
}

func (r *Relay) Configure(trustRaw []byte, ports []uint16, memStats MemoryStatsFunc) error {
	trust, err := ParseTrust(trustRaw)
	if err != nil {
		return err
	}
	sanitized := sanitizePorts(ports)
	r.mu.Lock()
	if r.closing {
		r.mu.Unlock()
		trust.Zeroize()
		return net.ErrClosed
	}
	if r.trust != nil && r.trust.Equal(trust) && slices.Equal(r.candidatePorts, sanitized) {
		if memStats != nil {
			r.memStats = memStats
		}
		r.mu.Unlock()
		trust.Zeroize()
		return nil
	}
	if r.trust != nil {
		r.trust.Zeroize()
	}
	r.trust = trust
	r.configGen++
	r.candidatePorts = sanitized

	if memStats != nil {
		r.memStats = memStats
	}
	r.mu.Unlock()
	return nil
}

func (r *Relay) Clear() {
	r.mu.Lock()
	if r.trust != nil {
		r.trust.Zeroize()
		r.trust = nil
	}
	r.configGen++
	r.candidatePorts = []uint16{49152}
	clear(r.localToken)
	r.localToken = nil

	inner := r.inner
	r.inner = nil
	recorded := r.recordSessionEndLocked(inner, LinkEndReasonConfigurationCleared, "")
	client := r.attached
	r.forgetTurnsLocked()
	r.activityTokens = ActivityPushTokens{}
	r.endedActivity = ""
	clearSeq, clearGoal := r.clearGoalLocked()
	r.mu.Unlock()
	if client != nil {
		client.close()
	}
	if inner != nil {
		inner.close()
	}
	if recorded {
		r.saveHistorySnapshot()
	}
	if clearGoal {
		r.dispatchGoalClear(clearSeq)
	}
}

func (r *Relay) Status() Status {
	now := r.now()
	r.mu.Lock()
	r.pruneExpiredClaimsLocked(now)
	configured := r.trust != nil
	inner := r.inner
	r.settleTurnsLocked(now)
	attached := r.attached != nil
	paused := r.controlPaused
	var attachedPeerIP, attachedOwner string
	if r.attached != nil && r.turn != nil {
		attachedOwner = r.attached.owner
		if r.turn.remoteIP.IsValid() {
			attachedPeerIP = r.turn.remoteIP.String()
		}
	}
	var holder *TurnHolder
	if r.turnLiveLocked(now) {
		holder = r.turn.holder()
		holder.Key = r.turn.key()
	}
	waiting := len(r.waiting)
	reconnects := r.reconnectCount
	port := r.listenPort
	listenErr := r.listenError
	memFn := r.memStats
	authorized := make([]string, 0, len(r.peerTokens))
	for ip := range r.peerTokens {
		authorized = append(authorized, ip.String())
	}
	slices.Sort(authorized)
	pending := make(map[string]int64, len(r.pendingClaims))
	for ip, entry := range r.pendingClaims {
		pending[ip.String()] = entry.expiresAt.Unix()
	}
	linkEnds := make([]LinkEndRecord, len(r.linkEnds))
	copy(linkEnds, r.linkEnds)
	r.mu.Unlock()

	var uptime uint64
	if inner != nil {
		if d := now.Sub(inner.opened); d > 0 {
			uptime = uint64(d / time.Second)
		}
	}
	var footprint, peak uint64
	if memFn != nil {
		footprint, peak = memFn()
	}
	return Status{
		InnerConnected:   inner != nil,
		InnerUptimeSecs:  uptime,
		ReconnectCount:   reconnects,
		ClientAttached:   attached,
		ControlPaused:    paused,
		AttachedPeerIP:   attachedPeerIP,
		AttachedOwner:    attachedOwner,
		Turn:             holder,
		Waiting:          waiting,
		Configured:       configured,
		ListenPort:       port,
		ListenError:      listenErr,
		Footprint:        footprint,
		PeakFootprint:    peak,
		AuthorizedMacIPs: authorized,
		PendingClaimIPs:  pending,
		LinkEnds:         linkEnds,
	}
}

func (r *Relay) EnsureInner(ctx context.Context, overridePorts []uint16) error {
	r.openMu.Lock()
	defer r.openMu.Unlock()
	for {
		err := r.openInnerLocked(ctx, overridePorts)
		if !errors.Is(err, errConfigChanged) {
			return err
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
	}
}

func (r *Relay) openInnerLocked(ctx context.Context, overridePorts []uint16) error {
	r.mu.Lock()
	if r.closing {
		r.mu.Unlock()
		return net.ErrClosed
	}
	if r.inner != nil {
		r.mu.Unlock()
		return nil
	}
	gen := r.configGen
	trust := r.trust.Clone()
	ports := append([]uint16(nil), r.candidatePorts...)
	if len(overridePorts) > 0 {
		ports = sanitizePorts(overridePorts)
	}
	r.mu.Unlock()

	if trust == nil || r.dialInner == nil {
		return ErrNotConfigured
	}
	defer trust.Zeroize()

	var lastErr error
	for _, primaryPort := range ports {
		ctrlConn, err := r.dialInner(ctx, primaryPort)
		if err != nil {
			lastErr = err
			continue
		}
		tunnelPort, psk, err := AuthenticateAndCreateListener(ctx, ctrlConn, trust, primaryPort)
		_ = ctrlConn.Close()
		if err != nil {
			lastErr = err
			if errors.Is(err, ErrPeerMismatch) || errors.Is(err, ErrTrustRejected) {
				return err
			}
			continue
		}
		tunnelConn, err := r.dialInner(ctx, tunnelPort)
		if err != nil {
			clear(psk)
			lastErr = err
			continue
		}
		if deadline, ok := ctx.Deadline(); ok {
			_ = tunnelConn.SetDeadline(deadline)
		}
		tlsConn, err := DialTLSPSK(tunnelConn, psk)
		clear(psk)
		if err != nil {
			_ = tunnelConn.Close()
			lastErr = err
			continue
		}
		info, err := HandshakeCDTunnel(tlsConn)
		if err != nil {
			_ = tlsConn.Close()
			lastErr = err
			continue
		}
		_ = tunnelConn.SetDeadline(zeroTime)

		r.mu.Lock()
		if r.closing {
			r.mu.Unlock()
			_ = tlsConn.Close()
			return net.ErrClosed
		}
		if r.configGen != gen {
			r.mu.Unlock()
			_ = tlsConn.Close()
			return errConfigChanged
		}
		r.nextInnerID++
		sess := &innerSession{
			id:     r.nextInnerID,
			tls:    tlsConn,
			info:   *info,
			opened: r.now(),
			closed: make(chan struct{}),
		}
		if r.hadInnerOnce {
			r.reconnectCount++
		}
		r.hadInnerOnce = true
		r.inner = sess
		r.mu.Unlock()

		r.saveHistorySnapshot()
		go r.innerReadLoop(sess)
		return nil
	}
	if lastErr != nil {
		return lastErr
	}
	return ErrInnerUnavailable
}

func (r *Relay) SetInnerEligible(eligible bool) {
	r.mu.Lock()
	r.innerEligible = eligible
	shouldOpen := eligible && !r.closing && r.trust != nil && r.inner == nil
	r.mu.Unlock()
	if shouldOpen {
		r.triggerAutoReopen()
	}
}

func (r *Relay) OnWiFiAttached() {
	r.SetInnerEligible(true)
}

func (r *Relay) triggerAutoReopen() {
	r.mu.Lock()
	shouldOpen := !r.closing && r.innerEligible && r.trust != nil && r.inner == nil
	r.mu.Unlock()
	if !shouldOpen {
		return
	}
	if !r.wifiReopenBusy.CompareAndSwap(false, true) {
		return
	}
	go func() {
		defer r.wifiReopenBusy.Store(false)
		delay := r.reopenDelay
		if delay <= 0 {
			delay = 1500 * time.Millisecond
		}
		for attempt := 0; attempt < 4; attempt++ {
			r.mu.Lock()
			stillEligible := !r.closing && r.innerEligible && r.trust != nil && r.inner == nil
			r.mu.Unlock()
			if !stillEligible {
				return
			}
			ctx, cancel := context.WithTimeout(context.Background(), innerDialTimeout)
			err := r.EnsureInner(ctx, nil)
			cancel()
			if err == nil {
				return
			}
			r.mu.Lock()
			stop := r.closing || !r.innerEligible || r.inner != nil
			r.mu.Unlock()
			if stop || attempt == 3 {
				return
			}
			time.Sleep(delay)
		}
	}()
}

func (r *Relay) innerReadLoop(sess *innerSession) {
	readReason := LinkEndReasonError
	readDetail := LinkEndDetailOther
	defer func() {
		sess.close()
		r.mu.Lock()
		var client *attachClient
		var shouldReopen bool
		var clearSeq uint64
		clearGoal := false
		recorded := r.recordSessionEndLocked(sess, readReason, readDetail)
		if r.inner == sess {
			r.inner = nil
			client = r.attached
			clearSeq, clearGoal = r.leaveLocked(client)
			shouldReopen = !r.closing && r.innerEligible && r.trust != nil
		}
		r.mu.Unlock()
		if client != nil {
			client.close()
		}
		if recorded {
			r.saveHistorySnapshot()
		}
		if clearGoal {
			go r.dispatchGoalClear(clearSeq)
		}
		if shouldReopen {
			r.triggerAutoReopen()
		}
	}()

	for {
		pkt, err := sess.tls.ReadIPv6Packet()
		if err != nil {
			readReason, readDetail = classifyInnerReadError(err)
			return
		}
		if reply, ok := BuildICMPv6EchoReply(pkt); ok {
			if err := sess.writePacket(reply); err != nil {
				reason, detail := classifyInnerWriteError(err)
				sess.closeWithReason(reason, detail)
				return
			}
			continue
		}
		r.mu.Lock()
		client := r.attached
		r.mu.Unlock()
		if client == nil {
			continue
		}
		timer := time.NewTimer(macSendBackpressureTimeout)
		select {
		case client.sendCh <- pkt:
			if !timer.Stop() {
				<-timer.C
			}
		case <-client.done:
			if !timer.Stop() {
				<-timer.C
			}
		case <-timer.C:
			r.detachClient(client)
		}
	}
}

func (r *Relay) detachClient(client *attachClient) {
	r.mu.Lock()
	clearSeq, clearGoal := r.leaveLocked(client)
	r.mu.Unlock()
	client.close()
	go r.refreshDisplay(clearSeq, clearGoal)
}

func (r *Relay) Serve(ln net.Listener) error {
	return r.serve(ln, r.handleConn)
}

func (r *Relay) ServeLocal(ln net.Listener) error {
	return r.serve(ln, r.handleLocalConn)
}

func (d *LocalDialer) Listen(port uint16) (net.Listener, error) {
	return gonet.ListenTCP(d.st, tcpip.FullAddress{
		NIC:  localNICID,
		Addr: tcpip.AddrFrom4(localVirtualPeerIP),
		Port: port,
	}, ipv4.ProtocolNumber)
}

func (r *Relay) serve(ln net.Listener, handle func(net.Conn)) error {
	r.mu.Lock()
	if r.closing {
		r.mu.Unlock()
		_ = ln.Close()
		return net.ErrClosed
	}
	r.listeners = append(r.listeners, ln)
	r.mu.Unlock()

	for {
		conn, err := ln.Accept()
		if err != nil {
			r.mu.Lock()
			closing := r.closing
			r.mu.Unlock()
			if closing || errors.Is(err, net.ErrClosed) {
				return nil
			}
			return err
		}
		go handle(conn)
	}
}

func (r *Relay) Close() {
	r.CloseWithReason("")
}

func (r *Relay) CloseWithReason(detail string) {
	r.mu.Lock()
	r.closing = true
	clear(r.localToken)
	r.localToken = nil
	listeners := r.listeners
	r.listeners = nil
	client := r.attached
	r.forgetTurnsLocked()
	inner := r.inner
	r.inner = nil
	recorded := r.recordSessionEndLocked(inner, LinkEndReasonVPNStopped, sanitizeStopDetail(detail))
	if r.trust != nil {
		r.trust.Zeroize()
		r.trust = nil
	}
	for ip, tok := range r.peerTokens {
		clear(tok)
		delete(r.peerTokens, ip)
	}
	for ip, entry := range r.pendingClaims {
		clear(entry.token)
		delete(r.pendingClaims, ip)
	}

	r.notifyHandler = nil
	r.activityTokens = ActivityPushTokens{}
	r.endedActivity = ""
	clearSeq, clearGoal := r.clearGoalLocked()
	r.notifyDedup.reset()
	r.notifyInflight = nil
	r.mu.Unlock()

	for _, ln := range listeners {
		_ = ln.Close()
	}
	if client != nil {
		client.close()
	}
	if inner != nil {
		inner.close()
	}
	if recorded {
		r.saveHistorySnapshot()
	}
	if clearGoal {
		r.dispatchGoalClear(clearSeq)
	}
	r.mu.Lock()
	r.goalHandler = nil
	r.mu.Unlock()
}

func readBoundedLine(br *bufio.Reader, limit int) (string, error) {
	var buf []byte
	for len(buf) < limit {
		b, err := br.ReadByte()
		if err != nil {
			return "", err
		}
		if b == '\n' {
			return strings.TrimSuffix(string(buf), "\r"), nil
		}
		buf = append(buf, b)
	}
	return "", ErrProtocol
}

type controlCommand struct {
	Op    string `json:"op"`
	Token string `json:"token"`
	Turn  string `json:"turn"`
	Agent string `json:"agent"`
	Task  string `json:"task"`
	Call  bool   `json:"call"`
}

func (controlCommand) String() string   { return "controlCommand(redacted)" }
func (controlCommand) GoString() string { return "controlCommand(redacted)" }

func (c *controlCommand) turnRequest(owner string, conn net.Conn) turnRequest {
	remoteIP, _ := extractRemoteAddr(conn.RemoteAddr())
	if !validTurnID(c.Turn) {
		return turnRequest{call: c.Call, owner: owner, remoteIP: remoteIP}
	}
	return newTurnRequest(c.Turn, c.Agent, c.Task, c.Call, owner, remoteIP)
}

func (r *Relay) handleLocalConn(conn net.Conn) {
	_ = conn.SetDeadline(time.Now().Add(r.effectiveHandshakeTimeout()))
	br := bufio.NewReaderSize(conn, 8192)
	line, err := readBoundedLine(br, handshakeReadLimit)
	if err != nil {
		_ = conn.Close()
		return
	}
	var cmd controlCommand
	if json.Unmarshal([]byte(line), &cmd) != nil || cmd.Op != "attach" || !r.consumeLocalToken(cmd.Token) {
		writeJSONLine(conn, attachErrorResponse{Error: "unauthorized"})
		_ = conn.Close()
		return
	}
	_ = conn.SetDeadline(zeroTime)
	r.handleAttach(conn, br, cmd.turnRequest(OwnerApp, conn))
}

func (r *Relay) handleConn(conn net.Conn) {
	_ = conn.SetDeadline(time.Now().Add(r.effectiveHandshakeTimeout()))
	br := bufio.NewReaderSize(conn, 8192)
	line, err := readBoundedLine(br, handshakeReadLimit)
	if err != nil {
		_ = conn.Close()
		return
	}
	if strings.HasPrefix(line, "GET ") {
		parts := strings.Split(line, " ")
		if len(parts) >= 2 && parts[1] == "/proxy/activity-tokens" {
			r.handleHTTPActivityTokens(conn, br)
			return
		}
		r.handleHTTPHealth(conn, br, line)
		return
	}
	if strings.HasPrefix(line, "POST ") {
		r.handleHTTPPost(conn, br, line)
		return
	}
	if !r.isPeerAllowed(conn.RemoteAddr()) {
		writeJSONLine(conn, map[string]string{"error": "peer_not_allowed"})
		_ = conn.Close()
		return
	}
	var cmd controlCommand
	if err := json.Unmarshal([]byte(line), &cmd); err != nil {
		writeJSONLine(conn, map[string]string{"error": "bad_request"})
		_ = conn.Close()
		return
	}
	switch r.authenticatePeer(conn.RemoteAddr(), cmd.Token) {
	case peerAuthNotAllowed:
		writeJSONLine(conn, map[string]string{"error": "peer_not_allowed"})
		_ = conn.Close()
		return
	case peerAuthUnauthorized:
		writeJSONLine(conn, map[string]string{"error": "unauthorized"})
		_ = conn.Close()
		return
	case peerAuthOK:
	}
	switch cmd.Op {
	case "health":
		writeJSONLine(conn, r.Status())
		_ = conn.Close()
	case "attach":
		_ = conn.SetDeadline(zeroTime)
		r.handleAttach(conn, br, cmd.turnRequest(OwnerMac, conn))
	default:
		writeJSONLine(conn, map[string]string{"error": "unknown_op"})
		_ = conn.Close()
	}
}

func writeHTTPJSON(conn net.Conn, status string, value any) {
	body, err := json.Marshal(value)
	if err != nil {
		return
	}
	body = append(body, '\n')
	_, _ = io.WriteString(conn, "HTTP/1.1 "+status+"\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n")
	_, _ = conn.Write(body)
}

func sanitizeSingleLine(raw string) string {
	var b strings.Builder
	b.Grow(len(raw))
	prevSpace := true
	for _, r := range raw {
		if r == '\r' || r == '\n' || r == '\t' {
			if !prevSpace {
				b.WriteByte(' ')
				prevSpace = true
			}
			continue
		}
		if unicode.IsControl(r) || r == 0 {
			continue
		}
		if unicode.IsSpace(r) {
			if !prevSpace {
				b.WriteByte(' ')
				prevSpace = true
			}
			continue
		}
		b.WriteRune(r)
		prevSpace = false
	}
	return strings.TrimSpace(b.String())
}

func sanitizeMultiline(raw string) string {
	trimmed := strings.TrimSpace(raw)
	var b strings.Builder
	b.Grow(len(trimmed))
	for _, r := range trimmed {
		if r == '\r' {
			continue
		}
		if r != '\n' && r != '\t' && (unicode.IsControl(r) || r == 0) {
			continue
		}
		b.WriteRune(r)
	}
	return strings.TrimSpace(b.String())
}

func sanitizeNotifyRequest(req NotifyRequest) (NotifyRequest, error) {
	out := NotifyRequest{
		ID:        sanitizeSingleLine(req.ID),
		Kind:      req.Kind,
		AgentID:   sanitizeSingleLine(req.AgentID),
		ChannelID: sanitizeSingleLine(req.ChannelID),
		Title:     sanitizeSingleLine(req.Title),
		Body:      sanitizeMultiline(req.Body),
	}
	for _, option := range req.Options {
		out.Options = append(out.Options, NotifyOption{Ordinal: option.Ordinal, Label: sanitizeSingleLine(option.Label)})
	}
	if out.Title == "" && out.Body == "" {
		return NotifyRequest{}, errors.New("empty_notification")
	}
	if out.Title == "" {
		out.Title = "Mobile Desk"
	}
	return out, nil
}

func (r *Relay) handleHTTPPost(conn net.Conn, br *bufio.Reader, requestLine string) {
	parts := strings.Split(requestLine, " ")
	if len(parts) >= 2 && parts[0] == "POST" {
		switch parts[1] {
		case "/proxy/claim":
			r.handleHTTPClaim(conn, br)
			return
		case "/proxy/notify":
			r.handleHTTPNotify(conn, br)
			return
		case "/proxy/goal":
			r.handleHTTPGoal(conn, br)
			return
		case "/proxy/turn":
			r.handleHTTPTurn(conn, br)
			return
		}
	}
	defer func() { _ = conn.Close() }()
	for i := 0; i < 64; i++ {
		hdr, err := readBoundedLine(br, handshakeReadLimit)
		if err != nil || hdr == "" {
			break
		}
	}
	writeHTTPJSON(conn, "404 Not Found", map[string]string{"error": "not_found"})
}

func (r *Relay) handleHTTPClaim(conn net.Conn, br *bufio.Reader) {
	defer func() { _ = conn.Close() }()
	for i := 0; i < 64; i++ {
		hdr, err := readBoundedLine(br, handshakeReadLimit)
		if err != nil {
			return
		}
		if hdr == "" {
			break
		}
	}
	token, innerConnected, listenPort, ok := r.claimPeer(conn.RemoteAddr())
	if !ok {
		_, _ = io.WriteString(conn, "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{\"error\":\"claim_not_open\"}\n")
		return
	}
	body, err := json.Marshal(claimResponse{
		Token:          token,
		InnerConnected: innerConnected,
		ListenPort:     listenPort,
	})
	if err != nil {
		return
	}
	body = append(body, '\n')
	_, _ = io.WriteString(conn, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n")
	_, _ = conn.Write(body)
	clear(body)
}

func (r *Relay) handleHTTPNotify(conn net.Conn, br *bufio.Reader) {
	defer func() { _ = conn.Close() }()
	var token string
	var contentLengthStr string
	hasContentLength := false
	duplicateContentLength := false
	var transferEncoding string
	hasTransferEncoding := false

	for i := 0; i < 64; i++ {
		hdr, err := readBoundedLine(br, handshakeReadLimit)
		if err != nil {
			return
		}
		if hdr == "" {
			break
		}
		name, value, ok := strings.Cut(hdr, ":")
		if !ok {
			continue
		}
		k := strings.TrimSpace(name)
		v := strings.TrimSpace(value)
		switch {
		case strings.EqualFold(k, "Authorization"):
			if rest, ok := strings.CutPrefix(v, "Bearer "); ok {
				token = strings.TrimSpace(rest)
			} else if rest, ok := strings.CutPrefix(v, "DPoP "); ok {
				token = strings.TrimSpace(rest)
			}
		case strings.EqualFold(k, "Content-Length"):
			if hasContentLength && contentLengthStr != v {
				duplicateContentLength = true
			}
			hasContentLength = true
			contentLengthStr = v
		case strings.EqualFold(k, "Transfer-Encoding"):
			hasTransferEncoding = true
			transferEncoding = v
		}
	}

	switch r.authenticatePeer(conn.RemoteAddr(), token) {
	case peerAuthNotAllowed:
		writeHTTPJSON(conn, "403 Forbidden", map[string]string{"error": "peer_not_allowed"})
		return
	case peerAuthUnauthorized:
		writeHTTPJSON(conn, "401 Unauthorized", map[string]string{"error": "unauthorized"})
		return
	case peerAuthOK:
	}

	var rawBody []byte
	if hasTransferEncoding {
		if hasContentLength || !strings.EqualFold(transferEncoding, "chunked") {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "400 Bad Request", notifyErrorResponse{
				OK:            false,
				Error:         "unsupported_transfer_encoding",
				Footprint:     fp,
				PeakFootprint: peak,
			})
			return
		}
		var err error
		rawBody, err = io.ReadAll(io.LimitReader(httputil.NewChunkedReader(br), notifyMaxBodyBytes+1))
		if err != nil {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "400 Bad Request", notifyErrorResponse{
				OK:            false,
				Error:         "bad_request",
				Footprint:     fp,
				PeakFootprint: peak,
			})
			return
		}
		if len(rawBody) > notifyMaxBodyBytes {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "413 Payload Too Large", notifyErrorResponse{
				OK:            false,
				Error:         "payload_too_large",
				Footprint:     fp,
				PeakFootprint: peak,
			})
			return
		}
	} else if hasContentLength {
		if duplicateContentLength {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "400 Bad Request", notifyErrorResponse{
				OK:            false,
				Error:         "invalid_content_length",
				Footprint:     fp,
				PeakFootprint: peak,
			})
			return
		}
		cl, err := strconv.ParseInt(contentLengthStr, 10, 64)
		if err != nil || cl < 0 {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "400 Bad Request", notifyErrorResponse{
				OK:            false,
				Error:         "invalid_content_length",
				Footprint:     fp,
				PeakFootprint: peak,
			})
			return
		}
		if cl > notifyMaxBodyBytes {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "413 Payload Too Large", notifyErrorResponse{
				OK:            false,
				Error:         "payload_too_large",
				Footprint:     fp,
				PeakFootprint: peak,
			})
			return
		}
		if cl == 0 {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "400 Bad Request", notifyErrorResponse{
				OK:            false,
				Error:         "empty_body",
				Footprint:     fp,
				PeakFootprint: peak,
			})
			return
		}
		rawBody = make([]byte, cl)
		if _, err := io.ReadFull(br, rawBody); err != nil {
			return
		}
	} else {
		fp, peak := r.readMemoryStats()
		writeHTTPJSON(conn, "411 Length Required", notifyErrorResponse{
			OK:            false,
			Error:         "length_required",
			Footprint:     fp,
			PeakFootprint: peak,
		})
		return
	}

	var parsed NotifyRequest
	if err := json.Unmarshal(rawBody, &parsed); err != nil {
		fp, peak := r.readMemoryStats()
		writeHTTPJSON(conn, "400 Bad Request", notifyErrorResponse{
			OK:            false,
			Error:         "invalid_json",
			Footprint:     fp,
			PeakFootprint: peak,
		})
		return
	}
	sanitized, err := sanitizeNotifyRequest(parsed)
	if err != nil {
		fp, peak := r.readMemoryStats()
		writeHTTPJSON(conn, "400 Bad Request", notifyErrorResponse{
			OK:            false,
			Error:         err.Error(),
			Footprint:     fp,
			PeakFootprint: peak,
		})
		return
	}

	_ = conn.SetDeadline(time.Now().Add(notifyDeliveryTimeout))

	r.mu.Lock()
	if r.closing {
		r.mu.Unlock()
		return
	}
	handler := r.notifyHandler
	if handler == nil {
		r.mu.Unlock()
		fp, peak := r.readMemoryStats()
		writeHTTPJSON(conn, "503 Service Unavailable", notifyErrorResponse{
			OK:            false,
			Error:         "notify_unavailable",
			Footprint:     fp,
			PeakFootprint: peak,
		})
		return
	}
	if sanitized.ID != "" {
		_, inflight := r.notifyInflight[sanitized.ID]
		if r.notifyDedup.has(sanitized.ID) || inflight {
			r.mu.Unlock()
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "200 OK", notifySuccessResponse{
				OK:            true,
				Delivered:     false,
				Footprint:     fp,
				PeakFootprint: peak,
			})
			return
		}
		if r.notifyInflight == nil {
			r.notifyInflight = make(map[string]struct{})
		}
		r.notifyInflight[sanitized.ID] = struct{}{}
	}
	r.mu.Unlock()

	deliverErr := handler(sanitized)

	r.mu.Lock()
	if sanitized.ID != "" {
		delete(r.notifyInflight, sanitized.ID)
		if deliverErr == nil && !r.closing {
			r.notifyDedup.add(sanitized.ID)
		}
	}
	r.mu.Unlock()

	fp, peak := r.readMemoryStats()
	if deliverErr != nil {
		writeHTTPJSON(conn, "500 Internal Server Error", notifyErrorResponse{
			OK:            false,
			Error:         deliverErr.Error(),
			Footprint:     fp,
			PeakFootprint: peak,
		})
		return
	}
	writeHTTPJSON(conn, "200 OK", notifySuccessResponse{
		OK:            true,
		Delivered:     true,
		Footprint:     fp,
		PeakFootprint: peak,
	})
}

func (r *Relay) handleHTTPHealth(conn net.Conn, br *bufio.Reader, requestLine string) {
	defer func() { _ = conn.Close() }()
	var token string
	for i := 0; i < 64; i++ {
		hdr, err := readBoundedLine(br, handshakeReadLimit)
		if err != nil {
			return
		}
		if hdr == "" {
			break
		}
		name, value, ok := strings.Cut(hdr, ":")
		if !ok {
			continue
		}
		if strings.EqualFold(strings.TrimSpace(name), "Authorization") {
			v := strings.TrimSpace(value)
			if rest, ok := strings.CutPrefix(v, "Bearer "); ok {
				token = strings.TrimSpace(rest)
			} else if rest, ok := strings.CutPrefix(v, "DPoP "); ok {
				token = strings.TrimSpace(rest)
			}
		}
	}
	if !r.isPeerAllowed(conn.RemoteAddr()) {
		_, _ = io.WriteString(conn, "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":\"peer_not_allowed\"}\n")
		return
	}
	parts := strings.Split(requestLine, " ")
	if len(parts) < 2 || parts[0] != "GET" || parts[1] != "/proxy/health" {
		_, _ = io.WriteString(conn, "HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":\"not_found\"}\n")
		return
	}
	switch r.authenticatePeer(conn.RemoteAddr(), token) {
	case peerAuthNotAllowed:
		_, _ = io.WriteString(conn, "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":\"peer_not_allowed\"}\n")
		return
	case peerAuthUnauthorized:
		_, _ = io.WriteString(conn, "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":\"unauthorized\"}\n")
		return
	case peerAuthOK:
	}
	body, err := json.Marshal(r.Status())
	if err != nil {
		return
	}
	body = append(body, '\n')
	_, _ = io.WriteString(conn, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n")
	_, _ = conn.Write(body)
}

func writeJSONLine(w io.Writer, value any) {
	body, err := json.Marshal(value)
	if err != nil {
		return
	}
	body = append(body, '\n')
	_, _ = w.Write(body)
}

func (r *Relay) rejectAttach(conn net.Conn, response attachErrorResponse) {
	_ = conn.SetWriteDeadline(time.Now().Add(r.effectiveHandshakeTimeout()))
	writeJSONLine(conn, response)
	_ = conn.Close()
}

func (r *Relay) handleAttach(conn net.Conn, br *bufio.Reader, req turnRequest) {
	client := &attachClient{
		conn:   conn,
		owner:  req.owner,
		sendCh: make(chan []byte, macSendQueueCapacity),
		done:   make(chan struct{}),
	}
	r.mu.Lock()
	sess := r.inner
	denial := r.attachDenialLocked(&req)
	r.mu.Unlock()
	if denial != "" {
		r.rejectAttach(conn, attachErrorResponse{Error: denial})
		return
	}
	var dialErr error
	if sess == nil {
		ctx, cancel := context.WithTimeout(context.Background(), r.effectiveAttachInnerDialTimeout())
		dialErr = r.EnsureInner(ctx, nil)
		cancel()
	}
	footprint, peak := r.readMemoryStats()

	r.mu.Lock()
	sess = r.inner
	now := r.now()
	var prev *attachClient
	var rejection attachErrorResponse
	var clearSeq uint64
	clearGoal := false
	if denial := r.attachDenialLocked(&req); denial != "" {
		rejection.Error = denial
	} else if dialErr != nil || sess == nil || r.closing {
		rejection.Error = "inner_unavailable"
	} else if changed, refusal := r.claimTurnLocked(req, now); refusal != nil {
		rejection = *refusal
	} else {
		client.lastSeen.Store(now.UnixNano())
		prev = r.attached
		r.attached = client
		if changed {
			clearSeq, clearGoal = r.clearGoalLocked()
		}
	}
	r.mu.Unlock()
	if rejection.Error != "" {
		r.rejectAttach(conn, rejection)
		return
	}
	if prev != nil {
		prev.close()
	}
	if clearGoal {
		r.dispatchGoalClear(clearSeq)
	}
	go r.refreshDisplay(0, false)

	headerBytes, err := json.Marshal(AttachHeader{
		ClientAddress: sess.info.ClientAddress,
		ServerAddress: sess.info.ServerAddress,
		MTU:           sess.info.MTU,
		ServerRSDPort: sess.info.ServerRSDPort,
		Footprint:     footprint,
		PeakFootprint: peak,
	})
	if err != nil {
		r.detachClient(client)
		return
	}
	_ = conn.SetWriteDeadline(time.Now().Add(r.effectiveHandshakeTimeout()))
	if _, err := conn.Write(append(headerBytes, '\n')); err != nil {
		r.detachClient(client)
		return
	}
	_ = conn.SetDeadline(zeroTime)

	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		defer r.detachClient(client)
		var lenBuf [4]byte
		for {
			select {
			case pkt := <-client.sendCh:
				binary.BigEndian.PutUint32(lenBuf[:], uint32(len(pkt)))
				if _, err := conn.Write(lenBuf[:]); err != nil {
					return
				}
				if _, err := conn.Write(pkt); err != nil {
					return
				}
			case <-client.done:
				return
			case <-sess.closed:
				return
			}
		}
	}()

	var lenBuf [4]byte
readFrames:
	for {
		if _, err := io.ReadFull(br, lenBuf[:]); err != nil {
			break
		}
		client.lastSeen.Store(r.now().UnixNano())
		frameLen := int(binary.BigEndian.Uint32(lenBuf[:]))
		if frameLen == 0 {
			continue
		}
		if frameLen < MinIPv6Size || frameLen > MaxFrameSize {
			break
		}
		pkt := make([]byte, frameLen)
		if _, err := io.ReadFull(br, pkt); err != nil {
			break
		}
		select {
		case <-client.done:
			break readFrames
		default:
		}
		if !ValidIPv6Packet(pkt) {
			break
		}
		if err := sess.writePacket(pkt); err != nil {
			reason, detail := classifyInnerWriteError(err)
			sess.closeWithReason(reason, detail)
			break
		}
	}

	r.detachClient(client)
	wg.Wait()
}
