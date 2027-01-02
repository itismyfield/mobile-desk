# Mobile Bridge API

The [device router](../Bridge/src/bridge/server.rs) serves `/api/mobile/v1` behind the configured HTTPS origin. The separate loopback owner router at `/api/mobile-owner/v1` manages pairings, grants and agent access. Never forward the owner listener to a device.

Each device request carries a fresh ES256 P-256 `DPoP` proof for the method and public URL. The [verifier](../Bridge/src/bridge/proof.rs) checks the timestamp (60 seconds of clock skew), key and replay ID and rejects an `Authorization` header. Keep the device key across pairing and redemption. Send `Mobile-Grant-Version` on granted requests. Never substitute a server token.

| Operation | Routes relative to the device prefix |
| --- | --- |
| Pair | `POST /pairings`, approve the display code on the Mac, poll `GET /pairings/{id}`, then `POST /pairings/{id}/redeem`. Cancel with `DELETE /pairings/{id}`. |
| Access | `GET /agents` lists granted agents and channel metadata. `DELETE /grant` revokes the current grant. |
| Chat | `GET /latest-messages` returns the last message of every granted agent. `GET` or `POST /agents/{id}/messages`. A user message carries `origin` when AgentDesk knows what started the turn: `kind` is `human`, `routine`, `agent` or `decision`, and `name` is the name of the routine or null. Treat a missing or unknown `kind` as `human`. Keep the same origin ID across retries of one submission. |
| Catch-Up | `GET /catchup`, then `POST /catchup/{id}/selection` or `POST /catchup/{id}/opinion`. Check the feed's `partial_errors` even on success. When `owner_session_ready` is false, decisions sent only by direct message are missing from `items`. An `owner_session` entry in `partial_errors` means the session could not be checked. |
| Automations | `GET` or `POST /automations`, `POST /automations/{id}/pause` or `/resume`, and `DELETE /automations/{id}`. |
| Calls | `POST /calls`, then under `/calls/{call_id}` submit `POST /turns`, stream `GET /events` (SSE), or interrupt with `POST /stop`. Delete the call to end it. `channel_id` in `POST /calls` chooses which conversation of the agent the call belongs to; without it the first channel is used. `control_addresses` lists the addresses where the calling device accepts control, and the agent's `control-ctl` reaches only that device. Without it, control is refused when more than one device is paired. The call is answered by a separate model that speaks briefly and hands longer work to that conversation. Handed over work goes on after the call ends, and its full answer is in the chat. Optional `actions` in `POST /calls` lets the AI use things that only the app can do; see [Call actions](#call-actions). `POST /stop` also stops that work, unless its optional `text`, the words that were heard, only asks for a pause. An `answer` or `goal` without a turn ID belongs to handed over work, not to a question. Work continues while no device is streaming events. Once idle, a call that nobody streams ends after one hour, or after `--call-idle-timeout-secs`. |

The [shared fixture](../Bridge/tests/fixtures/mobile_v1_contract.json) covers agents, chat, Catch-Up and error responses. Message acceptance (202) does not confirm delivery. A 502 with `delivery_unknown` means the upstream may have accepted the message. Check the conversation before resending. Distinguish this from `send_failed` and `upstream_denied`. A 401 means device authorization failed. For 403 `owner_session_required`, renew the Mac session with `mobile-call-bridge owner-session login`.

## Call actions

The app sends `actions` with `instructions`, a text for the AI, and `waits`, which maps each action name to whether its result is awaited. Both come from the list in [CallAction.swift](../App/CallAction.swift). To add an action, add it to that list with the function that runs it.

Actions for agents take an agent, conversation or decision ID exactly as `GET /agents` and `GET /catchup` give it. The AI matches what the owner said to an ID and asks when it is not clear. The app sends nothing for an ID that it does not know. These actions use the same endpoints as the chat and Catch-Up screens.

1. The AI writes `[[mobiledesk:<name>:<value>]]`. The bridge removes it from the text and sends an `action` event with `action_id`, `name` and `value`. A marker that is not closed is removed to the end of the text and sent with an empty `value`, so the app reports it as failed.
2. The app runs the action and, if the result is awaited, sends `POST /calls/{call_id}/actions/{action_id}` with `succeeded` and `text`. `accepted` is false when the bridge no longer waits for that action.
3. What the AI wrote is not spoken until every awaited result is in. The AI then gets the results as `<action_result_data>` and answers once, in the same turn.
4. After 20 seconds without a result, the AI is told that the action is unconfirmed. This only keeps the call from going silent; it does not cancel the action.
5. Stopping drops the awaited results. New words while waiting go to the AI together with what is known so far.

An older bridge answers 400 to `actions`. The app then starts the call again without them, so the AI is not told about actions that cannot run.

Run `python3 -B Tools/test.py` and `cargo test --locked --manifest-path Bridge/Cargo.toml mobile_v1_contract` to exercise the Swift and Rust sides offline.

The fixture holds answers we wrote, so it cannot show that an AgentDesk server changed. To check against a real server, run this on a Mac:

```sh
python3 -B Tools/agentdesk_check.py --agentdesk /path/to/agentdesk
```

It starts a temporary PostgreSQL, AgentDesk server and bridge on loopback, then uses the app's own code to connect the device, pair, list agents, chat, answer a Catch-Up decision, answer agent cards, manage automations and revoke access. The card steps drop the server's response on purpose and delete a card's original message, then check that the agent received each answer once.

The automation check creates time, mail, web, build and file tasks. It checks for one delivery and a completed result after several more checks, pauses time and file tasks across their triggers and confirms that deleting another file task removes it from both lists and prevents delivery. Mail and build tools read temporary signals. The web check needs an internet connection to receive HTTP 200 from `https://example.com/`.

The check reports how many seconds it takes to deny access. It tests three ways to revoke a device.

1. The owner removes the first device from the dashboard. Both the direct API and the bridge must refuse the device within 60 seconds.
2. The first device links and pairs again, then revokes its grant through the bridge. The same deadline applies. Neither set of revoked credentials can read or answer a new card or use the bridge, even after both services restart. A second device must still be able to answer that card and exchange messages through the bridge.
3. The second device disconnects itself through the direct API. The bridge must close its open event stream within 60 seconds without another request.

The check deletes everything it started, except the build in `Bridge/target`. Discord and the agent's answers are synthetic. The command refuses to start if a path, database or port points outside the temporary ones. AgentDesk, `herdr-core`, the bridge and the device side also run in a sandbox that blocks `/Users` and every network address except the temporary ports. The temporary AgentDesk process and its children can also use the system DNS resolver and outbound HTTPS on port 443 for the web check.

You need Xcode, Rust, PostgreSQL (`initdb` on `PATH`), `herdr-core` (on `PATH` or given with `--herdr-core`), and an AgentDesk build that serves `/api/mobile/v2/bridge`. AgentDesk 0.1.4 does not, so CI does not run this check.
