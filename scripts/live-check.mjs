#!/usr/bin/env node
// Checks the fake server's three assumptions (docs/scenarios/README.md) against the real Realtime
// API, over WebSocket, with no microphone: the person's speech is the model's own voice, recorded
// in one session and played into another.
//
//   OPENAI_API_KEY=sk-... node scripts/live-check.mjs [model]      (Node 22+; default gpt-realtime)
//
//   A. A reply asked for while a tool call has no output: does it play audio?
//   B. The person cuts in on a reply: how long from the cut-off to their reply starting?
//   C. Something is sent in that gap: does the person still get a reply?
// Prints what happened; costs a few cents.

const key = process.env.OPENAI_API_KEY;
if (!key) { console.error('Set OPENAI_API_KEY.'); process.exit(2); }
const model = process.argv[2] || 'gpt-realtime';
const RATE = 24000;

function session(name) {
  // Node's WebSocket (undici) takes headers; the browser-only subprotocol key is refused.
  const ws = new WebSocket(`wss://api.openai.com/v1/realtime?model=${model}`,
    { headers: { Authorization: `Bearer ${key}` } });
  const waiters = [];
  const events = [];
  const t0 = Date.now();
  ws.onmessage = (m) => {
    const e = JSON.parse(m.data);
    e.at = Date.now() - t0;
    events.push(e);
    if (e.type === 'error') {
      console.log(`  [${name}] error: ${e.error?.code || ''} ${e.error?.message}`);
      if (/auth|api key/i.test(`${e.error?.code} ${e.error?.message}`)) process.exit(1);
    }
    for (const w of [...waiters]) if (w.match(e)) { waiters.splice(waiters.indexOf(w), 1); w.resolve(e); }
  };
  const open = new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
  return {
    events, open,
    send: (e) => ws.send(JSON.stringify(e)),
    next: (match, ms = 30000) => new Promise((resolve, reject) => {
      const w = { match: typeof match === 'string' ? (e) => e.type === match : match, resolve };
      waiters.push(w);
      setTimeout(() => reject(new Error(`[${name}] timed out waiting`)), ms);
    }),
    close: () => ws.close(),
  };
}

const audioBytes = (events, responseId) => events
  .filter((e) => e.type === 'response.output_audio.delta' && e.response_id === responseId)
  .reduce((n, e) => n + Buffer.from(e.delta, 'base64').length, 0);

async function checkA() {
  console.log('\nA. A reply while a tool call has no output');
  const s = session('A'); await s.open;
  s.send({ type: 'session.update', session: { type: 'realtime', output_modalities: ['audio'],
    instructions: 'You are a terse assistant. Always use the lookup tool when asked to look something up.',
    tools: [{ type: 'function', name: 'lookup', description: 'Looks up a status.', parameters: { type: 'object', properties: {} } }],
    audio: { input: { turn_detection: null } } } });
  s.send({ type: 'conversation.item.create', item: { type: 'message', role: 'user', content: [{ type: 'input_text', text: 'Look up the gate status.' }] } });
  s.send({ type: 'response.create' });
  const call = await s.next('response.function_call_arguments.done');
  await s.next('response.done');
  s.send({ type: 'response.create', response: { instructions: 'Say exactly: The north gate alarm is active.' } });
  const created = await s.next('response.created');
  const done = await s.next('response.done');
  const silentBytes = audioBytes(s.events, created.response.id);
  console.log(`  with the call ${call.call_id} unanswered: status ${done.response.status}, ${silentBytes} bytes of audio`);
  s.send({ type: 'conversation.item.create', item: { type: 'function_call_output', call_id: call.call_id, output: '{"gate":"closed"}' } });
  s.send({ type: 'response.create', response: { instructions: 'Say exactly: The north gate alarm is active.' } });
  const created2 = await s.next('response.created');
  await s.next('response.done');
  console.log(`  after its output: ${audioBytes(s.events, created2.response.id)} bytes of audio`);
  console.log(silentBytes === 0 ? '  → assumption holds: the reply is silent' : '  → assumption WRONG: the reply plays audio');
  s.close();
}

/** The model saying a sentence, as PCM16 at 24 kHz: "the person". */
async function recordPerson() {
  const s = session('voice'); await s.open;
  s.send({ type: 'session.update', session: { type: 'realtime', output_modalities: ['audio'], audio: { input: { turn_detection: null } } } });
  s.send({ type: 'response.create', response: { instructions: 'Say exactly, at a normal pace: What time does the next train leave from the east entrance?' } });
  const created = await s.next('response.created');
  await s.next('response.done');
  const pcm = Buffer.concat(s.events.filter((e) => e.type === 'response.output_audio.delta' && e.response_id === created.response.id)
    .map((e) => Buffer.from(e.delta, 'base64')));
  s.close();
  return pcm;
}

async function playInto(s, pcm) {
  const chunk = RATE * 2 / 10;   // 100 ms
  for (let i = 0; i < pcm.length; i += chunk) {
    s.send({ type: 'input_audio_buffer.append', audio: pcm.subarray(i, i + chunk).toString('base64') });
    await new Promise((r) => setTimeout(r, 100));
  }
  const silence = Buffer.alloc(chunk);
  for (let i = 0; i < 15; i++) {   // 1.5 s of silence ends the turn
    s.send({ type: 'input_audio_buffer.append', audio: silence.toString('base64') });
    await new Promise((r) => setTimeout(r, 100));
  }
}

async function checkCutIn(pcm, sendInGap) {
  const s = session(sendInGap ? 'C' : 'B'); await s.open;
  s.send({ type: 'session.update', session: { type: 'realtime', output_modalities: ['audio'],
    instructions: 'You are a terse assistant.',
    audio: { input: { format: { type: 'audio/pcm', rate: RATE },
      turn_detection: { type: 'server_vad', create_response: true, interrupt_response: true, silence_duration_ms: 700 } } } } });
  s.send({ type: 'response.create', response: { instructions: 'Count slowly from one to thirty, one number per second.' } });
  const first = await s.next('response.created');
  await s.next('response.output_audio.delta');
  const playing = playInto(s, pcm);
  const started = await s.next('input_audio_buffer.speech_started');
  const cut = await s.next((e) => e.type === 'response.done' && e.response.id === first.response.id);
  console.log(`  cut-off: speech_started at ${started.at} ms, ${first.response.id} ${cut.response.status} at ${cut.at} ms`);
  if (sendInGap) s.send({ type: 'response.create', response: { instructions: 'Say exactly: Alert, the north gate alarm is active.' } });
  await playing;
  const stopped = await s.next('input_audio_buffer.speech_stopped').catch(() => null);
  await new Promise((r) => setTimeout(r, 6000));
  const after = s.events.filter((e) => e.at > cut.at && ['response.created', 'response.done', 'error', 'input_audio_buffer.speech_stopped', 'input_audio_buffer.committed'].includes(e.type))
    .map((e) => `${e.at} ms ${e.type}${e.response ? ` ${e.response.id} ${e.response.status || ''}` : ''}${e.error ? ` ${e.error.code}` : ''}`);
  console.log('  after the cut-off:\n    ' + after.join('\n    '));
  const replies = s.events.filter((e) => e.type === 'response.created' && e.at > cut.at);
  if (!sendInGap) {
    const reply = replies[0];
    console.log(reply ? `  → the person's reply started ${reply.at - cut.at} ms after the cut-off (${stopped ? reply.at - stopped.at : '?'} ms after speech_stopped)` : '  → no reply to the person');
  } else {
    console.log(`  → ${replies.length} response(s) started after the cut-off; check above whether one answers the person`);
  }
  s.close();
}

try {
  await checkA();
  console.log('\nRecording "the person"...');
  const pcm = await recordPerson();
  console.log(`  ${(pcm.length / (RATE * 2)).toFixed(1)} s of speech`);
  console.log('\nB. The person cuts in: the gap before their reply');
  await checkCutIn(pcm, false);
  console.log('\nC. An announcement sent in that gap');
  await checkCutIn(pcm, true);
} catch (e) {
  console.error(e.message);
  process.exit(1);
}
process.exit(0);
