package proxy

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"testing"
	"time"
)

func sendGoalHTTP(t *testing.T, relay *Relay, remoteIP, token, body string) (string, map[string]any) {
	t.Helper()
	return sendPost(t, relay, "/proxy/goal", remoteIP, token, body)
}

func sendPost(t *testing.T, relay *Relay, path, remoteIP, token, body string) (string, map[string]any) {
	t.Helper()
	server, client := net.Pipe()
	defer func() { _ = client.Close() }()
	go relay.handleConn(&spoofedAddrConn{Conn: server, remote: &net.TCPAddr{IP: net.ParseIP(remoteIP), Port: 54321}})

	var req strings.Builder
	req.WriteString("POST " + path + " HTTP/1.1\r\n")
	req.WriteString("Host: 100.64.0.1:49202\r\n")
	if token != "" {
		req.WriteString("Authorization: Bearer " + token + "\r\n")
	}
	req.WriteString("Content-Type: application/json\r\n")
	req.WriteString(fmt.Sprintf("Content-Length: %d\r\n", len(body)))
	req.WriteString("\r\n")
	req.WriteString(body)
	if _, err := io.WriteString(client, req.String()); err != nil {
		t.Fatalf("write goal request: %v", err)
	}
	raw, err := io.ReadAll(client)
	if err != nil {
		t.Fatalf("read goal response: %v", err)
	}
	parts := strings.SplitN(string(raw), "\r\n\r\n", 2)
	if len(parts) != 2 {
		t.Fatalf("malformed http response: %q", string(raw))
	}
	statusLine := strings.SplitN(parts[0], "\r\n", 2)[0]
	var payload map[string]any
	if err := json.Unmarshal([]byte(strings.TrimSpace(parts[1])), &payload); err != nil {
		t.Fatalf("decode json %q: %v", parts[1], err)
	}
	return statusLine, payload
}

type recordedGoals struct {
	mu     sync.Mutex
	events []GoalEvent
}

func (g *recordedGoals) record(ev GoalEvent) error {
	g.mu.Lock()
	g.events = append(g.events, ev)
	g.mu.Unlock()
	return nil
}

func (g *recordedGoals) snapshot() []GoalEvent {
	g.mu.Lock()
	defer g.mu.Unlock()
	out := make([]GoalEvent, len(g.events))
	copy(out, g.events)
	return out
}

func (g *recordedGoals) waitCount(t *testing.T, want int) []GoalEvent {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		snap := g.snapshot()
		if len(snap) >= want {
			return snap
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %d goal events, got %v", want, g.snapshot())
	return nil
}

func TestGoalOwnershipUpdateClearAndAutoClearOnDisconnect(t *testing.T) {
	relay, _, cleanup := newAttachTestRelay(t)
	defer cleanup()

	macA := "100.64.0.10"
	macB := "100.64.0.20"
	tokA := authorizeAndClaim(t, relay, macA)
	tokB := authorizeAndClaim(t, relay, macB)

	rec := &recordedGoals{}
	relay.SetGoalHandler(rec.record)

	status, body := sendGoalHTTP(t, relay, macA, tokA, `{"goal":"Check weather"}`)
	if !strings.Contains(status, "409") || body["error"] != "not_owner" {
		t.Fatalf("unattached mac should get 409 not_owner, got %s %v", status, body)
	}

	macConn, _, line := startAttach(t, relay.handleConn, macA, tokA)
	if !strings.Contains(line, `"server_rsd_port"`) {
		t.Fatalf("macA attach failed: %q", line)
	}

	status, body = sendGoalHTTP(t, relay, macB, tokB, `{"goal":"Steal goal"}`)
	if !strings.Contains(status, "409") || body["error"] != "busy" || body["owner"] != OwnerMac {
		t.Fatalf("non-owner macB should get 409 busy:mac, got %s %v", status, body)
	}

	status, body = sendGoalHTTP(t, relay, macA, tokA, `{"goal":"Open Weather app"}`)
	if !strings.Contains(status, "200") || body["shown"] != true || body["updated"] != nil {
		t.Fatalf("first goal set failed: %s %v", status, body)
	}

	status, body = sendGoalHTTP(t, relay, macA, tokA, `{"goal":"Read Seoul forecast"}`)
	if !strings.Contains(status, "200") || body["shown"] != true || body["updated"] != true {
		t.Fatalf("second goal update failed: %s %v", status, body)
	}

	_ = macConn.Close()
	events := rec.waitCount(t, 3)
	if events[0] != (GoalEvent{Action: "set", Goal: "Open Weather app", IsUpdate: false}) {
		t.Fatalf("unexpected event[0]: %+v", events[0])
	}
	if events[1] != (GoalEvent{Action: "set", Goal: "Read Seoul forecast", IsUpdate: true}) {
		t.Fatalf("unexpected event[1]: %+v", events[1])
	}
	if events[2].Action != "clear" {
		t.Fatalf("disconnect must clear goal, got %+v", events[2])
	}
}

func TestGoalSuppressedDuringCallAndClearedOnPause(t *testing.T) {
	relay, _, cleanup := newAttachTestRelay(t)
	defer cleanup()

	macA := "100.64.0.10"
	tokA := authorizeAndClaim(t, relay, macA)
	rec := &recordedGoals{}
	relay.SetGoalHandler(rec.record)

	macConn, _, _ := startAttach(t, relay.handleConn, macA, tokA)
	defer func() { _ = macConn.Close() }()

	status, _ := sendGoalHTTP(t, relay, macA, tokA, `{"goal":"Open Notes"}`)
	if !strings.Contains(status, "200") {
		t.Fatalf("expected 200, got %s", status)
	}

	relay.SetCallActive(true)
	events := rec.waitCount(t, 2)
	if events[1].Action != "clear" {
		t.Fatalf("call start must clear active mac goal, got %+v", events[1])
	}

	status, body := sendGoalHTTP(t, relay, macA, tokA, `{"goal":"During call"}`)
	if !strings.Contains(status, "200") || body["suppressed"] != "call_active" {
		t.Fatalf("goal during active call must be suppressed, got %s %v", status, body)
	}
	if len(rec.snapshot()) != 2 {
		t.Fatalf("suppressed goal must not invoke handler, got %+v", rec.snapshot())
	}

	relay.SetCallActive(false)
	status, _ = sendGoalHTTP(t, relay, macA, tokA, `{"goal":"After call"}`)
	if !strings.Contains(status, "200") {
		t.Fatalf("goal after call ended failed: %s", status)
	}

	relay.SetControlPaused(true)
	events = rec.waitCount(t, 4)
	if events[3].Action != "clear" {
		t.Fatalf("pause must clear active goal, got %+v", events[3])
	}

	status, body = sendGoalHTTP(t, relay, macA, tokA, `{"goal":"While paused"}`)
	if !strings.Contains(status, "409") || body["error"] != "control_paused" {
		t.Fatalf("goal while paused should return 409 control_paused, got %s %v", status, body)
	}
}

func TestGoalRejectsSensitiveData(t *testing.T) {
	relay, _, cleanup := newAttachTestRelay(t)
	defer cleanup()

	macA := "100.64.0.10"
	tokA := authorizeAndClaim(t, relay, macA)
	rec := &recordedGoals{}
	relay.SetGoalHandler(rec.record)

	macConn, _, _ := startAttach(t, relay.handleConn, macA, tokA)
	defer func() { _ = macConn.Close() }()

	rejected := []string{
		"482910",
		"1234",
		"비밀번호는 abcd1234",
		"인증번호 654321 입력",
		"password is hunter2!",
		"OTP 992811",
		"sk-proj-" + "1234567890abcdef123456",
		"900101-1234567",
		"4532 0151 1283 0366",
	}
	for _, sample := range rejected {
		bodyJSON, _ := json.Marshal(GoalRequest{Goal: sample})
		status, body := sendGoalHTTP(t, relay, macA, tokA, string(bodyJSON))
		if !strings.Contains(status, "400") || body["error"] != "sensitive_goal" {
			t.Fatalf("sample %q must be rejected as sensitive_goal, got %s %v", sample, status, body)
		}
	}
	if len(rec.snapshot()) != 0 {
		t.Fatalf("sensitive goals must never reach handler, got %+v", rec.snapshot())
	}

	if _, err := SanitizeGoal("Check Seoul weather"); err != nil {
		t.Fatalf("benign goal rejected: %v", err)
	}
	_ = context.Background()
}

func TestGoalClearedOnRevokeAndActivityPushTokensEndpoint(t *testing.T) {
	relay, _, cleanup := newAttachTestRelay(t)
	defer cleanup()

	macA := "100.64.0.10"
	tokA := authorizeAndClaim(t, relay, macA)
	rec := &recordedGoals{}
	relay.SetGoalHandler(rec.record)

	startTok := strings.Repeat("ab", 32)
	actTok := strings.Repeat("cd", 32)
	if err := relay.SetActivityPushTokens(ActivityPushTokens{
		Environment:      "sandbox",
		BundleID:         "org.example.mobiledesk",
		PushToStartToken: startTok,
		ActivityToken:    actTok,
		ActivityID:       "act-1",
	}); err != nil {
		t.Fatalf("SetActivityPushTokens: %v", err)
	}
	if err := relay.SetActivityPushTokens(ActivityPushTokens{Environment: "invalid"}); err == nil {
		t.Fatal("invalid APNs environment must be rejected")
	}

	macConn, _, _ := startAttach(t, relay.handleConn, macA, tokA)
	defer func() { _ = macConn.Close() }()

	fetchTokens := func(ip, tok string) string { return fetchActivityTokens(relay, ip, tok) }

	if badAuth := fetchTokens(macA, "wrong-token"); !strings.Contains(badAuth, "401") {
		t.Fatalf("expected 401 on wrong token, got %q", badAuth)
	}
	if unallowed := fetchTokens("100.64.0.99", tokA); !strings.Contains(unallowed, "403") {
		t.Fatalf("expected 403 on unallowed peer, got %q", unallowed)
	}
	macB := "100.64.0.20"
	tokB := authorizeAndClaim(t, relay, macB)
	if busy := fetchTokens(macB, tokB); !strings.Contains(busy, "409") || !strings.Contains(busy, `"busy"`) {
		t.Fatalf("expected 409 busy for non-owner peer, got %q", busy)
	}

	raw := fetchTokens(macA, tokA)
	parts := strings.SplitN(raw, "\r\n\r\n", 2)
	if !strings.Contains(parts[0], "200") {
		t.Fatalf("expected 200 on /proxy/activity-tokens, got %q", parts[0])
	}
	var tokResp activityTokensResponse
	if err := json.Unmarshal([]byte(strings.TrimSpace(parts[1])), &tokResp); err != nil {
		t.Fatalf("decode activity tokens: %v", err)
	}
	if tokResp.Environment != "sandbox" || tokResp.PushToStartToken != startTok || tokResp.ActivityToken != actTok {
		t.Fatalf("unexpected activity tokens response: %+v", tokResp)
	}

	status, _ := sendGoalHTTP(t, relay, macA, tokA, `{"goal":"Open Calendar"}`)
	if !strings.Contains(status, "200") {
		t.Fatalf("expected 200, got %s", status)
	}
	if err := relay.RevokeMacPeer(macA); err != nil {
		t.Fatalf("RevokeMacPeer: %v", err)
	}
	events := rec.waitCount(t, 2)
	if events[1].Action != "clear" {
		t.Fatalf("RevokeMacPeer must clear active goal, got %+v", events[1])
	}
}

func fetchActivityTokens(relay *Relay, ip, tok string, headers ...string) string {
	s, c := net.Pipe()
	go relay.handleConn(&spoofedAddrConn{Conn: s, remote: &net.TCPAddr{IP: net.ParseIP(ip), Port: 54322}})
	_, _ = io.WriteString(c, "GET /proxy/activity-tokens HTTP/1.1\r\nHost: 100.64.0.1:49202\r\nAuthorization: Bearer "+strings.Join(append([]string{tok}, headers...), "\r\n")+"\r\n\r\n")
	out, _ := io.ReadAll(c)
	_ = c.Close()
	return string(out)
}

func TestEndedActivityTokenIsRetiredEvenWhileTheAppIsAsleep(t *testing.T) {
	relay, _, cleanup := newAttachTestRelay(t)
	defer cleanup()
	mac := "100.64.0.10"
	auth := authorizeAndClaim(t, relay, mac)
	start, old, next := strings.Repeat("ab", 32), strings.Repeat("cd", 32), strings.Repeat("ef", 32)
	publish := func(token, id string) {
		t.Helper()
		if err := relay.SetActivityPushTokens(ActivityPushTokens{PushToStartToken: start, ActivityToken: token, ActivityID: id}); err != nil {
			t.Fatal(err)
		}
	}
	publish(old, "first")
	ended := fmt.Sprintf("X-Ended-Activity: %x", sha256.Sum256([]byte(old)))
	fetchActivityTokens(relay, mac, "wrong", ended)
	if !strings.Contains(fetchActivityTokens(relay, mac, auth), old) {
		t.Fatal("an unauthenticated request retired the activity")
	}
	raw := fetchActivityTokens(relay, mac, auth, ended)
	if !strings.Contains(raw, "not_owner") || strings.Contains(raw, old) || strings.Contains(raw, "first") {
		t.Fatal("the disconnected owner still received the ended activity")
	}
	conn, _, _ := startAttach(t, relay.handleConn, mac, auth)
	defer conn.Close()
	publish(old, "first")
	raw = fetchActivityTokens(relay, mac, auth)
	if !strings.Contains(raw, start) || strings.Contains(raw, old) || strings.Contains(raw, "first") {
		t.Fatal("a delayed snapshot restored the ended activity or lost the start token")
	}
	publish(next, "second")
	publish(old, "first")
	raw = fetchActivityTokens(relay, mac, auth, ended)
	if !strings.Contains(raw, next) || !strings.Contains(raw, "second") {
		t.Fatal("a late acknowledgement retired the next activity")
	}
}

func TestActivityTokenToEndAGoalOutlivesTheControlConnection(t *testing.T) {
	relay, _, cleanup := newAttachTestRelay(t)
	defer cleanup()

	macA := "100.64.0.10"
	tokA := authorizeAndClaim(t, relay, macA)
	startTok := strings.Repeat("ab", 32)
	actTok := strings.Repeat("cd", 32)
	if err := relay.SetActivityPushTokens(ActivityPushTokens{
		Environment:      "sandbox",
		BundleID:         "org.example.mobiledesk",
		PushToStartToken: startTok,
		ActivityToken:    actTok,
		ActivityID:       "act-1",
	}); err != nil {
		t.Fatalf("SetActivityPushTokens: %v", err)
	}

	expect := func(reason string) {
		t.Helper()
		raw := fetchActivityTokens(relay, macA, tokA)
		head, body, _ := strings.Cut(raw, "\r\n\r\n")
		if !strings.Contains(head, "409") {
			t.Fatalf("expected 409 %s, got %q", reason, head)
		}
		var got map[string]any
		if err := json.Unmarshal([]byte(strings.TrimSpace(body)), &got); err != nil {
			t.Fatalf("decode %q: %v", body, err)
		}
		if got["error"] != reason || got["activity_push_token"] != actTok || got["activity_id"] != "act-1" ||
			got["environment"] != "sandbox" || got["bundle_id"] != "org.example.mobiledesk" {
			t.Fatalf("%s must carry what ends the activity, got %v", reason, got)
		}
		if strings.Contains(raw, startTok) {
			t.Fatalf("%s must not carry the push-to-start token", reason)
		}
	}
	refuse := func(ip, tok, reason string) {
		t.Helper()
		raw := fetchActivityTokens(relay, ip, tok)
		if !strings.Contains(raw, reason) || strings.Contains(raw, actTok) || strings.Contains(raw, startTok) {
			t.Fatalf("%s must not carry tokens, got %q", reason, raw)
		}
	}

	expect("not_owner")
	refuse(macA, "wrong-token", "unauthorized")
	refuse("100.64.0.99", tokA, "peer_not_allowed")

	macB := "100.64.0.20"
	tokB := authorizeAndClaim(t, relay, macB)
	macConn, _, _ := startAttach(t, relay.handleConn, macB, tokB)
	defer func() { _ = macConn.Close() }()
	refuse(macA, tokA, "busy")

	relay.SetControlPaused(true)
	expect("control_paused")
}

func authorizeAndClaim(t *testing.T, relay *Relay, ip string) string {
	t.Helper()
	if _, err := relay.AuthorizeMacPeer(ip, DefaultClaimTTL); err != nil {
		t.Fatalf("authorize %s: %v", ip, err)
	}
	server, client := net.Pipe()
	defer func() { _ = client.Close() }()
	go relay.handleConn(&spoofedAddrConn{Conn: server, remote: &net.TCPAddr{IP: net.ParseIP(ip), Port: 50000}})
	_, _ = io.WriteString(client, "POST /proxy/claim HTTP/1.1\r\nHost: 100.64.0.1:49202\r\n\r\n")
	raw, _ := io.ReadAll(client)
	parts := strings.SplitN(string(raw), "\r\n\r\n", 2)
	var resp claimResponse
	if err := json.Unmarshal([]byte(strings.TrimSpace(parts[1])), &resp); err != nil {
		t.Fatalf("decode claim: %v", err)
	}
	return resp.Token
}

func newAttachTestRelay(t *testing.T) (*Relay, func(), func()) {
	t.Helper()
	trustRaw := makeTestTrustRaw(t)
	innerA, innerB := net.Pipe()
	relay := NewRelay(func(ctx context.Context, port uint16) (net.Conn, error) {
		return innerA, nil
	}, nil)
	if err := relay.Configure(trustRaw, []uint16{49152}, nil); err != nil {
		t.Fatalf("configure: %v", err)
	}
	sess := &innerSession{
		id:     1,
		tls:    &TLSPSKConn{conn: innerB},
		info:   TunnelInfo{ClientAddress: "fd00::2", ServerAddress: "fd00::1", MTU: 16000, ServerRSDPort: 58783},
		opened: time.Now(),
		closed: make(chan struct{}),
	}
	relay.mu.Lock()
	relay.inner = sess
	relay.mu.Unlock()
	return relay, func() {}, func() {
		relay.Close()
		_ = innerA.Close()
		_ = innerB.Close()
	}
}

func makeTestTrustRaw(t *testing.T) []byte {
	t.Helper()
	raw, _, _, _, _ := makeTestTrust(t)
	return raw
}
