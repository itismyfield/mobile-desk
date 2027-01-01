# Mobile Bridge API

The [device router](../Bridge/src/bridge/server.rs) serves `/api/mobile/v1` behind the configured HTTPS origin. The separate loopback owner router at `/api/mobile-owner/v1` manages pairings, grants and agent access. Never forward the owner listener to a device.

Each device request carries a fresh ES256 P-256 `DPoP` proof for the method and public URL. The [verifier](../Bridge/src/bridge/proof.rs) checks the timestamp (60 seconds of clock skew), key and replay ID and rejects an `Authorization` header. Keep the device key across pairing and redemption. Send `Mobile-Grant-Version` on granted requests. Never substitute a server token.

| Operation | Routes relative to the device prefix |
| --- | --- |
| Pair | `POST /pairings`, approve the display code on the Mac, poll `GET /pairings/{id}`, then `POST /pairings/{id}/redeem`. Cancel with `DELETE /pairings/{id}`. |
| Access | `GET /agents` lists granted agents and channel metadata. `DELETE /grant` revokes the current grant. |
| Chat | `GET /latest-messages` returns the last message of every granted agent. `GET` or `POST /agents/{id}/messages`. Keep the same origin ID across retries of one submission. |
| Catch-Up | `GET /catchup`, then `POST /catchup/{id}/selection` or `POST /catchup/{id}/opinion`. Check the feed's `partial_errors` even on success. |
| Automations | `GET` or `POST /automations`, `POST /automations/{id}/pause` or `/resume`, and `DELETE /automations/{id}`. |
| Calls | `POST /calls`, then under `/calls/{call_id}` submit `POST /turns`, stream `GET /events` (SSE), or interrupt with `POST /stop`. Delete the call to end it. |

The [shared fixture](../Bridge/tests/fixtures/mobile_v1_contract.json) covers agents, chat, Catch-Up and error responses. Message acceptance (202) does not confirm delivery. A 502 with `delivery_unknown` means the upstream may have accepted the message. Check the conversation before resending. Distinguish this from `send_failed` and `upstream_denied`. A 401 means device authorization failed. For 403 `owner_session_required`, renew the Mac session with `mobile-call-bridge owner-session login`.

Run `python3 -B Tools/test.py` and `cargo test --locked --manifest-path Bridge/Cargo.toml mobile_v1_contract` to exercise the Swift and Rust sides offline.
