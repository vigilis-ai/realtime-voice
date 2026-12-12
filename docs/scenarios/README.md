# Scenarios: what the person hears, on every engine

Each file here is one situation a voice app runs into, such as an announcement arriving while the
assistant is mid-answer. Every engine (Swift, Kotlin and web) runs every scenario against the same fake Realtime server, and the file records what each engine
did and what the person heard.

A scenario records **behaviour as it is**, bugs included. A change to an engine that changes what
the person hears changes a recorded log, so it can't happen by accident. Engines that disagree on a
scenario show it here, side by side.

## The fake server

It reacts to what the engine sends, the way the Realtime API does (the parts that matter for
scheduling):

- One response at a time. A `response.create` while a response is running is refused with
  `conversation_already_has_active_response`; nothing is created.
- A `response.create` while a tool call has no output yet is accepted and plays like any other
  reply. So does the person's own turn. (Until 2026-11-09 the fake server marked these replies
  **silent**, from one iPhone session; the live check showed the real API speaks them.)
- A user message `conversation.item.create` is accepted at any time, a response running or a tool
  call unanswered, and starts nothing. The runners give `speak` the prefix `[speak] `, so its turn
  (`→ item`) is told apart from context added with `addContext` (`→ context:TEXT`).
- `response.cancel` ends the running response (`response.done`, status `cancelled`). With a
  `response_id` that isn't the running one, nothing happens.
- A response ends only when the script says the model finishes it.
- The person speaking while a response runs cuts it off (server VAD's `interrupt_response`, on by
  default; neither engine turns it off). Their reply starts when they stop talking, which here
  is once the engine has reacted to the cut-off. If the engine started a response in that gap,
  the person gets no reply.
- A dropped connection loses the running response and anything not yet sent. The app reconnects
  with a new session (`shutdown()` then `connect()`), which starts the engine afresh.

Three of these are assumptions, not documented API behaviour. Check them against a live session
before trusting a scenario that turns on them:

1. **Silent reply while a tool call has no output.** Seen once, on an iPhone (2026-11-08,
   WebRTC). **Wrong over WebSocket, removed.** See the results below.
2. **No reply to a person whose turn ends while another response runs** (scenario 12).
3. **The gap after a cut-off** is long enough for an engine to send something (scenario 12). In
   life it lasts as long as the person keeps talking.

`OPENAI_API_KEY=… node scripts/live-check.mjs` checks all three against the real API (A, B and C
in its output). Record what it finds here, and change the fake servers if an assumption is wrong.

### Live check, 2026-11-09

Four runs over WebSocket: three on `gpt-realtime-2.1` (the model the apps get), one on
`gpt-realtime`. Every run gave the same results:

- **A. Wrong.** With a call unanswered, the reply played audio every time (108–211 KB, the same
  as after the output). The fake servers no longer mark these replies silent. Scenarios 05 (web)
  and 13 now record the reply as spoken. The iPhone silence on 2026-11-08 was over WebRTC and has
  not been reproduced. Testers on real phones will show whether WebRTC differs.
- **B. Holds.** The cut-off cancelled the running response within 30 ms. The person's reply
  started 4.2–4.8 s later, when they stopped talking.
- **C. Holds** (assumption 3). An announcement sent in the gap was created, spoken and finished
  before the person stopped, and the person still got their reply. Assumption 2 is still
  unchecked: the announcement ended before the person's turn did, so nothing was running when it
  ended.

## A scenario file

```json
{
  "name": "announcement-while-answering",
  "situation": "One sentence a non-engineer reads.",
  "steps": [ { "user": "speaks" }, { "app": "instruct", "text": "ALERT" }, { "model": "finishes" } ],
  "engines": {
    "swift":  { "heard": "What the person hears.", "log": [ "..." ] },
    "kotlin": { "heard": "...", "log": [ "..." ] },
    "web":    { "heard": "...", "log": [ "..." ] }
  }
}
```

An engine without the feature a scenario needs gets `{"unsupported": "what it lacks"}` instead of
a log. Its runner skips it, and the gap stays visible here.

Every engine starts connected and ready.

### Steps

| Step | Meaning |
|---|---|
| `{"user": "speaks"}` | The person says something. With nothing running the server starts a response itself (server VAD). While one runs, they cut it off and get a reply once they stop. |
| `{"model": "calls", "call": "c1"}` | The running response asks for a tool (`response.function_call_arguments.done`). |
| `{"model": "finishes"}` | The running response ends (`response.done`, listing the calls it made). |
| `{"app": "instruct", "text": "ALERT"}` | The app asks for a reply governed by these instructions (an announcement). With `"tag": "a1"` it is tagged (`metadata` `{"alert": "a1"}`). |
| `{"app": "withdraw", "tag": "a1"}` | The app takes back announcements tagged `a1` (it showed the alert another way). |
| `{"app": "readText", "text": "REPORT"}` | The app asks for text read out word for word. |
| `{"connection": "drops"}` | The connection is lost. |
| `{"connection": "returns"}` | The app has reconnected: a new session. |
| `{"app": "speak", "text": "..."}` | The app adds a turn as the user and asks for a reply. |
| `{"app": "toolResult", "call": "c1"}` | The app has the tool's output. |
| `{"app": "stop"}` | The person stops the assistant. |
| `{"app": "updateInstructions", "text": "..."}` | The app replaces the session's instructions. |
| `{"app": "addContext", "text": "NOTE"}` | The app adds something the assistant should know, with no reply asked for. |

### Log lines

| Line | Meaning |
|---|---|
| `vad r1` | The server started response r1 because the person spoke. |
| `call c1` | The running response asked for tool c1. |
| `done r1` | Response r1 ended. |
| `→ create r2` | The engine asked for a reply; the server started it as r2. `→ create:ALERT r2` carries instructions. |
| `→ create:ALERT refused` | The server refused it: a response was already running. Nothing is spoken. |
| `→ create r2 silent` | Accepted, but a tool call had no output: the reply plays no audio. |
| `→ create:ALERT r2 [a1]` | A tagged announcement. `→ create:read:REPORT r2` is a word-for-word read. |
| `person cuts in on r1` | The person spoke over r1; the server cut it off. |
| `(no reply to the person: r2 running)` | The person's turn ended while r2 ran: they get no answer. |
| `connection drops (r1 lost)` / `new session` | The connection went (taking r1 with it) / came back. |
| `→ cancel r1 (not running)` | The engine cancelled a response by id that wasn't running. |
| `→ x (lost: no connection)` | The engine sent something while the connection was down. |
| `→ output c1` | The engine added tool c1's output. |
| `→ item` | The engine added a user turn (`speak`). |
| `→ context:NOTE` | The engine added context (`addContext`): an item, no response asked for. |
| `→ cancel r1` | The engine cancelled r1. |
| `→ session.update` | The engine replaced the session's instructions. |

## Running

- Swift: `xcodebuild test -scheme RealtimeVoiceKit -destination 'platform=iOS Simulator,name=iPhone 16'`
  (`ScenarioTests`).
- Kotlin: `android/gradlew -p android :realtimevoice:testDebugUnitTest` (`ScenarioTest`, driving
  `VoiceEngine`: everything `VoiceController` decides, minus WebRTC).
- Web: `cd react && npm test` (`test/scenarios.test.ts`, driving the real `VoiceController` on
  fake browser APIs).

Engines set timers (the 2 s grace after the person stops talking, in every engine). Each runner runs them, in order, once the events in flight are
handled and before the next step.

Every runner prints the actual log of a failing scenario, ready to paste once the change is meant.
