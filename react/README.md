# react: the web engine

Realtime voice over the OpenAI Realtime API (WebRTC) in the browser, for any web app. Same contract (`docs/CONTRACT.md`) and the same scenarios as the Swift and
Kotlin engines, with the same records: the web test fails if any scenario differs between them.

- `src/ResponseGate.ts`: one response at a time (CONTRACT §5). A port of Swift `ResponseGate.swift`,
  rule for rule. Pure, so it is tested on its own.
- `src/VoiceController.ts`: the transport (mic, `_oai_dc` data channel, SDP exchange, the
  timings), the safeguards (CONTRACT §6), reconnect, stats, mic recovery and the app hooks.

```ts
const voice = new VoiceController({
  session: async (signal) => ({ token, callsUrl, transcriptionModel }),   // the app's backend mints it; signal aborts past connectTimeoutMs
  sessionConfig: () => [critical, tools, instructions],             // the app builds the payloads
  transcription: { prompt, keywords },                              // merged into audio.input
  onToolCall: async (name, callId, args) => voice.sendToolResult(callId, JSON.stringify(await run(name, args))),
  onEvent: (event) => telemetry(event),                             // see VoiceEvent
  onNotice: (notice) => report(notice),                             // CONTRACT §6
});
await voice.connect();
voice.speak('Session started');                                     // a turn as the user
voice.instruct('Tell the user the reminder is due.', { alert: 'a1' });   // an announcement
voice.withdrawInstructions({ alert: 'a1' });                       // shown another way: not spoken
voice.readText(report);                                            // word for word, first in line
voice.stopSpeaking();
voice.addContext('Gate 4 is closed for repairs.');                 // context, no reply
voice.addContext('assistant', 'Earlier: the north gate was checked.');   // a background turn, no reply
await voice.reconnect();                                           // announcements kept
const stats = await voice.statsReport();                           // CONTRACT §4
```

## What the app keeps

The app builds the `session.update` payloads (instruction budgets and the three-event split),
shapes instructions (`shapeInstructions`), runs tools, and owns the policy around the engine:
when to reconnect, half-duplex (`muteMic` / `unmuteMic` on `audio.started` / `audio.stopped`),
wake lock and telemetry. `maxMessageSize` gives the negotiated data-channel limit to
size payloads against, `localStream` the mic. `onEvent` carries everything the engine knows:

| Event | When |
|---|---|
| `connect.stage` (`peer`, `mic`, `answer`, `channel_open`, `config_sent`, `ready`) | connect progress, ms since `connect()` |
| `connect.superseded` | a newer `connect()` took over; this one closed its peer and mic |
| `sdp.offer` / `sdp.answer` | the SDP text, for RTC diagnostics |
| `config.sent` / `config.confirmed` | sizes per `session.update`; each field confirmed by `session.updated` |
| `response.started` / `response.finished` / `response.refused` | every response, with its `metadata`; an item refused and queued again |
| `usage` | `response.done` token usage |
| `tool.started` / `tool.finished` | per call: ms and outcome (`ok`, `timeout`, `oversized`, `dropped`) |
| `speech.started` / `speech.stopped`, `audio.started` / `audio.stopped` | the person talking; the assistant's voice playing |
| `transcript` | final text, `user` or `assistant` |
| `audio.recovered` / `audio.recoveryFailed` | mic re-acquired or playback resumed after an interruption; or why not (error name, old track state) |
| `audio.playbackBlocked` | the browser refused to play the assistant's audio (autoplay): ask for a tap |
| `message.tooLarge` / `message.sendFailed` | an event over the data channel's limit (UTF-8 bytes), or one the channel threw on: not sent |
| `error` | a server error (`fatal: false`), or a failed connect (`fatal: true`): code `connect_failed` or `connect_timeout`, its `step`, and for `answer` the calls endpoint's `host` and HTTP `status` |
| `reconnecting`, `reconnected` | `reconnect()` started; its connection is ready |
| `closed` | how the session ended: `shutdown`, `channel_closed`, `peer_failed`, or `peer_disconnected` (disconnected past `disconnectGraceMs`). The peer reasons carry `iceState` and `visibility` |

## Differences from Swift and Kotlin

- **`onToolCall` also gets the raw argument text** (4th parameter). When it doesn't parse, `args` is
  `{}`: check it before running a tool that writes. Swift and Kotlin don't raise a tool call whose
  arguments don't parse; the raw text is on the server event there.
- **`peerConnection` is readable**, for stats and diagnostics only; the engine owns it.
- **The app builds the session payloads.** Swift and Kotlin build them from `VoiceConfig`. On web
  the engine merges the transcription vocabulary and the mint's model into the app's
  `audio.input.transcription`, and `updateTranscription` resends that whole `audio.input`.
- **Timings:** config 500 ms after the channel opens, ready 1 s later.
- **`speak` has no directive prefix by default** (`speakPrefix`; Swift and Kotlin default to a
  system directive).
- **Mic recovery is the browser's:** on a track `ended` / `mute` / `unmute`, `devicechange` or the
  page becoming visible, a fresh `getUserMedia` and `replaceTrack`. The phones recover through the OS audio session instead.
- **`addContext` also takes a `role`** (`addContext('assistant', text)`), for background
  turns. `addContext(text)` is on every engine.

## Tests

```
npm ci && npm run typecheck && npm test && npm run check:pack
```

- `test/scenarios.test.ts`: every scenario through the real `VoiceController` on stand-ins for
  WebRTC, the mic, fetch and audio (`test/fakeBrowser.ts`) with fake timers; and a check that the
  web, Swift and Kotlin records are identical.
- `test/gate.test.ts`: the gate alone, the same tests as Swift `ResponseGateTests` and
  `PersonTurnAndReconnectTests`.
- `test/answer.test.ts`: the answer before the announcement, through the controller (Swift
  `AnswerBeforeAnnouncementTests`), plus stop, read and withdraw.
- `test/controller.test.ts`: offer and timings, connect failure, connect timeout (each step), a dropped peer, instructions before ready,
  context, shutdown, close, peer failure, reconnect (ready and not), mic recovery, stats, every
  hook event and a throwing hook.
- `test/safeguards.test.ts`: CONTRACT §6 and the transcription vocabulary.
- `npm run check:pack`: packs the package, installs it into a fresh project, type-checks an
  import there and loads it in Node.

**Live smoke** (by hand, a few cents): `OPENAI_API_KEY=… node scripts/web-smoke.mjs --headless`
runs `smoke/index.html` in headless Chrome against the real API: connect, config confirmed, a tool
call, an announcement, a withdraw, a reconnect and the stats. Without `--headless` it prints a URL
to open in any browser. iPhone Safari needs HTTPS for the mic: open it through an HTTPS tunnel.
