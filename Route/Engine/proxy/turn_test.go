package proxy

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"
)

const (
	firstMac  = "100.64.0.10"
	secondMac = "100.64.0.11"
)

type testAgent struct {
	t     *testing.T
	relay *Relay
	ip    string
	token string
	id    string
	name  string
	task  string
	call  bool
}

func newTestAgent(t *testing.T, relay *Relay, ip, token, name string) testAgent {
	return testAgent{t: t, relay: relay, ip: ip, token: token, id: "turn-" + name, name: name, task: "task of " + name}
}

func (a testAgent) request(op string) string {
	raw, err := json.Marshal(map[string]any{
		"op": op, "token": a.token, "turn": a.id, "agent": a.name, "task": a.task, "call": a.call,
	})
	if err != nil {
		a.t.Fatal(err)
	}
	return string(raw)
}

func (a testAgent) post(op string) map[string]any {
	a.t.Helper()
	_, reply := sendPost(a.t, a.relay, "/proxy/turn", a.ip, a.token, a.request(op))
	return reply
}

func (a testAgent) requireTurn() {
	a.t.Helper()
	if reply := a.post("take"); reply["ok"] != true {
		a.t.Fatalf("%s did not get the turn: %v", a.name, reply)
	}
}

func (a testAgent) requireRefused(reason string) map[string]any {
	a.t.Helper()
	reply := a.post("take")
	if reply["error"] != reason {
		a.t.Fatalf("expected %s for %s, got %v", reason, a.name, reply)
	}
	return reply
}

func (a testAgent) requireBusy(holder string) map[string]any {
	a.t.Helper()
	reply := a.requireRefused("busy")
	who, _ := reply["holder"].(map[string]any)
	if name, _ := who["agent"].(string); name != holder {
		a.t.Fatalf("expected %s to be told that %q is in control, got %v", a.name, holder, reply)
	}
	return reply
}

func (a testAgent) attach() (net.Conn, *bufio.Reader, string) {
	a.t.Helper()
	return sendAttach(a.t, a.relay.handleConn, a.ip, a.request("attach"))
}

func twoAgents(t *testing.T, secondIP string) (*Relay, func(time.Duration), testAgent, testAgent) {
	t.Helper()
	relay, _, elapsed := newOwnershipRelay(t)
	token := claimTestMac(t, relay, firstMac)
	secondToken := token
	if secondIP != firstMac {
		secondToken = claimTestMac(t, relay, secondIP)
	}
	return relay, func(d time.Duration) { elapsed.Add(int64(d)) },
		newTestAgent(t, relay, firstMac, token, "desk"), newTestAgent(t, relay, secondIP, secondToken, "mail")
}

func waitDetached(t *testing.T, relay *Relay) {
	t.Helper()
	waitForOwner(t, relay, "")
}

func TestTurnStaysBetweenCommandsUntilItIsReleased(t *testing.T) {
	relay, _, desk, mail := twoAgents(t, firstMac)
	desk.requireTurn()
	for range 2 {
		conn, br, line := desk.attach()
		requireAttached(t, line)
		requireEcho(t, conn, br, "command")
		_ = conn.Close()
		waitDetached(t, relay)
		mail.requireBusy("desk")
	}
	if reply := desk.post("release"); reply["released"] != true {
		t.Fatalf("unexpected release reply: %v", reply)
	}
	mail.requireTurn()
	if reply := desk.post("release"); reply["ok"] != true || reply["released"] != nil {
		t.Fatalf("releasing twice must not touch the next turn: %v", reply)
	}
	desk.requireBusy("mail")
}

func TestSecondAgentLearnsWhoIsInControlAndCannotCutIn(t *testing.T) {
	for name, ip := range map[string]string{"one Mac": firstMac, "two Macs": secondMac} {
		t.Run(name, func(t *testing.T) {
			relay, pass, desk, mail := twoAgents(t, ip)
			conn, br, line := desk.attach()
			requireAttached(t, line)
			pass(5 * time.Second)
			for range 2 {
				_, _, line = mail.attach()
				var refusal attachErrorResponse
				if err := json.Unmarshal([]byte(line), &refusal); err != nil {
					t.Fatal(err)
				}
				want := attachErrorResponse{Error: "busy", Owner: OwnerMac, Ahead: 1, Holder: &TurnHolder{
					Agent: "desk", Task: "task of desk", Since: 1700000000,
				}}
				if !reflect.DeepEqual(refusal, want) {
					t.Fatalf("unexpected refusal %s", line)
				}
				mail.requireBusy("desk")
				requireEcho(t, conn, br, "still in control")
			}
			status := relay.Status()
			if *status.Turn != (TurnHolder{Agent: "desk", Task: "task of desk", Since: 1700000000, Key: (&turnRequest{id: desk.id}).key()}) || status.Waiting != 1 {
				t.Fatal("the status does not show the turn")
			}
		})
	}
}

func TestProgramWithItsOwnNumberIsNotCutOffByAnotherOnTheSameMac(t *testing.T) {
	relay, pass, first, second := twoAgents(t, firstMac)
	first.name, second.name = "", ""
	conn, br, line := first.attach()
	requireAttached(t, line)
	if _, _, line := second.attach(); !strings.Contains(line, `"busy"`) {
		t.Fatalf("expected busy, got %q", line)
	}
	requireEcho(t, conn, br, "not cut off")
	if relay.Status().Waiting != 0 {
		t.Fatal("a command without a name must not hold a place in the line")
	}
	pass(attachStaleAfter)
	_, _, line = second.attach()
	requireAttached(t, line)
}

func TestWaitingAgentsGetTheirTurnsInOrder(t *testing.T) {
	relay, pass, desk, mail := twoAgents(t, secondMac)
	code := newTestAgent(t, relay, firstMac, desk.token, "code")
	desk.requireTurn()
	if ahead := mail.requireBusy("desk")["ahead"]; ahead != 1.0 {
		t.Fatalf("expected one ahead, got %v", ahead)
	}
	if ahead := code.requireBusy("desk")["ahead"]; ahead != 2.0 {
		t.Fatalf("expected two ahead, got %v", ahead)
	}
	desk.post("release")
	code.requireBusy("mail")
	mail.requireTurn()
	code.requireBusy("mail")
	mail.post("release")
	code.requireTurn()

	desk.requireBusy("code")
	mail.requireBusy("code")
	pass(turnWaiterTimeout - time.Second)
	mail.requireBusy("code")
	pass(time.Second)
	code.post("release")
	mail.requireTurn()
}

func TestLostAgentFreesThePhoneAfterAFixedTime(t *testing.T) {
	relay, pass, desk, mail := twoAgents(t, secondMac)
	desk.requireTurn()
	pass(turnStaleAfter - time.Second)
	mail.requireBusy("desk")
	desk.requireTurn()
	pass(turnStaleAfter - time.Second)
	mail.requireBusy("desk")

	conn, _, line := desk.attach()
	requireAttached(t, line)
	relay.mu.Lock()
	client := relay.attached
	relay.mu.Unlock()
	pass(turnStaleAfter - time.Second)
	if _, err := conn.Write([]byte{0, 0, 0, 0}); err != nil {
		t.Fatal(err)
	}
	limit := time.Now().Add(2 * time.Second)
	for client.lastSeen.Load() != relay.now().UnixNano() {
		if time.Now().After(limit) {
			t.Fatal("heartbeat was not recorded")
		}
		time.Sleep(time.Millisecond)
	}
	pass(turnStaleAfter - time.Second)
	mail.requireBusy("desk")
	pass(time.Second)
	if relay.Status().Turn != nil {
		t.Fatal("a lost agent must not be shown")
	}
	mail.requireTurn()
	desk.requireBusy("mail")
}

func TestAgentContinuesItsOldTurnWhenNobodyTookIt(t *testing.T) {
	relay, pass, desk, _ := twoAgents(t, firstMac)
	desk.requireTurn()
	pass(turnStaleAfter * 2)
	desk.requireTurn()
	if turn := relay.Status().Turn; turn == nil || turn.Since != 1700000000 {
		t.Fatal("expected the same turn to go on")
	}
}

func TestStopEndsOnlyTheTurnOfTheAgentInControl(t *testing.T) {
	relay, _, desk, mail := twoAgents(t, firstMac)
	_, br, line := desk.attach()
	requireAttached(t, line)
	mail.requireBusy("desk")
	if stopped, err := relay.StopControl(relay.Status().Turn.Key); err != nil || !stopped {
		t.Fatalf("expected a confirmed stop: %v", err)
	}
	if _, err := br.ReadByte(); err == nil {
		t.Fatal("expected the connection of the stopped agent to close")
	}
	desk.requireRefused("turn_stopped")
	if _, _, line := desk.attach(); line != `{"error":"turn_stopped"}` {
		t.Fatalf("expected a stopped turn, got %q", line)
	}
	mail.requireTurn()
	if relay.Status().ControlPaused {
		t.Fatal("stopping one agent must not pause all control")
	}
	mail.post("release")
	desk.id = "turn-desk-again"
	desk.requireTurn()
}

func TestPauseStaysOnAfterARestart(t *testing.T) {
	var saved []byte
	failing := false
	load := func() ([]byte, error) { return saved, nil }
	save := func(data []byte) error {
		if failing {
			return errors.New("locked")
		}
		saved = append([]byte(nil), data...)
		return nil
	}
	relay, _, desk, _ := twoAgents(t, firstMac)
	relay.SetPeerStore(load, save)
	_, _, line := startAttach(t, relay.handleConn, firstMac, desk.token)
	requireAttached(t, line)
	failing = true
	if stopped, err := relay.StopControl("unnamed"); stopped || !errors.Is(err, ErrStateNotSaved) || relay.Status().ControlPaused {
		t.Fatalf("a pause that was not saved must not look on: %v", err)
	}
	waitDetached(t, relay)
	failing = false
	if stopped, err := relay.StopControl("unnamed"); err != nil || stopped || relay.Status().ControlPaused {
		t.Fatalf("a late stop must not block all agents: %v", err)
	}
	_, _, line = startAttach(t, relay.handleConn, firstMac, desk.token)
	requireAttached(t, line)
	if stopped, err := relay.StopControl("unnamed"); err != nil || !stopped {
		t.Fatalf("expected a confirmed stop for an unnamed program: %v", err)
	}
	desk.requireRefused("control_paused")

	restarted, _, _ := newOwnershipRelay(t)
	restarted.SetPeerStore(load, save)
	desk.relay = restarted
	desk.requireRefused("control_paused")
	if err := restarted.SetControlPaused(false); err != nil {
		t.Fatal(err)
	}
	again, _, _ := newOwnershipRelay(t)
	again.SetPeerStore(load, save)
	desk.relay = again
	desk.requireTurn()
}

func TestCallComesFirstWithoutCuttingOffACommand(t *testing.T) {
	relay, _, desk, mail := twoAgents(t, secondMac)
	conn, br, line := desk.attach()
	requireAttached(t, line)
	mail.requireBusy("desk")
	relay.SetCallActive(true)
	if _, _, line := attachApp(t, relay); line != `{"error":"busy","owner":"mac"}` {
		t.Fatalf("expected the call to wait, got %q", line)
	}
	requireEcho(t, conn, br, "command finishes")
	_ = conn.Close()
	waitDetached(t, relay)

	reply := desk.requireRefused("busy")
	if who, _ := reply["holder"].(map[string]any); who["call"] != true {
		t.Fatalf("expected the call to go first, got %v", reply)
	}
	app, appReader, line := attachApp(t, relay)
	requireAttached(t, line)
	for _, agent := range []testAgent{desk, mail} {
		if who, _ := agent.requireRefused("busy")["holder"].(map[string]any); who["call"] != true {
			t.Fatal("expected to hear that a call is in control")
		}
	}
	requireEcho(t, app, appReader, "call goes on")
	_ = app.Close()
	waitDetached(t, relay)
	relay.SetCallActive(false)
	mail.requireBusy("desk")
	desk.requireTurn()
}

func TestCallMarkCountsOnlyDuringACall(t *testing.T) {
	relay, _, desk, mail := twoAgents(t, firstMac)
	mail.call = true
	desk.requireTurn()
	mail.requireBusy("desk")
	if err := relay.SetControlPaused(true); err != nil {
		t.Fatal(err)
	}
	mail.requireRefused("control_paused")
	relay.SetCallActive(true)
	mail.requireTurn()
	desk.requireRefused("control_paused")
	if _, _, line := mail.attach(); !strings.Contains(line, `"server_rsd_port"`) {
		t.Fatalf("expected the agent of the call to attach, got %q", line)
	}
	start, previous, current := strings.Repeat("ab", 32), strings.Repeat("cd", 32), strings.Repeat("ef", 32)
	ended := "X-Ended-Activity: " + activityHash(previous)
	for _, token := range []string{previous, current} {
		if err := relay.SetActivityPushTokens(ActivityPushTokens{PushToStartToken: start, ActivityToken: token}); err != nil {
			t.Fatal(err)
		}
		tokens := fetchActivityTokens(relay, mail.ip, mail.token, ended)
		if !strings.Contains(tokens, start) || strings.Contains(tokens, previous) || strings.Contains(tokens, current) != (token == current) {
			t.Fatal("ending an earlier activity must keep the call and its newer activity while control is paused")
		}
	}
	if _, err := relay.StopControl(""); err != nil {
		t.Fatal(err)
	}
	mail.requireTurn()
}

func TestStopReachesOnlyTheTurnThatWasShown(t *testing.T) {
	for _, secondIP := range []string{firstMac, secondMac} {
		relay, _, desk, mail := twoAgents(t, secondIP)
		desk.requireTurn()
		shown := relay.Status().Turn.Key
		stop := func(key string, want bool) {
			t.Helper()
			stopped, err := relay.StopControl(key)
			if err != nil || stopped != want || relay.Status().ControlPaused {
				t.Fatalf("stop returned %v, %v, want %v with all agents still allowed", stopped, err, want)
			}
		}
		desk.post("release")
		stop(shown, false)
		mail.requireTurn()
		stop(shown, false)
		stop("unnamed", false)
		stop("", false)
		mail.requireTurn()
		key := relay.Status().Turn.Key
		stop(key, true)
		stop(key, false)
		mail.requireRefused("turn_stopped")
		desk.requireTurn()
	}
}

func TestStoppingACallKeepsTheTurnThatWaitsForIt(t *testing.T) {
	for _, shown := range []bool{false, true} {
		relay, _, desk, mail := twoAgents(t, secondMac)
		desk.requireTurn()
		relay.SetCallActive(true)
		mail.call = true
		mail.requireTurn()
		key := ""
		if shown {
			key = relay.Status().Turn.Key
		}
		for _, want := range []bool{true, false} {
			if stopped, err := relay.StopControl(key); err != nil || stopped != want || relay.Status().ControlPaused {
				t.Fatalf("stopping the call failed: %v", err)
			}
		}
		if turn := relay.Status().Turn; turn == nil || turn.Agent != "desk" {
			t.Fatalf("expected the waiting turn to come back, got %+v", turn)
		}
		mail.requireTurn()
		mail.post("release")
		relay.SetCallActive(false)
		desk.requireTurn()
	}
}

func TestStaleStopDoesNotEndTheTurnParkedByACall(t *testing.T) {
	relay, _, desk, mail := twoAgents(t, secondMac)
	desk.requireTurn()
	shown := relay.Status().Turn.Key
	relay.SetCallActive(true)
	mail.call = true
	mail.requireTurn()
	if stopped, err := relay.StopControl(shown); err != nil || stopped {
		t.Fatalf("a parked turn must not report a stop: %v", err)
	}
	mail.requireTurn()
	mail.post("release")
	relay.SetCallActive(false)
	desk.requireTurn()
}

func TestCallStopCannotEndAnAgentCommand(t *testing.T) {
	relay, _, desk, _ := twoAgents(t, firstMac)
	conn, br, line := desk.attach()
	requireAttached(t, line)
	for _, active := range []bool{true, false} {
		relay.SetCallActive(active)
		if _, err := relay.StopControl(""); err != nil {
			t.Fatal(err)
		}
		requireEcho(t, conn, br, "still in control")
	}
}

func TestStoppingControlInACallDoesNotBlockEveryAgent(t *testing.T) {
	relay, _, desk, _ := twoAgents(t, firstMac)
	desk.requireTurn()
	relay.SetCallActive(true)
	app, _, line := attachApp(t, relay)
	requireAttached(t, line)
	if _, err := relay.StopControl(""); err != nil || relay.Status().ControlPaused {
		t.Fatalf("only the call was in control: %v", err)
	}
	_ = app.Close()
	waitDetached(t, relay)
	if _, err := relay.StopControl(""); err != nil || relay.Status().ControlPaused {
		t.Fatalf("the call already let go of the phone: %v", err)
	}
	relay.SetCallActive(false)
	desk.requireTurn()
}

func TestLostCallGivesTheTurnBack(t *testing.T) {
	relay, pass, desk, mail := twoAgents(t, firstMac)
	mail.call = true
	desk.requireTurn()
	relay.SetCallActive(true)
	_, br, line := mail.attach()
	requireAttached(t, line)
	pass(turnStaleAfter)
	relay.checkTurn()
	if _, err := br.ReadByte(); err == nil {
		t.Fatal("expected the lost connection to close")
	}
	if turn := relay.Status().Turn; turn == nil || turn.Agent != "desk" {
		t.Fatal("expected the earlier turn to come back")
	}
}

func TestPhoneShowsTheAgentInControl(t *testing.T) {
	relay, pass, desk, mail := twoAgents(t, firstMac)
	goals := &recordedGoals{}
	relay.SetGoalHandler(goals.record)
	desk.requireTurn()
	goals.waitCount(t, 1)
	conn, _, line := desk.attach()
	requireAttached(t, line)
	if _, reply := sendGoalHTTP(t, relay, desk.ip, desk.token, `{"goal":"Open the forecast"}`); reply["ok"] != true {
		t.Fatalf("goal failed: %v", reply)
	}
	if _, reply := sendGoalHTTP(t, relay, desk.ip, desk.token, `{"clear":true}`); reply["ok"] != true {
		t.Fatalf("clear failed: %v", reply)
	}
	_ = conn.Close()
	waitDetached(t, relay)
	relay.refreshDisplay(0, false)
	desk.post("release")
	goals.waitCount(t, 4)
	mail.task = "the password is hunter22"
	mail.requireTurn()
	goals.waitCount(t, 5)
	pass(turnStaleAfter)
	relay.checkTurn()
	deskKey, mailKey := (&turnRequest{id: desk.id}).key(), (&turnRequest{id: mail.id}).key()
	want := []GoalEvent{
		{Action: "set", Goal: "task of desk", Agent: "desk", Turn: deskKey},
		{Action: "set", Goal: "Open the forecast", IsUpdate: true, Agent: "desk", Turn: deskKey},
		{Action: "clear", Agent: "desk", Turn: deskKey},
		{Action: "clear"},
		{Action: "set", Agent: "mail", Turn: mailKey},
		{Action: "clear"},
	}
	if got := goals.waitCount(t, 6); !reflect.DeepEqual(got, want) {
		raw, _ := json.Marshal(got)
		t.Fatalf("unexpected display events: %s", raw)
	}
}

func TestDisplayComesBackAfterACall(t *testing.T) {
	relay, _, desk, _ := twoAgents(t, firstMac)
	goals := &recordedGoals{}
	relay.SetGoalHandler(goals.record)
	desk.requireTurn()
	goals.waitCount(t, 1)
	relay.SetCallActive(true)
	if last := goals.waitCount(t, 2)[1]; last.Action != "clear" {
		t.Fatal("expected a call to clear the display")
	}
	relay.SetCallActive(false)
	if last := goals.waitCount(t, 3)[2]; last.Action != "set" || last.Agent != "desk" {
		t.Fatal("expected the agent to be shown again")
	}
}

func TestNamesAndTasksAreHiddenInLogs(t *testing.T) {
	request := newTurnRequest("turn-1", "secret-agent", "secret-task", false, OwnerMac, netip.MustParseAddr(firstMac))
	turn := controlTurn{turnRequest: request}
	command := controlCommand{Agent: "secret-agent", Task: "secret-task", Token: "secret-token"}
	event := GoalEvent{Goal: "secret-task", Agent: "secret-agent"}
	for _, value := range []any{request, turn, *turn.holder(), command, event} {
		if text := fmt.Sprintf("%v %+v %#v", value, value, value); strings.Contains(text, "secret") {
			t.Fatalf("leaked through %T", value)
		}
	}
}

func TestTurnWireFormatIsSharedWithTheMac(t *testing.T) {
	raw, err := os.ReadFile("../../../Bridge/tests/fixtures/turn.json")
	if err != nil {
		t.Fatal(err)
	}
	var wire map[string]json.RawMessage
	if err := json.Unmarshal(raw, &wire); err != nil {
		t.Fatal(err)
	}
	relay, pass, desk, _ := twoAgents(t, firstMac)
	expect := func(request, reply string) {
		t.Helper()
		_, got := sendPost(t, relay, "/proxy/turn", firstMac, desk.token, string(wire[request]))
		var want map[string]any
		if err := json.Unmarshal(wire[reply], &want); err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("%s: got %v, want %v", request, got, want)
		}
	}
	expect("take", "taken")
	expect("take_other", "busy")
	expect("release", "released")
	pass(turnWaiterTimeout)
	_, got := sendPost(t, relay, "/proxy/turn", firstMac, desk.token, string(wire["take"]))
	if got["ok"] != true {
		t.Fatalf("expected the turn, got %v", got)
	}
	if stopped, err := relay.StopControl(relay.Status().Turn.Key); err != nil || !stopped {
		t.Fatalf("expected a confirmed stop: %v", err)
	}
	expect("take", "stopped")
}

func TestTurnRequestNeedsANameAndANumber(t *testing.T) {
	_, _, desk, _ := twoAgents(t, firstMac)
	for _, broken := range []func(*testAgent){
		func(a *testAgent) { a.name = "" },
		func(a *testAgent) { a.id = "" },
		func(a *testAgent) { a.id = strings.Repeat("a", turnMaxIDBytes+1) },
		func(a *testAgent) { a.id = "bad\nid" },
	} {
		agent := desk
		broken(&agent)
		agent.requireRefused("bad_request")
	}
}
