package proxy

import (
	"bufio"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http/httputil"
	"net/netip"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	goalMaxBodyBytes = 4096
	goalMaxRunes     = 120
	goalMaxUTF8Bytes = 240
)

var (
	ErrInvalidGoal   = errors.New("invalid_goal")
	ErrSensitiveGoal = errors.New("sensitive_goal")
)

type GoalEvent struct {
	Action   string `json:"action"`
	Goal     string `json:"goal"`
	IsUpdate bool   `json:"is_update"`
	Agent    string `json:"agent,omitempty"`
	Turn     string `json:"turn,omitempty"`
}

func (GoalEvent) String() string   { return "GoalEvent(redacted)" }
func (GoalEvent) GoString() string { return "GoalEvent(redacted)" }

type GoalHandlerFunc func(GoalEvent) error

type GoalRequest struct {
	Goal  string `json:"goal"`
	Clear bool   `json:"clear"`
}

type goalSuccessResponse struct {
	OK            bool   `json:"ok"`
	Shown         bool   `json:"shown,omitempty"`
	Updated       bool   `json:"updated,omitempty"`
	Cleared       bool   `json:"cleared,omitempty"`
	Suppressed    string `json:"suppressed,omitempty"`
	Footprint     uint64 `json:"footprint"`
	PeakFootprint uint64 `json:"peak_footprint"`
}

type goalErrorResponse struct {
	OK            bool   `json:"ok"`
	Error         string `json:"error"`
	Owner         string `json:"owner,omitempty"`
	Footprint     uint64 `json:"footprint"`
	PeakFootprint uint64 `json:"peak_footprint"`
}

var (
	goalSensitivePatterns = []*regexp.Regexp{
		regexp.MustCompile(`(?i)-----begin\s+(?:[a-z0-9 ]+\s+)?private\s+key-----`),
		regexp.MustCompile(`(?:^|[^A-Za-z0-9_-])sk-(?:proj-|ant-|live-|test-)?[A-Za-z0-9_-]{16,}(?:$|[^A-Za-z0-9_-])`),
		regexp.MustCompile(`(?:^|[^A-Za-z0-9_])(?:ghp_[A-Za-z0-9]{20,}|gho_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,})(?:$|[^A-Za-z0-9_])`),
		regexp.MustCompile(`(?i)(?:^|[^A-Za-z0-9])bearer\s+[A-Za-z0-9._-]{16,}`),
		regexp.MustCompile(`(?:^|[^A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}(?:$|[^A-Za-z0-9_-])`),
		regexp.MustCompile(`(?:비밀\s*번호|패스워드|비번|암호|인증\s*번호|인증\s*코드|보안\s*코드|보안\s*번호|핀\s*번호)(?:\s*(?:은|는|이|가|을|를))?\s*(?:[:=]|is)?\s*(?:\d{3,}|[A-Za-z0-9!@#$%^&*_.-]*\d[A-Za-z0-9!@#$%^&*_.-]*)`),
		regexp.MustCompile(`(?:비밀\s*번호|패스워드|비번|암호)(?:\s*(?:은|는)|\s*(?:[:=]|is))\s*[A-Za-z][A-Za-z!@#$%^&*_.-]{3,}`),
		regexp.MustCompile(`(?:^|\D)\d{4,8}\s*(?:이|가)?\s*(?:비밀\s*번호|패스워드|비번|암호|인증\s*번호|인증\s*코드|보안\s*코드|핀\s*번호)`),
		regexp.MustCompile(`(?i)(?:^|[^a-z0-9])(?:password|passwd|passcode)(?:\s*(?:is|was|[:=]|은|는)\s*['"]?[A-Za-z0-9!@#$%^&*_.-]{3,}['"]?|\s+[A-Za-z0-9!@#$%^&*_.-]*[\d!@#$%^&*][A-Za-z0-9!@#$%^&*_.-]*)`),
		regexp.MustCompile(`(?i)(?:^|[^a-z0-9])(?:otp|cvv|cvc|pin)(?:\s*(?:code|number|번호))?\s*(?:is|는|은|[:=-])?\s*\d{3,8}(?:$|\D)`),
		regexp.MustCompile(`(?i)(?:^|[^a-z0-9])(?:secret|security|verification|one[- ]?time)\s*(?:pass)?code\s*(?:is|는|은|[:=-])?\s*[A-Za-z0-9-]{3,}`),
	}
	goalKoreanIDPattern    = regexp.MustCompile(`(?:^|\D)(\d{6})[\s-]?([1-8]\d{6})(?:$|\D)`)
	goalCardCandidateRegex = regexp.MustCompile(`(?:^|\D)\d(?:[ -]?\d){12,18}(?:$|\D)`)
	goalBareCodePattern    = regexp.MustCompile(`^\d{4,8}$`)
)

func hasValidKoreanID(text string) bool {
	matches := goalKoreanIDPattern.FindAllStringSubmatch(text, -1)
	for _, m := range matches {
		if len(m) != 3 {
			continue
		}
		front := m[1]
		back := m[2]
		yy, err1 := strconv.Atoi(front[0:2])
		mm, err2 := strconv.Atoi(front[2:4])
		dd, err3 := strconv.Atoi(front[4:6])
		gender := int(back[0] - '0')
		if err1 != nil || err2 != nil || err3 != nil || mm < 1 || mm > 12 || dd < 1 {
			continue
		}
		century := 1900
		if gender == 3 || gender == 4 || gender == 7 || gender == 8 {
			century = 2000
		}
		year := century + yy
		isLeap := (year%4 == 0 && year%100 != 0) || year%400 == 0
		maxDay := 31
		switch mm {
		case 2:
			if isLeap {
				maxDay = 29
			} else {
				maxDay = 28
			}
		case 4, 6, 9, 11:
			maxDay = 30
		}
		if dd <= maxDay {
			return true
		}
	}
	return false
}

func isPlausibleCardPrefix(digits []int) bool {
	if len(digits) == 0 {
		return false
	}
	first := digits[0]
	if first == 3 || first == 4 || first == 5 || first == 6 || first == 9 {
		return true
	}
	if first == 2 && len(digits) >= 4 {
		p4 := digits[0]*1000 + digits[1]*100 + digits[2]*10 + digits[3]
		return p4 >= 2221 && p4 <= 2720
	}
	return false
}

func passesLuhn(digits []int) bool {
	if len(digits) < 13 || len(digits) > 19 {
		return false
	}
	sum := 0
	for i := 0; i < len(digits); i++ {
		d := digits[len(digits)-1-i]
		if i%2 == 1 {
			d *= 2
			if d > 9 {
				d -= 9
			}
		}
		sum += d
	}
	return sum%10 == 0
}

func hasSensitiveCard(text string) bool {
	for _, raw := range goalCardCandidateRegex.FindAllString(text, -1) {
		trimmed := strings.TrimFunc(raw, func(r rune) bool { return !unicode.IsDigit(r) })
		if strings.Contains(trimmed, "-") && strings.Contains(trimmed, " ") {
			continue
		}
		var digits []int
		for _, r := range trimmed {
			if unicode.IsDigit(r) {
				digits = append(digits, int(r-'0'))
			}
		}
		if isPlausibleCardPrefix(digits) && passesLuhn(digits) {
			return true
		}
	}
	return false
}

func ContainsSensitiveGoalData(text string) bool {
	trimmed := strings.TrimSpace(text)
	if goalBareCodePattern.MatchString(trimmed) {
		return true
	}
	for _, re := range goalSensitivePatterns {
		if re.MatchString(trimmed) {
			return true
		}
	}
	if hasValidKoreanID(trimmed) || hasSensitiveCard(trimmed) {
		return true
	}
	return false
}

func boundedGoalText(text string, maxRunes, maxBytes int) string {
	var b strings.Builder
	runes := 0
	for _, r := range text {
		sz := utf8.RuneLen(r)
		if runes+1 > maxRunes || b.Len()+sz > maxBytes {
			break
		}
		b.WriteRune(r)
		runes++
	}
	return strings.TrimSpace(b.String())
}

func SanitizeGoal(raw string) (string, error) {
	if ContainsSensitiveGoalData(raw) {
		return "", ErrSensitiveGoal
	}
	clean := sanitizeSingleLine(raw)
	if clean == "" {
		return "", ErrInvalidGoal
	}
	if ContainsSensitiveGoalData(clean) {
		return "", ErrSensitiveGoal
	}
	clean = boundedGoalText(clean, goalMaxRunes, goalMaxUTF8Bytes)
	if clean == "" {
		return "", ErrInvalidGoal
	}
	return clean, nil
}

func (r *Relay) SetGoalHandler(fn GoalHandlerFunc) {
	r.mu.Lock()
	r.goalHandler = fn
	r.mu.Unlock()
}

func (r *Relay) SetCallActive(active bool) {
	r.mu.Lock()
	r.callActive = active
	var seq uint64
	shouldClear := false
	if active {
		seq, shouldClear = r.clearGoalLocked()
	}
	r.mu.Unlock()
	go r.refreshDisplay(seq, shouldClear)
}

func (r *Relay) clearGoalLocked() (uint64, bool) {
	if r.activeGoal == "" && !r.goalPresented && r.displayTurn == "" {
		return 0, false
	}
	r.activeGoal = ""
	r.goalOwnerIP = netip.Addr{}
	r.goalSeq++
	return r.goalSeq, true
}

func (r *Relay) dispatchGoalClear(seq uint64) {
	r.goalMu.Lock()
	defer r.goalMu.Unlock()
	r.mu.Lock()
	t := r.shownTurnLocked()
	shown := t != nil && t.id == r.displayTurn
	if r.activeGoal != "" || shown || (!r.goalPresented && r.displayTurn == "") {
		r.mu.Unlock()
		return
	}
	_ = seq
	handler := r.goalHandler
	r.mu.Unlock()
	if handler != nil {
		if err := handler(GoalEvent{Action: "clear"}); err == nil {
			r.mu.Lock()
			if r.activeGoal == "" {
				r.goalPresented = false
				r.displayTurn = ""
			}
			r.mu.Unlock()
		}
	}
}

func (r *Relay) readPostBody(conn net.Conn, br *bufio.Reader, limit int64) ([]byte, bool) {
	var token string
	var contentLengthStr string
	hasContentLength := false
	duplicateContentLength := false
	var transferEncoding string
	hasTransferEncoding := false

	for i := 0; i < 64; i++ {
		hdr, err := readBoundedLine(br, handshakeReadLimit)
		if err != nil {
			return nil, false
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
		return nil, false
	case peerAuthUnauthorized:
		writeHTTPJSON(conn, "401 Unauthorized", map[string]string{"error": "unauthorized"})
		return nil, false
	case peerAuthOK:
	}

	var rawBody []byte
	if hasTransferEncoding {
		if hasContentLength || !strings.EqualFold(transferEncoding, "chunked") {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "400 Bad Request", goalErrorResponse{
				OK: false, Error: "unsupported_transfer_encoding", Footprint: fp, PeakFootprint: peak,
			})
			return nil, false
		}
		var err error
		rawBody, err = io.ReadAll(io.LimitReader(httputil.NewChunkedReader(br), limit+1))
		if err != nil {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "400 Bad Request", goalErrorResponse{
				OK: false, Error: "bad_request", Footprint: fp, PeakFootprint: peak,
			})
			return nil, false
		}
		if int64(len(rawBody)) > limit {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "413 Payload Too Large", goalErrorResponse{
				OK: false, Error: "payload_too_large", Footprint: fp, PeakFootprint: peak,
			})
			return nil, false
		}
	} else if hasContentLength {
		if duplicateContentLength {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "400 Bad Request", goalErrorResponse{
				OK: false, Error: "invalid_content_length", Footprint: fp, PeakFootprint: peak,
			})
			return nil, false
		}
		cl, err := strconv.ParseInt(contentLengthStr, 10, 64)
		if err != nil || cl < 0 {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "400 Bad Request", goalErrorResponse{
				OK: false, Error: "invalid_content_length", Footprint: fp, PeakFootprint: peak,
			})
			return nil, false
		}
		if cl > limit {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "413 Payload Too Large", goalErrorResponse{
				OK: false, Error: "payload_too_large", Footprint: fp, PeakFootprint: peak,
			})
			return nil, false
		}
		if cl == 0 {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "400 Bad Request", goalErrorResponse{
				OK: false, Error: "empty_body", Footprint: fp, PeakFootprint: peak,
			})
			return nil, false
		}
		rawBody = make([]byte, cl)
		if _, err := io.ReadFull(br, rawBody); err != nil {
			return nil, false
		}
	} else {
		fp, peak := r.readMemoryStats()
		writeHTTPJSON(conn, "411 Length Required", goalErrorResponse{
			OK: false, Error: "length_required", Footprint: fp, PeakFootprint: peak,
		})
		return nil, false
	}
	return rawBody, true
}

func (r *Relay) handleHTTPGoal(conn net.Conn, br *bufio.Reader) {
	defer func() { _ = conn.Close() }()
	rawBody, ok := r.readPostBody(conn, br, goalMaxBodyBytes)
	if !ok {
		return
	}

	var parsed GoalRequest
	if err := json.Unmarshal(rawBody, &parsed); err != nil {
		fp, peak := r.readMemoryStats()
		writeHTTPJSON(conn, "400 Bad Request", goalErrorResponse{
			OK: false, Error: "invalid_json", Footprint: fp, PeakFootprint: peak,
		})
		return
	}

	isClear := parsed.Clear || strings.TrimSpace(parsed.Goal) == ""
	var cleanGoal string
	if !isClear {
		var err error
		cleanGoal, err = SanitizeGoal(parsed.Goal)
		if err != nil {
			fp, peak := r.readMemoryStats()
			writeHTTPJSON(conn, "400 Bad Request", goalErrorResponse{
				OK: false, Error: err.Error(), Footprint: fp, PeakFootprint: peak,
			})
			return
		}
	}

	remoteIP, hasIP := extractRemoteAddr(conn.RemoteAddr())
	_ = conn.SetDeadline(time.Now().Add(notifyDeliveryTimeout))

	r.goalMu.Lock()
	defer r.goalMu.Unlock()

	r.mu.Lock()
	if r.closing {
		r.mu.Unlock()
		return
	}
	if r.controlPaused {
		r.mu.Unlock()
		fp, peak := r.readMemoryStats()
		writeHTTPJSON(conn, "409 Conflict", goalErrorResponse{
			OK: false, Error: "control_paused", Footprint: fp, PeakFootprint: peak,
		})
		return
	}
	if r.attached == nil {
		r.mu.Unlock()
		fp, peak := r.readMemoryStats()
		writeHTTPJSON(conn, "409 Conflict", goalErrorResponse{
			OK: false, Error: "not_owner", Footprint: fp, PeakFootprint: peak,
		})
		return
	}
	if r.attached.owner != OwnerMac || !hasIP || r.turn == nil || r.turn.remoteIP != remoteIP {
		owner := r.attached.owner
		r.mu.Unlock()
		fp, peak := r.readMemoryStats()
		writeHTTPJSON(conn, "409 Conflict", goalErrorResponse{
			OK: false, Error: "busy", Owner: owner, Footprint: fp, PeakFootprint: peak,
		})
		return
	}
	handler := r.goalHandler
	var agent, turn string
	if t := r.shownTurnLocked(); t != nil {
		agent = t.agent
		turn = t.key()
		r.displayTurn = t.id
	}
	if isClear {
		needsClear := r.activeGoal != "" || r.goalPresented
		r.activeGoal = ""
		r.goalOwnerIP = netip.Addr{}
		r.goalSeq++
		r.mu.Unlock()
		if needsClear && handler != nil {
			if err := handler(GoalEvent{Action: "clear", Agent: agent, Turn: turn}); err != nil {
				fp, peak := r.readMemoryStats()
				writeHTTPJSON(conn, "500 Internal Server Error", goalErrorResponse{
					OK: false, Error: err.Error(), Footprint: fp, PeakFootprint: peak,
				})
				return
			}
			r.mu.Lock()
			if r.activeGoal == "" {
				r.goalPresented = false
			}
			r.mu.Unlock()
		}
		fp, peak := r.readMemoryStats()
		writeHTTPJSON(conn, "200 OK", goalSuccessResponse{
			OK: true, Cleared: true, Footprint: fp, PeakFootprint: peak,
		})
		return
	}
	if r.callActive {
		needsClear := r.activeGoal != "" || r.goalPresented
		r.activeGoal = ""
		r.goalOwnerIP = netip.Addr{}
		r.goalSeq++
		r.mu.Unlock()
		if needsClear && handler != nil {
			if err := handler(GoalEvent{Action: "clear"}); err == nil {
				r.mu.Lock()
				if r.activeGoal == "" {
					r.goalPresented = false
				}
				r.mu.Unlock()
			}
		}
		fp, peak := r.readMemoryStats()
		writeHTTPJSON(conn, "200 OK", goalSuccessResponse{
			OK: true, Shown: false, Suppressed: "call_active", Footprint: fp, PeakFootprint: peak,
		})
		return
	}
	if handler == nil {
		r.mu.Unlock()
		fp, peak := r.readMemoryStats()
		writeHTTPJSON(conn, "503 Service Unavailable", goalErrorResponse{
			OK: false, Error: "goal_unavailable", Footprint: fp, PeakFootprint: peak,
		})
		return
	}
	isUpdate := r.goalPresented
	prevGoal := r.activeGoal
	prevOwner := r.goalOwnerIP
	r.activeGoal = cleanGoal
	r.goalOwnerIP = remoteIP
	r.goalSeq++
	seq := r.goalSeq
	r.mu.Unlock()

	err := handler(GoalEvent{Action: "set", Goal: cleanGoal, IsUpdate: isUpdate, Agent: agent, Turn: turn})
	fp, peak := r.readMemoryStats()
	if err != nil {
		r.mu.Lock()
		if r.goalSeq == seq {
			r.activeGoal = prevGoal
			r.goalOwnerIP = prevOwner
		}
		r.mu.Unlock()
		writeHTTPJSON(conn, "500 Internal Server Error", goalErrorResponse{
			OK: false, Error: err.Error(), Footprint: fp, PeakFootprint: peak,
		})
		return
	}
	r.mu.Lock()
	r.goalPresented = true
	if r.activeGoal == "" {
		r.mu.Unlock()
		_ = handler(GoalEvent{Action: "clear"})
		r.mu.Lock()
		if r.activeGoal == "" {
			r.goalPresented = false
		}
	}
	r.mu.Unlock()
	writeHTTPJSON(conn, "200 OK", goalSuccessResponse{
		OK: true, Shown: true, Updated: isUpdate, Footprint: fp, PeakFootprint: peak,
	})
}

type ActivityPushTokens struct {
	Environment      string `json:"environment"`
	BundleID         string `json:"bundle_id"`
	PushToStartToken string `json:"push_to_start_token,omitempty"`
	ActivityToken    string `json:"activity_push_token,omitempty"`
	ActivityID       string `json:"activity_id,omitempty"`
	UpdatedAtEpoch   int64  `json:"updated_at_epoch,omitempty"`
}

func (ActivityPushTokens) String() string   { return "ActivityPushTokens(redacted)" }
func (ActivityPushTokens) GoString() string { return "ActivityPushTokens(redacted)" }

type activityTokensResponse struct {
	Environment      string `json:"environment"`
	BundleID         string `json:"bundle_id"`
	PushToStartToken string `json:"push_to_start_token,omitempty"`
	ActivityToken    string `json:"activity_push_token,omitempty"`
	ActivityID       string `json:"activity_id,omitempty"`
	CallActive       bool   `json:"call_active"`
	ControlPaused    bool   `json:"control_paused"`
	Owner            string `json:"owner,omitempty"`
}

type activityEndTokensResponse struct {
	Error         string `json:"error"`
	Environment   string `json:"environment,omitempty"`
	BundleID      string `json:"bundle_id,omitempty"`
	ActivityToken string `json:"activity_push_token,omitempty"`
	ActivityID    string `json:"activity_id,omitempty"`
}

func isValidHexPushToken(tok string) bool {
	if tok == "" {
		return true
	}
	if len(tok) < 32 || len(tok) > 512 || len(tok)%2 != 0 {
		return false
	}
	for i := 0; i < len(tok); i++ {
		c := tok[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
			return false
		}
	}
	return true
}

func isValidBundleID(id string) bool {
	if len(id) == 0 || len(id) > 255 {
		return false
	}
	for _, r := range id {
		if unicode.IsControl(r) || unicode.IsSpace(r) {
			return false
		}
	}
	return true
}

func activityHash(token string) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(token)))
}

func (r *Relay) SetActivityPushTokens(tokens ActivityPushTokens) error {
	env := strings.TrimSpace(strings.ToLower(tokens.Environment))
	if env != "" && env != "sandbox" && env != "production" {
		return ErrProtocol
	}
	bundleID := strings.TrimSpace(tokens.BundleID)
	if bundleID != "" && !isValidBundleID(bundleID) {
		return ErrProtocol
	}
	startTok := strings.ToLower(strings.TrimSpace(tokens.PushToStartToken))
	actTok := strings.ToLower(strings.TrimSpace(tokens.ActivityToken))
	if !isValidHexPushToken(startTok) || !isValidHexPushToken(actTok) {
		return ErrProtocol
	}
	actID := sanitizeSingleLine(tokens.ActivityID)
	if len(actID) > 128 {
		actID = actID[:128]
	}
	r.mu.Lock()
	if r.endedActivity != "" && actTok != "" && activityHash(actTok) == r.endedActivity {
		actTok, actID = r.activityTokens.ActivityToken, r.activityTokens.ActivityID
	}
	r.activityTokens = ActivityPushTokens{
		Environment:      env,
		BundleID:         bundleID,
		PushToStartToken: startTok,
		ActivityToken:    actTok,
		ActivityID:       actID,
		UpdatedAtEpoch:   r.now().Unix(),
	}
	r.mu.Unlock()
	return nil
}

func (r *Relay) handleHTTPActivityTokens(conn net.Conn, br *bufio.Reader) {
	defer func() { _ = conn.Close() }()
	var token, ended string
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
		if strings.EqualFold(strings.TrimSpace(name), "X-Ended-Activity") {
			ended = strings.TrimSpace(value)
		} else if strings.EqualFold(strings.TrimSpace(name), "Authorization") {
			v := strings.TrimSpace(value)
			if rest, ok := strings.CutPrefix(v, "Bearer "); ok {
				token = strings.TrimSpace(rest)
			} else if rest, ok := strings.CutPrefix(v, "DPoP "); ok {
				token = strings.TrimSpace(rest)
			}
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

	remoteIP, hasIP := extractRemoteAddr(conn.RemoteAddr())
	r.mu.Lock()
	paused := r.controlPaused
	callActive := r.callActive
	attached := r.attached
	owns := attached != nil && attached.owner == OwnerMac && hasIP && r.turn != nil && r.turn.remoteIP == remoteIP
	if owns && r.turn.call {
		paused = false
	}
	if ended != "" && r.activityTokens.ActivityToken != "" && activityHash(r.activityTokens.ActivityToken) == ended {
		r.endedActivity = ended
		r.activityTokens.ActivityToken = ""
		r.activityTokens.ActivityID = ""
	}
	tokens := r.activityTokens
	r.mu.Unlock()

	if paused || attached == nil {
		reason := "not_owner"
		if paused {
			reason = "control_paused"
		}
		writeHTTPJSON(conn, "409 Conflict", activityEndTokensResponse{
			Error:         reason,
			Environment:   tokens.Environment,
			BundleID:      tokens.BundleID,
			ActivityToken: tokens.ActivityToken,
			ActivityID:    tokens.ActivityID,
		})
		return
	}
	if !owns {
		writeHTTPJSON(conn, "409 Conflict", map[string]string{"error": "busy", "owner": attached.owner})
		return
	}

	writeHTTPJSON(conn, "200 OK", activityTokensResponse{
		Environment:      tokens.Environment,
		BundleID:         tokens.BundleID,
		PushToStartToken: tokens.PushToStartToken,
		ActivityToken:    tokens.ActivityToken,
		ActivityID:       tokens.ActivityID,
		CallActive:       callActive,
		ControlPaused:    paused,
		Owner:            attached.owner,
	})
}
