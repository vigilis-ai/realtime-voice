# Changelog

## 1.1.0 (2026-12-20)

All three engines (CONTRACT §6). Nothing existing was removed or renamed.

- **Connect timeout.** Each network step of `connect()` (the token mint, then the SDP exchange) has
  `connectTimeoutMs`, default 20 s.
- **Connect failure detail.** `connectFailure` names the step a failed `connect()` stopped at, with
  the calls endpoint's host and HTTP status. Web rejects with `CallsEndpointError` when the endpoint
  refuses the offer, and its fatal `error` events carry the same fields.
- **Dropped connections.** An ICE `disconnected` has `disconnectGraceMs`, default 15 s, to recover
  before the session ends with reason `peer_disconnected`. **Changed behavior:** Swift and Kotlin
  used to report the connection lost on the first `disconnected`, and could report one loss twice;
  web used to wait for `failed`. Swift adds `didLoseConnection` and Kotlin `onConnectionLost`, with
  the reason and ICE state.
- **One connection at a time.** On Swift and Kotlin, as on web, `connect()` closes a connection
  already open. A `connect()` that a newer one, a `reconnect()` or a `shutdown()` took over opens,
  closes and reports nothing more, and throws a cancellation. **Changed behavior:** it used to carry
  on, and could open the mic after a `shutdown()`.
- **Tool timeout output.** `toolTimeoutOutput` replaces what the assistant is handed when a tool
  times out.
- **Web:** the `transcript` event carries its `itemId`; `onToolCall` gets the raw argument text as a
  4th parameter, so arguments that don't parse can be told apart; `peerConnection` is readable, for
  stats and diagnostics only.

## 1.0.0 (2026-12-12)

First public release, under the Apache License 2.0. Swift, Kotlin and web engines that follow
the same contract (`docs/CONTRACT.md`) and pass the same scenarios (`docs/scenarios`).
