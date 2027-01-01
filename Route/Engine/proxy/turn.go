package proxy

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"slices"
	"time"
)

const (
	turnStaleAfter    = 2 * time.Minute
	turnWaiterTimeout = 10 * time.Second
	turnMaxBodyBytes  = 4096
	turnMaxIDBytes    = 64
	agentMaxRunes     = 40
	agentMaxUTF8Bytes = 120
	stoppedTurnLimit  = 64
)

var ErrStateNotSaved = errors.New("state_not_saved")

type turnRequest struct {
	id       string
	agent    string
	task     string
	call     bool
	owner    string
	remoteIP netip.Addr
}

func (turnRequest) String() string   { return "turnRequest(redacted)" }
func (turnRequest) GoString() string { return "turnRequest(redacted)" }

type controlTurn struct {
	turnRequest
	since    time.Time
	lastSeen time.Time
}

func (t *controlTurn) named() bool { return t.agent != "" }

func (t *turnRequest) key() string {
	if t.id == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(t.id))
	return hex.EncodeToString(sum[:8])
}

func (t *turnRequest) same(other *turnRequest) bool {
	if t.id != "" || other.id != "" {
		return t.id == other.id
	}
	return t.owner == other.owner && t.remoteIP == other.remoteIP
}

type turnWaiter struct {
	turnRequest
	askedAt time.Time
}

type TurnHolder struct {
	Agent string `json:"agent,omitempty"`
	Task  string `json:"task,omitempty"`
	Since int64  `json:"since,omitempty"`
	Call  bool   `json:"call,omitempty"`
	Key   string `json:"key,omitempty"`
}

func (TurnHolder) String() string   { return "TurnHolder(redacted)" }
func (TurnHolder) GoString() string { return "TurnHolder(redacted)" }

func (t *controlTurn) holder() *TurnHolder {
	return &TurnHolder{Agent: t.agent, Task: t.task, Since: t.since.Unix(), Call: t.call}
}

type turnCommand struct {
	Op    string `json:"op"`
	Turn  string `json:"turn"`
	Agent string `json:"agent"`
	Task  string `json:"task"`
	Call  bool   `json:"call"`
}

type turnResponse struct {
	OK       bool        `json:"ok"`
	Released bool        `json:"released,omitempty"`
	Turn     *TurnHolder `json:"turn,omitempty"`
	*attachErrorResponse
}

func validTurnID(id string) bool {
	if len(id) == 0 || len(id) > turnMaxIDBytes {
		return false
	}
	for i := range len(id) {
		c := id[i]
		if !(c == '-' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) {
			return false
		}
	}
	return true
}

func sanitizeAgent(raw string) string {
	clean, err := SanitizeGoal(raw)
	if err != nil {
		return ""
	}
	return boundedGoalText(clean, agentMaxRunes, agentMaxUTF8Bytes)
}

func newTurnRequest(id, agent, task string, call bool, owner string, remoteIP netip.Addr) turnRequest {
	cleanTask, _ := SanitizeGoal(task)
	return turnRequest{
		id: id, agent: sanitizeAgent(agent), task: cleanTask, call: call, owner: owner, remoteIP: remoteIP,
	}
}

func (r *Relay) isCallLocked(req *turnRequest) bool {
	return req.owner == OwnerApp || (req.call && r.callActive)
}

func (r *Relay) turnLeftLocked(now time.Time) time.Duration {
	if r.turn == nil {
		return 0
	}
	seen := r.turn.lastSeen
	if r.attached != nil {
		if frame := time.Unix(0, r.attached.lastSeen.Load()); frame.After(seen) {
			seen = frame
		}
	}
	limit := attachStaleAfter
	if r.turn.named() {
		limit = turnStaleAfter
	}
	return limit - now.Sub(seen)
}

func (r *Relay) turnLiveLocked(now time.Time) bool { return r.turnLeftLocked(now) > 0 }

func (r *Relay) settleTurnsLocked(now time.Time) {
	r.waiting = slices.DeleteFunc(r.waiting, func(w turnWaiter) bool {
		return now.Sub(w.askedAt) >= turnWaiterTimeout
	})
	if r.parked != nil && !r.turnLiveLocked(now) {
		if r.attached != nil {
			go r.attached.close()
			r.attached = nil
		}
		r.endTurnLocked(now)
	}
}

func (r *Relay) waitLocked(req turnRequest, now time.Time) int {
	at := slices.IndexFunc(r.waiting, func(w turnWaiter) bool { return w.same(&req) })
	if at >= 0 && r.waiting[at].call == req.call {
		r.waiting[at].askedAt = now
		return at
	}
	if at >= 0 {
		r.waiting = slices.Delete(r.waiting, at, at+1)
	}
	if req.agent == "" && !req.call {
		return len(r.waiting)
	}
	at = len(r.waiting)
	if req.call {
		if agent := slices.IndexFunc(r.waiting, func(w turnWaiter) bool { return !w.call }); agent >= 0 {
			at = agent
		}
	}
	r.waiting = slices.Insert(r.waiting, at, turnWaiter{turnRequest: req, askedAt: now})
	return at
}

func (r *Relay) busyLocked(req turnRequest, now time.Time) *attachErrorResponse {
	refusal := &attachErrorResponse{Error: "busy"}
	var holder *TurnHolder
	ahead := 1
	held := r.turn != nil && r.turn.same(&req)
	if !held {
		ahead = r.waitLocked(req, now)
	}
	if r.turnLiveLocked(now) && !held {
		ahead++
		refusal.Owner = r.turn.owner
		holder = r.turn.holder()
	} else if len(r.waiting) > 0 {
		first := r.waiting[0]
		refusal.Owner = first.owner
		holder = &TurnHolder{Agent: first.agent, Task: first.task, Call: first.call}
	}
	if req.id != "" {
		refusal.Holder = holder
		refusal.Ahead = ahead
	}
	return refusal
}

func (r *Relay) claimTurnLocked(req turnRequest, now time.Time) (bool, *attachErrorResponse) {
	req.call = r.isCallLocked(&req)
	r.settleTurnsLocked(now)
	if r.turn != nil && r.turn.same(&req) {
		callFirst := len(r.waiting) > 0 && r.waiting[0].call && !r.waiting[0].same(&req)
		if callFirst && !req.call && !r.turn.call && r.attached == nil {
			return false, r.busyLocked(req, now)
		}
		if req.agent != "" {
			r.turn.agent = req.agent
			r.turn.task = req.task
		}
		r.turn.call = r.turn.call || req.call
		r.turn.remoteIP = req.remoteIP
		r.turn.lastSeen = now
		r.armTurnTimerLocked()
		return false, nil
	}
	if r.turnLiveLocked(now) {
		if !req.call || r.turn.call || r.attached != nil {
			return false, r.busyLocked(req, now)
		}
		r.parked = r.turn
	} else if len(r.waiting) > 0 && !r.waiting[0].same(&req) && !(req.call && !r.waiting[0].call) {
		return false, r.busyLocked(req, now)
	}
	r.waiting = slices.DeleteFunc(r.waiting, func(w turnWaiter) bool { return w.same(&req) })
	r.turn = &controlTurn{turnRequest: req, since: now, lastSeen: now}
	r.armTurnTimerLocked()
	return true, nil
}

func (r *Relay) endTurnLocked(now time.Time) {
	r.turn = r.parked
	r.parked = nil
	if r.turn != nil {
		r.turn.lastSeen = now
		r.armTurnTimerLocked()
	}
}

func (r *Relay) leaveLocked(client *attachClient) (uint64, bool) {
	if client == nil || r.attached != client {
		return 0, false
	}
	r.attached = nil
	if r.turn == nil {
		return 0, false
	}
	if r.turn.named() {
		if seen := time.Unix(0, client.lastSeen.Load()); seen.After(r.turn.lastSeen) {
			r.turn.lastSeen = seen
		}
		return 0, false
	}
	r.endTurnLocked(r.now())
	if client.owner != OwnerMac {
		return 0, false
	}
	return r.clearGoalLocked()
}

func (r *Relay) dropTurnsLocked(matches func(*turnRequest) bool) *attachClient {
	r.waiting = slices.DeleteFunc(r.waiting, func(w turnWaiter) bool { return matches(&w.turnRequest) })
	if r.parked != nil && matches(&r.parked.turnRequest) {
		r.parked = nil
	}
	if r.turn == nil || !matches(&r.turn.turnRequest) {
		return nil
	}
	client := r.attached
	r.attached = nil
	r.endTurnLocked(r.now())
	return client
}

func (r *Relay) forgetTurnsLocked() {
	r.attached = nil
	r.turn = nil
	r.parked = nil
	r.waiting = nil
	if r.turnTimer != nil {
		r.turnTimer.Stop()
	}
}

func (r *Relay) armTurnTimerLocked() {
	if r.turn == nil || !r.turn.named() || r.closing {
		return
	}
	left := r.turnLeftLocked(r.now())
	if r.turnTimer == nil {
		r.turnTimer = time.AfterFunc(left, r.checkTurn)
		return
	}
	r.turnTimer.Reset(left)
}

func (r *Relay) checkTurn() {
	now := r.now()
	r.mu.Lock()
	r.settleTurnsLocked(now)
	var clearSeq uint64
	clearGoal := false
	if r.turnLiveLocked(now) {
		r.armTurnTimerLocked()
	} else if r.turn != nil && r.turn.named() {
		clearSeq, clearGoal = r.clearGoalLocked()
	}
	r.mu.Unlock()
	r.refreshDisplay(clearSeq, clearGoal)
}

func (r *Relay) releaseTurn(id string) bool {
	r.mu.Lock()
	held := r.turn != nil && r.turn.id == id
	released := held || (r.parked != nil && r.parked.id == id)
	client := r.dropTurnsLocked(func(t *turnRequest) bool { return t.id == id })
	var clearSeq uint64
	clearGoal := false
	if held {
		clearSeq, clearGoal = r.clearGoalLocked()
	}
	r.mu.Unlock()
	if client != nil {
		client.close()
	}
	go r.refreshDisplay(clearSeq, clearGoal)
	return released
}

func (r *Relay) StopControl(key string) error {
	r.mu.Lock()
	now := r.now()
	r.settleTurnsLocked(now)
	target := r.turn
	if !r.turnLiveLocked(now) {
		target = nil
	}
	if key != "" {
		matches := func(t *controlTurn) bool { return t != nil && t.key() == key }
		if !matches(target) {
			target = r.parked
		}
		if !matches(target) {
			r.mu.Unlock()
			return nil
		}
	} else {
		inCall := r.callActive || (target != nil && target.owner == OwnerApp)
		if inCall && (target == nil || target.owner == OwnerApp || (target.named() && !target.call && r.attached == nil)) {
			r.mu.Unlock()
			return nil
		}
		if target == nil || !target.named() {
			r.mu.Unlock()
			return r.SetControlPaused(true)
		}
	}
	if !target.call {
		r.stoppedTurns = append(r.stoppedTurns, target.id)
		if extra := len(r.stoppedTurns) - stoppedTurnLimit; extra > 0 {
			r.stoppedTurns = slices.Delete(r.stoppedTurns, 0, extra)
		}
	}
	held := target == r.turn
	client := r.dropTurnsLocked(target.same)
	var clearSeq uint64
	clearGoal := false
	if held {
		clearSeq, clearGoal = r.clearGoalLocked()
	}
	r.mu.Unlock()
	if client != nil {
		client.close()
	}
	go r.refreshDisplay(clearSeq, clearGoal)
	return nil
}

func (r *Relay) shownTurnLocked() *controlTurn {
	if r.callActive || r.turn == nil || !r.turn.named() || r.turn.call || !r.turnLiveLocked(r.now()) {
		return nil
	}
	return r.turn
}

func (r *Relay) refreshDisplay(clearSeq uint64, clearGoal bool) {
	if clearGoal {
		r.dispatchGoalClear(clearSeq)
	}
	r.goalMu.Lock()
	defer r.goalMu.Unlock()
	r.mu.Lock()
	t := r.shownTurnLocked()
	handler := r.goalHandler
	if t == nil || handler == nil || r.activeGoal != "" || r.displayTurn == t.id {
		r.mu.Unlock()
		return
	}
	id := t.id
	event := GoalEvent{Action: "set", Goal: t.task, Agent: t.agent, Turn: t.key()}
	r.mu.Unlock()
	if handler(event) != nil {
		return
	}
	r.mu.Lock()
	r.goalPresented = true
	r.displayTurn = id
	gone := r.shownTurnLocked() == nil
	if gone {
		r.goalSeq++
	}
	seq := r.goalSeq
	r.mu.Unlock()
	if gone {
		go r.dispatchGoalClear(seq)
	}
}

func (r *Relay) handleHTTPTurn(conn net.Conn, br *bufio.Reader) {
	defer func() { _ = conn.Close() }()
	raw, ok := r.readPostBody(conn, br, turnMaxBodyBytes)
	if !ok {
		return
	}
	refuse := func(status string, refusal attachErrorResponse) {
		writeHTTPJSON(conn, status, turnResponse{attachErrorResponse: &refusal})
	}
	var cmd turnCommand
	if json.Unmarshal(raw, &cmd) != nil || !validTurnID(cmd.Turn) {
		refuse("400 Bad Request", attachErrorResponse{Error: "bad_request"})
		return
	}
	if cmd.Op == "release" {
		writeHTTPJSON(conn, "200 OK", turnResponse{OK: true, Released: r.releaseTurn(cmd.Turn)})
		return
	}
	remoteIP, _ := extractRemoteAddr(conn.RemoteAddr())
	req := newTurnRequest(cmd.Turn, cmd.Agent, cmd.Task, cmd.Call, OwnerMac, remoteIP)
	if cmd.Op != "take" || req.agent == "" {
		refuse("400 Bad Request", attachErrorResponse{Error: "bad_request"})
		return
	}
	now := r.now()
	r.mu.Lock()
	if denial := r.attachDenialLocked(&req); denial != "" {
		r.mu.Unlock()
		refuse("409 Conflict", attachErrorResponse{Error: denial})
		return
	}
	changed, refusal := r.claimTurnLocked(req, now)
	if refusal != nil {
		r.mu.Unlock()
		refuse("409 Conflict", *refusal)
		return
	}
	var stale *attachClient
	var clearSeq uint64
	clearGoal := false
	if changed {
		stale = r.attached
		r.attached = nil
		clearSeq, clearGoal = r.clearGoalLocked()
	}
	holder := r.turn.holder()
	r.mu.Unlock()
	if stale != nil {
		stale.close()
	}
	go r.refreshDisplay(clearSeq, clearGoal)
	writeHTTPJSON(conn, "200 OK", turnResponse{OK: true, Turn: holder})
}
