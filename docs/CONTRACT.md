# CONTRACT — the cross-platform seam

The three platform clients share **no source** — they share this contract. Keep it
authoritative here; each client implements it natively.

## 1. OpenAI Realtime wire protocol (OpenAI-owned)
- WebRTC peer connection; data channel labeled `_oai_dc`.
- SDP offer POSTed to `https://api.openai.com/v1/realtime/calls` with
  `Authorization: Bearer <ephemeral_token>`, `Content-Type: application/sdp`; body = raw SDP.
- Session configured via a `session.update` event (`instructions`, `tools`, `tool_choice`,
  `audio.input.transcription`, `audio.input.turn_detection` server VAD).
- Tool call in: `response.function_call_arguments.done` → `{call_id, name, arguments}`.
- Tool result out: `conversation.item.create` (`type: function_call_output`, `call_id`, `output`),
  then one `response.create` once every call of the answer has its output and no other response
  is running (section 5).

## 2. Backend contract (consuming-app-owned, same shape across platforms)
- **Ephemeral token:** `GET /api/session` (or equivalent) → `{ ephemeralToken: "ek_…" }`.
  Auth is per-app (a bearer token, an API key, whatever the app's backend uses).
- **Prompts + tools:** `GET /api/prompts/<agent>` → `{ instructions, contextSuffix, tools: [...] }`.
  **Tool JSON schemas live server-side** so the agent's capabilities change without an app
  release. Clients fetch raw JSON and pass `tools` straight into the session.

## 3. Tool execution (consuming-app-owned)
The kit surfaces tool calls; the **app** executes them against its backend and returns a
string result. This is where the app's own reads and writes happen, so all state stays with the
app's backend.

## 4. Observation (engine-owned, same shape across platforms)
Every client exposes two read-only hooks so an app can measure its sessions in its own code:
- **Server events**: each data-channel event, as received (type, decoded payload, receive
  time), delivered on the main thread after the engine has handled it. Swift:
  `RealtimeVoiceDelegate.realtimeVoice(_:didReceiveServerEvent:)`; Kotlin:
  `RealtimeVoiceListener.onServerEvent`; web: `onServerEvent`. All optional, default no-op.
  The web engine also raises typed `onEvent` events (connect stages, config sent and confirmed,
  refusals, responses, tools, speech, audio, transcripts, usage, recovery, errors, close), so the
  app can rebuild its telemetry outside the engine. A throwing handler never breaks a session.
- **Stats**: `statsReport()` returns the current WebRTC audio stats, numeric values only, under
  the W3C field names: `inbound-rtp` audio, `outbound-rtp` audio, `media-source` audio, and the
  selected or nominated candidate pair that succeeded. Counters are cumulative.

Observing never changes the engine's behaviour. What a "turn" or a "tool wait" is stays the app's call.

## 5. One response at a time (engine-owned, same rules across platforms)
The Realtime API runs one response per conversation, and with server VAD the user's own speech
starts one the client never asked for. So every client gates `speak`, `instruct` and `readText`
on the server's events, not only on its own `response.create`s:
- `response.created` (whoever started it) marks a response active; `response.done` /
  `response.cancelled` end it and send the next waiting item.
- Waiting items go in order; a verbatim read goes first, and a newer one replaces one still waiting.
- An item refused with `conversation_already_has_active_response` goes back to the front and is
  sent once, when the running response ends. It is never dropped.
- `instruct` takes optional `metadata` (string map), sent as `response.metadata`; the server
  echoes it on that response's `response.created` / `response.done`, so an app can tell its own
  response from the ones the server starts.
- `addContext(text)` adds text the assistant should know, with no reply asked for: one
  `conversation.item.create` (`{"type":"message","role":"user","content":[{"type":"input_text","text":…}]}`)
  and no `response.create`. It is not a response, so it skips the gate: when the session is ready
  it goes at once, even while a response is running or a tool call is unanswered (the Realtime API
  takes items then). Before that (connecting, or a reconnect in progress) it waits, and once the
  session is ready everything waiting goes in call order, ahead of anything waiting for a reply.
  It goes through the same send path as everything else, so an event over the data channel's
  limit is refused. Web also takes a `role` first, for background turns.
- `addContext` also takes images: Swift `addContext(_:images:)`, Kotlin
  `addContext(text, images)`, web `addContext(text, { images })`. Each is one more content part of
  the same message, after the text and in order: `{"type":"input_image","image_url":…}`, a
  `data:image/…;base64,` URL or any URL the Realtime API takes. The images wait and go with their
  text. The message travels whole, so the app sizes the images to the channel's limit; an event
  over it is refused and nothing of it is sent.
- `withdrawInstructions(metadata)` takes back tagged `instruct` calls the app no longer wants
  spoken: dropped if still waiting, never resent after a refusal, and cancelled by id
  (`response.cancel` with `response_id`) if their response is running or as soon as it is
  created. Other responses are left alone.
- A response that ends with function calls is not the end of the answer. While a call
  has no output yet, or the answer's continuation is still owed, nothing waiting is sent: an
  announcement follows the whole answer, so it never lands in the middle of one. (One iPhone
  session heard no audio from a reply sent into a conversation ending in an unanswered call; the
  live check of 2026-11-09 found the real API speaks it, see docs/scenarios/README.md.) An app that must not wait indefinitely
  for a slow tool withdraws its announcement at its own deadline.
- Tool results go through the same gate: each output is added as it arrives (calls are learned from
  `response.function_call_arguments.done`), and the continuation `response.create` goes once per
  batch, before anything waiting. Refused, it is owed again. A result for a call the client isn't
  waiting on (never made, already answered, from before a reset) sends nothing; one for a call
  dropped by stopping the response adds its output without starting an answer.
- The person's turn comes first. From `input_audio_buffer.speech_started` until their
  reply's `response.created`, nothing waiting is sent. If no reply starts within 2 s of
  `input_audio_buffer.speech_stopped`, the wait ends. (Before, cutting in on an answer ended it,
  a waiting announcement went in the gap, and what the person said got no reply.)
- `reconnect()` replaces a lost connection and keeps the instructions and reads still waiting
 , and the context still waiting; they are sent once the new session is ready. Tool calls and turns belong to the old
  conversation and are dropped. `shutdown()` drops everything.

Swift: `ResponseGate` (pure, unit-tested); Kotlin: the same type (`ResponseGate.kt`, driven by
`VoiceEngine`); web: the same type (`react/src/ResponseGate.ts`, driven by `VoiceController`). All three are checked against the shared scenarios in `docs/scenarios`, and their
records must be the same (the web test fails if any differ).

## 6. Safeguards and notices (engine-owned, same rules across platforms)
All three engines protect a session the same way. Each
raises a **notice**: Swift `RealtimeVoiceDelegate.realtimeVoice(_:didNotice:)`, Kotlin
`RealtimeVoiceListener.onNotice`, web `onNotice`. All optional; the app decides what to report.
- **Tool timeout.** A call with no result after `toolTimeoutMs` (default 30,000; 0 or less turns it
  off) is answered with `{"error":"Tool execution failed"}` and the assistant goes on. A late result is
  dropped. Notice: `toolTimedOut(name, callId, afterMs)`.
- **Oversized output.** A result over `maxToolOutputChars` (default 50,000, UTF-16 length) is not
  sent. In its place: `{"error":"Tool result exceeded the realtime channel size limit and was
  discarded.","hint":"Ask the user to narrow the request, or call a smaller-scoped tool.",
  "originalSizeBytes":n,"toolName":name}`. Notice: `toolOutputDiscarded(name, callId, chars, limit)`.
- **Config echo check.** After the session config goes out, each field sent (`instructions`, and
  `tools` when there are any) must come back in a `session.updated`. Missing at 10 s:
  `configEchoLate(field)`; still missing at 45 s: `configNotConfirmed(field, echoes, updatesSent)`;
  arriving after the warning: `configEchoArrivedLate(field)`. A reconnect or shutdown cancels it.
- **Transcription vocabulary** (Swift and Kotlin build the payload; on web the app does).
  `VoiceConfig.transcriptionLanguage` (default `en`; nil sends none), `transcriptionPrompt`
  (at most 1,024 characters or the update is refused) and `transcriptionKeywords` (sent only to a
  model whose name starts `gpt-live-transcribe` or `gpt-transcribe`: `transcriptionModelTakesKeywords`).
  `updateTranscription(prompt, keywords)` changes them mid-session. It re-sends the whole
  `audio.input`, because `session.update` merges only at the top level and a partial one would
  drop turn detection.
  The model is `VoiceConfig.transcriptionModel`, unless the token provider's `transcriptionModel`
  (read after the mint) names one: the backend picks it with the provider.

## Versioning
A change to section 1 or 2 is a contract change → bump the synchronized version tag and
update every client. Section 3 is per-app and does not affect the contract.
