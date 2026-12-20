# realtime-voice

Vigilis AI's realtime-voice engine: bidirectional conversational voice over the
**OpenAI Realtime API** (WebRTC) with **server-driven tool calling**. One repo, one
contract, a client per platform, synchronized releases.

The engine is app-neutral. It knows nothing about the product it runs in: the app
supplies the token, instructions and tools, executes tool calls, and builds any
product metrics on top of the observation hooks below.

```
realtime-voice/
├── Package.swift        # Swift package manifest (at ROOT — required by SPM; see below)
├── swift/               # iOS/macOS client → RealtimeVoiceKit (SPM, versioned by git tags)
│   ├── Sources/RealtimeVoiceKit/
│   └── Tests/
├── react/               # web client → @vigilisai/realtime-voice (same rules as Swift and Kotlin)
├── android/             # Kotlin client → realtimevoice (Gradle library; same rules as Swift)
├── scripts/parity_check.py  # engines move together (CI + commit-msg hook)
└── docs/
    ├── scenarios/        # shared situations every engine runs; see docs/scenarios/README.md
    └── CONTRACT.md       # the cross-platform seam (OpenAI protocol + backend contract)
```

## Why a monorepo (when the platforms share no code)

The clients are independent native implementations — they share a **contract**,
not source (see `docs/CONTRACT.md`). The monorepo earns its keep differently: one
clone an agent can maintain and test across platforms, and **atomic, synchronized
version tags** so a contract change lands everywhere at once.

## The SPM root-manifest constraint (important)

Swift Package Manager resolves `Package.swift` from the **root** of a remote git
dependency — there is no first-class "depend on repo, subfolder `/swift`". So the
manifest lives at the repo root and its targets point into `swift/` via `path:`.
Don't move `Package.swift` into `swift/` — it would break remote SPM consumption.

## Engines move together

Swift, Kotlin and web are one library built per platform.

- **Same behaviour.** Every engine runs every scenario in [`docs/scenarios`](docs/scenarios/README.md)
  against the same fake Realtime server, and each scenario records what the person hears on each
  engine. Where engines differ today, the scenario shows it side by side. A change that alters
  what the person hears changes a recorded log, on purpose.
- **Same commit.** A change to one engine's source is made to the others in the same piece of
  work, or the commit says why in a `Parity:` trailer (`Parity: kotlin in <sha>`,
  `Parity: plumbing <what>`, `Parity: engine-only bug <what>`). `scripts/parity_check.py`
  enforces it in CI (`parity` job) and, once you run `git config core.hooksPath .githooks`,
  on every commit.
- **App-neutral.** Nothing app-specific belongs in an engine: no product names, roles, alert
  types or prompt text. The app passes those in.
- **Behaviour changes bump the minor version** (`0.x` → `0.x+1`), so apps opt in.

## Tests

- Swift: `xcodebuild test -scheme RealtimeVoiceKit -destination 'platform=iOS Simulator,name=iPhone 16'`
- Kotlin: `android/gradlew -p android :realtimevoice:testDebugUnitTest` (JDK 17, Android SDK in
  `android/local.properties` or `ANDROID_HOME`)
- Web: `cd react && npm ci && npm run typecheck && npm test && npm run check:pack` (Node 22)
- Parity: `scripts/parity_check.py scenarios`

CI (`.github/workflows/ci.yml`) runs all four on every push and PR.

## Observation hooks (for app metrics)

The engine exposes what it sees, without interpreting it, so an app can measure its
own sessions (reply latency, tool waits, barge-ins, call quality) in its own code:

- **Server events.** Every event the Realtime API sends over the data channel is
  passed to the delegate's optional `didReceiveServerEvent` with its type, payload and
  receive time, after the engine has handled it. Observing never changes behaviour.
- **Call quality.** `statsSnapshot()` returns the current WebRTC audio statistics
  (inbound packets, loss, jitter, concealment, jitter buffer, round-trip time, mic
  level and capture format). The app samples it as often as it likes.

What counts as a "turn", a "tool wait" or an "echo" is the app's decision, not the
engine's.

## Safeguards

All three engines answer a tool that never returns (30 s), replace an output too big for the
channel with a short notice (50,000 characters), and check that the session config was
accepted. Each raises a notice for the app to report. Swift and Kotlin also take the
transcription vocabulary (prompt, keywords) and can update it mid-session. Each network step of
`connect()` (the token mint, then the SDP exchange) has a 20 s limit, `connectTimeoutMs`: a step
that runs past it is cancelled and the connect fails. `connectFailure` names the step of any failed
connect, with the calls endpoint's host and HTTP status. A connection that drops has 15 s to
recover, `disconnectGraceMs`, before the session ends. See CONTRACT §6.

## Publishing (per ecosystem — there is no unified publish)

- **Swift** → tag a release (`vX.Y.Z`); SPM resolves versions from git tags. No registry/npm.
- **React** → `npm pack` in `react/` builds the package (`npm run check:pack` proves it installs). It is not on a public registry yet.
- **Android** → the `android/realtimevoice` Gradle library. It is not on a public Maven repository yet.

A "synchronized release" = one git tag `vX.Y.Z`; each ecosystem's consumers pin that
version through their own package manager.

## License

Apache License 2.0: see [LICENSE](LICENSE) and [NOTICE](NOTICE).
Copyright 2025-2026 Stephen Fisher (Peak Synergy AI) and Vigilis, Inc.
