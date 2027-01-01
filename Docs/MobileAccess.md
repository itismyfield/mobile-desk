# Mobile Bridge API

The [device router](../Bridge/src/bridge/server.rs) serves `/api/mobile/v1` behind the configured HTTPS origin. The separate loopback owner router at `/api/mobile-owner/v1` manages pairings, grants and agent access. Never forward the owner listener to a device.

Each device request carries a fresh ES256 P-256 `DPoP` proof for the method and public URL. The [verifier](../Bridge/src/bridge/proof.rs) checks the timestamp (60 seconds of clock skew), key and replay ID and rejects an `Authorization` header. Keep the device key across pairing and redemption. Send `Mobile-Grant-Version` on granted requests. Never substitute a server token.

| Operation | Routes relative to the device prefix |
| --- | --- |
| Pair | `POST /pairings`, approve the display code on the Mac, poll `GET /pairings/{id}`, then `POST /pairings/{id}/redeem`. Cancel with `DELETE /pairings/{id}`. |
| Access | `GET /agents` lists granted agents and channel metadata. `DELETE /grant` revokes the current grant. |
| Chat | `GET /latest-messages` returns the last message of every granted agent. `GET` or `POST /agents/{id}/messages`. A user message carries `origin` when AgentDesk knows what started the turn: `kind` is `human`, `routine`, `agent` or `decision`, and `name` is the name of the routine or null. Treat a missing or unknown `kind` as `human`. Keep the same origin ID across retries of one submission. |
| Catch-Up | `GET /catchup`, then `POST /catchup/{id}/selection` or `POST /catchup/{id}/opinion`. Check the feed's `partial_errors` even on success. |
| Automations | `GET` or `POST /automations`, `POST /automations/{id}/pause` or `/resume`, and `DELETE /automations/{id}`. |
| Calls | `POST /calls`, then under `/calls/{call_id}` submit `POST /turns`, stream `GET /events` (SSE), or interrupt with `POST /stop`. Delete the call to end it. `channel_id` in `POST /calls` chooses which conversation of the agent the call belongs to; without it the first channel is used. The call is answered by a separate model that speaks briefly and hands longer work to that conversation. Handed over work goes on after the call ends, and its full answer is in the chat. `POST /stop` also stops that work, unless its optional `text`, the words that were heard, only asks for a pause. An `answer` or `goal` without a turn ID belongs to handed over work, not to a question. Work continues while no device is streaming events. Once idle, a call that nobody streams ends after one hour, or after `--call-idle-timeout-secs`. |

The [shared fixture](../Bridge/tests/fixtures/mobile_v1_contract.json) covers agents, chat, Catch-Up and error responses. Message acceptance (202) does not confirm delivery. A 502 with `delivery_unknown` means the upstream may have accepted the message. Check the conversation before resending. Distinguish this from `send_failed` and `upstream_denied`. A 401 means device authorization failed. For 403 `owner_session_required`, renew the Mac session with `mobile-call-bridge owner-session login`.

Run `python3 -B Tools/test.py` and `cargo test --locked --manifest-path Bridge/Cargo.toml mobile_v1_contract` to exercise the Swift and Rust sides offline.

The fixture holds answers we wrote, so it cannot show that an AgentDesk server changed. To check against a real server, run this on a Mac:

```sh
python3 -B Tools/agentdesk_check.py --agentdesk /path/to/agentdesk
```

It starts a temporary PostgreSQL, AgentDesk server and bridge on loopback, then uses the app's own code to connect the device, pair, list agents, chat, answer a Catch-Up decision, answer agent cards, manage automations and revoke the grant. The card steps drop the server's response on purpose and delete a card's original message, then check that the agent received each answer once. It deletes everything it started, except the build in `Bridge/target`. Discord and the agent's answers are synthetic. The command refuses to start if a path, database or port points outside the temporary ones. AgentDesk, `herdr-core`, the bridge and the device side also run in a sandbox that blocks `/Users` and every network address except the temporary ports.

You need Xcode, Rust, PostgreSQL (`initdb` on `PATH`), `herdr-core` (on `PATH` or given with `--herdr-core`), and an AgentDesk build that serves `/api/mobile/v2/bridge`. AgentDesk 0.1.4 does not, so CI does not run this check.
