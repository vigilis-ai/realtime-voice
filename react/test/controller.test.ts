// VoiceController beyond what the scenarios reach: connect timing and the offer, session config,
// instructions before ready, tool-call arguments, shutdown, reconnect, the peer failing, mic
// recovery, the stats report, every app hook, and a hook that throws.

import { afterEach, beforeEach, expect, test, vi } from 'vitest';
import { CallsEndpointError, ConnectTimeoutError, VoiceController, statsReportFrom, type VoiceEvent } from '../src/VoiceController';
import { FakePeerConnection, FakeTrack, fakeDocument, fakeMedia, installFakeBrowser } from './fakeBrowser';

beforeEach(() => { installFakeBrowser(); vi.useFakeTimers(); });
afterEach(() => { vi.useRealTimers(); vi.unstubAllGlobals(); });

type Options = ConstructorParameters<typeof VoiceController>[0];

async function opened(options: Partial<Options> = {}) {
  const sent: any[] = [];
  const events: VoiceEvent[] = [];
  const ready = vi.fn();
  const closed = vi.fn();
  const voice = new VoiceController({
    session: async () => ({ token: 'ek_test', callsUrl: 'https://example.test/calls' }),
    sessionConfig: () => [{ type: 'realtime', instructions: 'agent' }, { type: 'realtime', tools: [] }],
    initialInstructions: 'agent',
    onReady: ready,
    onClosed: closed,
    onEvent: (e) => events.push(e),
    ...options,
  });
  await voice.connect();
  const peer = FakePeerConnection.last!;
  const channel = peer.channel;
  channel.sink = (e) => sent.push(e);
  channel.open();
  return { voice, peer, channel, sent, events, ready, closed };
}

async function readyNow(options: Partial<Options> = {}) {
  const o = await opened(options);
  vi.advanceTimersByTime(1500);
  return o;
}

// connecting

test('posts the offer to the calls URL with the token', async () => {
  const fetchSpy = vi.fn(async () => ({ ok: true, status: 201, text: async () => 'v=0 answer' }));
  vi.stubGlobal('fetch', fetchSpy);
  await opened();
  expect(fetchSpy).toHaveBeenCalledWith('https://example.test/calls', expect.objectContaining({
    method: 'POST', body: 'v=0 offer',
    headers: expect.objectContaining({ Authorization: 'Bearer ek_test', 'Content-Type': 'application/sdp' }),
  }));
});

test('sends the session config at 500 ms and is ready 1 s later, holding speech until then', async () => {
  const { voice, sent, ready } = await opened();
  voice.instruct('EARLY');
  vi.advanceTimersByTime(499);
  expect(sent).toEqual([]);
  vi.advanceTimersByTime(1);
  expect(sent.map((e) => e.type)).toEqual(['session.update', 'session.update']);
  expect(voice.isReady()).toBe(false);
  vi.advanceTimersByTime(1000);
  expect(ready).toHaveBeenCalledOnce();
  expect(sent.at(-1)).toEqual({ type: 'response.create', response: { instructions: 'EARLY' } });
});

test('a failed connect reports a fatal error, stops the mic and throws', async () => {
  vi.stubGlobal('fetch', async () => ({ ok: false, status: 401, text: async () => '' }));
  const events: VoiceEvent[] = [];
  const onError = vi.fn();
  const voice = new VoiceController({ session: async () => ({ token: 'ek' }), sessionConfig: () => [], onEvent: (e) => events.push(e), onError });
  await expect(voice.connect()).rejects.toThrow('401');
  expect(events.at(-1)).toEqual({ type: 'error', code: 'connect_failed', message: 'Realtime calls endpoint answered 401', fatal: true, step: 'answer', host: 'api.openai.com', status: 401 });
  expect(onError).toHaveBeenCalledOnce();
  expect(FakeTrack.made[0].readyState).toBe('ended');
});

test('a failed connect names its step, on the error event and on connectFailure', async () => {
  const boom = new Error('boom');
  const peer = (method: string) => () => vi.spyOn(FakePeerConnection.prototype, method as 'createOffer').mockRejectedValueOnce(boom);
  const cases: [string, () => unknown, Partial<Options>][] = [
    ['peer', () => vi.stubGlobal('RTCPeerConnection', class { constructor() { throw boom; } }), {}],
    ['mic', () => { fakeMedia.failNext = boom; }, {}],
    ['offer', peer('createOffer'), {}],
    ['offer', peer('setLocalDescription'), {}],
    ['session', () => {}, { session: async () => { throw boom; } }],
    ['answer', () => vi.stubGlobal('fetch', async () => { throw boom; }), {}],
    ['remote_description', peer('setRemoteDescription'), {}],
  ];
  for (const [step, arrange, options] of cases) {
    installFakeBrowser();
    arrange();
    const { voice, events, onError, connecting } = timing(options);
    await expect(connecting, step).rejects.toBe(boom);
    const host = step === 'answer' ? { host: 'example.test' } : {};
    expect(events.at(-1)).toEqual({ type: 'error', code: 'connect_failed', message: 'boom', fatal: true, step, ...host });
    expect(voice.connectFailure).toEqual({ step, error: boom, timedOut: false, ...host });
    expect(onError).toHaveBeenCalledExactlyOnceWith(boom);
  }
});

test('a calls endpoint that refuses the offer gives its status and host; a connect that works clears the failure', async () => {
  vi.stubGlobal('fetch', async () => ({ ok: false, status: 503, text: async () => '' }));
  const { voice, connecting } = timing({});
  const error = await connecting.then(() => null, (e) => e);
  expect(error).toBeInstanceOf(CallsEndpointError);
  expect(error).toMatchObject({ status: 503, host: 'example.test' });
  expect(voice.connectFailure).toEqual({ step: 'answer', error, timedOut: false, host: 'example.test', status: 503 });
  installFakeBrowser();
  await voice.connect();
  expect(voice.connectFailure).toBeNull();
});

// connect timeout (CONTRACT §6; same tests as Swift ConnectTimeoutTests and Kotlin ConnectTimeoutTest)

/** A promise that never settles on its own, and records whether its signal aborted. */
function neverAnswers(signal?: AbortSignal) {
  const seen = { aborted: false };
  signal?.addEventListener('abort', () => { seen.aborted = true; });
  return { seen, promise: new Promise<never>(() => {}) };
}

function timing(options: Partial<Options>) {
  const events: VoiceEvent[] = [];
  const onError = vi.fn();
  const voice = new VoiceController({
    session: async () => ({ token: 'ek_test', callsUrl: 'https://example.test/calls' }),
    sessionConfig: () => [],
    onEvent: (e) => events.push(e),
    onError,
    ...options,
  });
  const connecting = voice.connect();
  connecting.catch(() => {});
  return { voice, events, onError, connecting };
}

test('a session mint that never answers fails at the deadline, aborted, and the connect ends as a failed one', async () => {
  let mint: ReturnType<typeof neverAnswers> | undefined;
  const { events, onError, connecting } = timing({ session: (signal) => (mint = neverAnswers(signal)).promise });
  await vi.advanceTimersByTimeAsync(19_999);
  expect(events.some((e) => e.type === 'error')).toBe(false);
  await vi.advanceTimersByTimeAsync(1);
  const error = await connecting.then(() => null, (e) => e);
  expect(error).toBeInstanceOf(ConnectTimeoutError);
  expect(error).toMatchObject({ step: 'session', afterMs: 20_000 });
  expect(mint!.seen.aborted).toBe(true);
  expect(events.at(-1)).toEqual({
    type: 'error', code: 'connect_timeout', step: 'session', fatal: true,
    message: 'Voice connect step "session" got no answer within 20000 ms',
  });
  expect(onError).toHaveBeenCalledWith(error);
  expect(FakeTrack.made[0].readyState).toBe('ended');
  expect(FakePeerConnection.last!.closed).toBe(true);
});

test('a voice-service call that never answers fails at the deadline with the request aborted', async () => {
  let call: ReturnType<typeof neverAnswers> | undefined;
  vi.stubGlobal('fetch', (_url: string, init: RequestInit) => (call = neverAnswers(init.signal ?? undefined)).promise);
  const { events, connecting } = timing({});
  await vi.advanceTimersByTimeAsync(20_000);
  const error = await connecting.then(() => null, (e) => e);
  expect(error).toMatchObject({ name: 'ConnectTimeoutError', step: 'answer', afterMs: 20_000 });
  expect(call!.seen.aborted).toBe(true);
  expect(events.at(-1)).toMatchObject({ type: 'error', code: 'connect_timeout', step: 'answer', fatal: true });
  expect(events.some((e) => e.type === 'connect.stage' && e.stage === 'answer')).toBe(false);
  expect(FakeTrack.made[0].readyState).toBe('ended');
  expect(FakePeerConnection.last!.closed).toBe(true);
});

test('an answer body that never arrives counts against the same deadline', async () => {
  let body: ReturnType<typeof neverAnswers> | undefined;
  vi.stubGlobal('fetch', async (_url: string, init: RequestInit) => ({
    ok: true, status: 201, text: () => (body = neverAnswers(init.signal ?? undefined)).promise,
  }));
  const { connecting } = timing({ connectTimeoutMs: 5_000 });
  await vi.advanceTimersByTimeAsync(5_000);
  await expect(connecting).rejects.toMatchObject({ step: 'answer', afterMs: 5_000 });
  expect(body!.seen.aborted).toBe(true);
});

test('each step gets its own deadline, and a connect within them is untouched', async () => {
  vi.stubGlobal('fetch', (_url: string) => new Promise((resolve) => setTimeout(() => resolve({ ok: true, status: 201, text: async () => 'v=0 answer' }), 15_000)));
  const { events, connecting } = timing({
    session: () => new Promise((resolve) => setTimeout(() => resolve({ token: 'ek_test' }), 15_000)),
  });
  await vi.advanceTimersByTimeAsync(30_000);
  await expect(connecting).resolves.toBeUndefined();
  expect(events.some((e) => e.type === 'connect.stage' && e.stage === 'answer')).toBe(true);
  expect(events.some((e) => e.type === 'error')).toBe(false);
});

test('a session mint that rejects when aborted is still a timeout', async () => {
  const { voice, events, connecting } = timing({
    session: (signal) => new Promise((_, reject) => signal!.addEventListener('abort', () => reject(new Error('aborted')))),
  });
  await vi.advanceTimersByTimeAsync(20_000);
  await expect(connecting).rejects.toBeInstanceOf(ConnectTimeoutError);
  expect(events.at(-1)).toMatchObject({ code: 'connect_timeout', step: 'session' });
  expect(voice.connectFailure?.timedOut).toBe(true);
});

test('a session mint that throws at once fails the connect and leaves no timer', async () => {
  const boom = new Error('boom');
  const { voice, connecting } = timing({ session: () => { throw boom; } });
  await expect(connecting).rejects.toBe(boom);
  expect(voice.connectFailure).toMatchObject({ step: 'session', timedOut: false });
  expect(vi.getTimerCount()).toBe(0);
});

test('connectTimeoutMs 0 turns the deadline off', async () => {
  const { events } = timing({ connectTimeoutMs: 0, session: () => new Promise<never>(() => {}) });
  await vi.advanceTimersByTimeAsync(10 * 60_000);
  expect(events.some((e) => e.type === 'error')).toBe(false);
});

// instructions, speech, context

test('an instructions update before ready is kept and sent once ready; the same text again sends nothing', async () => {
  const { voice, sent } = await opened();
  expect(voice.updateInstructions('new')).toBe(false);
  vi.advanceTimersByTime(1500);
  expect(sent.filter((e) => e.type === 'session.update').at(-1)).toEqual({ type: 'session.update', session: { type: 'realtime', instructions: 'new' } });
  const count = sent.length;
  expect(voice.updateInstructions('new')).toBe(true);
  expect(sent).toHaveLength(count);
});

test('instructions are shaped by the app before they go', async () => {
  const { voice, sent } = await readyNow({ shapeInstructions: (s) => `${s} [shape]` });
  voice.instruct('ALERT');
  expect(sent.at(-1)).toEqual({ type: 'response.create', response: { instructions: 'ALERT [shape]' } });
});

test('speak adds a user turn (with the app prefix) and asks for a reply', async () => {
  const { voice, sent } = await readyNow({ speakPrefix: '[system] ' });
  voice.speak('Session started');
  expect(sent.slice(-2)).toEqual([
    { type: 'conversation.item.create', item: { type: 'message', role: 'user', content: [{ type: 'input_text', text: '[system] Session started' }] } },
    { type: 'response.create' },
  ]);
});

test('context added before ready goes once ready, without asking for a reply', async () => {
  const { voice, sent } = await opened();
  voice.addContext('assistant', 'Earlier: the north gate was checked.');
  vi.advanceTimersByTime(1500);
  expect(sent.at(-1)).toEqual({ type: 'conversation.item.create', item: { type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'Earlier: the north gate was checked.' }] } });
  voice.addContext('user', 'note');
  expect(sent.at(-1).item.content[0]).toEqual({ type: 'input_text', text: 'note' });
  expect(sent.some((e) => e.type === 'response.create')).toBe(false);
});

test('addContext(text) adds one user message and asks for no reply', async () => {
  const { voice, sent } = await readyNow();
  const before = sent.length;
  voice.addContext('Gate 4 is closed for repairs.');
  expect(sent.slice(before)).toEqual([
    { type: 'conversation.item.create', item: { type: 'message', role: 'user', content: [{ type: 'input_text', text: 'Gate 4 is closed for repairs.' }] } },
  ]);
});

test('addContext(text, { images }) attaches the images after the text, in order', async () => {
  const { voice, sent } = await readyNow();
  const before = sent.length;
  voice.addContext('Photo 2 is on screen.', { images: ['data:image/jpeg;base64,AAA', 'data:image/jpeg;base64,BBB'] });
  expect(sent.slice(before)).toEqual([
    {
      type: 'conversation.item.create',
      item: {
        type: 'message',
        role: 'user',
        content: [
          { type: 'input_text', text: 'Photo 2 is on screen.' },
          { type: 'input_image', image_url: 'data:image/jpeg;base64,AAA' },
          { type: 'input_image', image_url: 'data:image/jpeg;base64,BBB' },
        ],
      },
    },
  ]);
});

test('images wait with their text before ready', async () => {
  const { voice, sent } = await opened();
  voice.addContext('A', { images: ['data:image/jpeg;base64,AAA'] });
  const before = sent.length;
  vi.advanceTimersByTime(1500);
  const context = sent.slice(before).find((e) => e.type === 'conversation.item.create');
  expect(context.item.content).toEqual([
    { type: 'input_text', text: 'A' },
    { type: 'input_image', image_url: 'data:image/jpeg;base64,AAA' },
  ]);
});

test('context goes at once while a response runs', async () => {
  const { voice, channel, sent } = await readyNow();
  channel.deliver({ type: 'response.created', response: { id: 'r1' } });
  const before = sent.length;
  voice.addContext('NOTE');
  expect(sent.slice(before).map((e) => e.type)).toEqual(['conversation.item.create']);
});

test('context goes at once while a tool call is unanswered', async () => {
  const { voice, channel, sent } = await readyNow();
  channel.deliver({ type: 'response.created', response: { id: 'r1' } });
  channel.deliver({ type: 'response.function_call_arguments.done', name: 'lookup', call_id: 'c1', arguments: '{}' });
  channel.deliver({ type: 'response.done', response: { id: 'r1' } });
  const before = sent.length;
  voice.addContext('NOTE');
  expect(sent.slice(before).map((e) => e.type)).toEqual(['conversation.item.create']);
});

test('context before ready waits, then goes in order ahead of announcements', async () => {
  const { voice, sent } = await opened();
  voice.addContext('A');
  voice.instruct('ALERT');
  voice.addContext('B');
  const before = sent.length;
  vi.advanceTimersByTime(1500);
  const after = sent.slice(before).filter((e) => e.type !== 'session.update');
  expect(after.map((e) => e.item?.content?.[0]?.text ?? e.type)).toEqual(['A', 'B', 'response.create']);
});

/** Opens the newest connection's channel onto `sent` and waits until it is ready. */
function reopen(sent: any[]): void {
  const channel = FakePeerConnection.last!.channel;
  channel.sink = (e) => sent.push(e);
  channel.open();
  vi.advanceTimersByTime(1500);
}

test('a reconnect keeps context still waiting; a shutdown drops it', async () => {
  const { voice, channel, sent } = await readyNow();
  channel.close();
  voice.addContext('NOTE');
  await voice.reconnect();
  reopen(sent);
  const contexts = sent.filter((e) => e.type === 'conversation.item.create').map((e) => e.item.content[0].text);
  expect(contexts).toEqual(['NOTE']);
  expect(sent.some((e) => e.type === 'response.create')).toBe(false);
  FakePeerConnection.last!.channel.close();
  voice.addContext('DROPPED');
  voice.shutdown();
  await voice.connect();
  reopen(sent);
  expect(sent.filter((e) => e.type === 'conversation.item.create')).toHaveLength(1);
});

test('context too large for the data channel is not sent', async () => {
  const { voice, peer, sent, events } = await readyNow();
  peer.sctp = { maxMessageSize: 100 };
  const before = sent.length;
  voice.addContext('x'.repeat(200));
  expect(sent.slice(before)).toEqual([]);
  expect(events.at(-1)).toMatchObject({ type: 'message.tooLarge', eventType: 'conversation.item.create', limit: 100 });
});

test('a tool call reaches the app with parsed arguments, and every event reaches the observer', async () => {
  const calls: unknown[] = [];
  const seen: string[] = [];
  const { channel } = await readyNow({ onToolCall: (...a) => calls.push(a), onServerEvent: (e) => seen.push(e.type) });
  channel.deliver({ type: 'response.function_call_arguments.done', name: 'lookup', call_id: 'c1', arguments: '{"site":"A"}' });
  expect(calls).toEqual([['lookup', 'c1', { site: 'A' }, '{"site":"A"}']]);
  expect(seen).toEqual(['response.function_call_arguments.done']);
});

test('an event larger than the data channel takes is not sent', async () => {
  const { voice, peer, sent, events } = await readyNow();
  peer.sctp = { maxMessageSize: 100 };
  expect(voice.sendEvent({ type: 'conversation.item.create', text: 'x'.repeat(200) })).toBe(false);
  expect(sent.at(-1)?.type).not.toBe('conversation.item.create');
  expect(events.at(-1)).toMatchObject({ type: 'message.tooLarge', eventType: 'conversation.item.create', limit: 100 });
});

// ending and reconnecting

test('shutdown cancels and clears before closing, and drops everything waiting', async () => {
  const { voice, channel, sent, events, closed } = await readyNow();
  channel.deliver({ type: 'response.created', response: { id: 'r1' } });
  voice.instruct('ALERT');
  voice.shutdown();
  expect(sent.slice(-2)).toEqual([{ type: 'response.cancel' }, { type: 'input_audio_buffer.clear' }]);
  expect(channel.readyState).toBe('closed');
  expect(voice.isReady()).toBe(false);
  expect(events.at(-1)).toEqual({ type: 'closed', reason: 'shutdown' });
  expect(closed).toHaveBeenCalledOnce();
  expect(FakeTrack.made[0].readyState).toBe('ended');
});

test('the channel closing reports closed once and stops sending', async () => {
  const { voice, channel, events, closed } = await readyNow();
  channel.close();
  expect(events.at(-1)).toEqual({ type: 'closed', reason: 'channel_closed' });
  expect(closed).toHaveBeenCalledOnce();
  expect(voice.isReady()).toBe(false);
});

test('the peer failing reports closed', async () => {
  const { peer, events } = await readyNow();
  peer.fail();
  expect(events.at(-1)).toEqual({ type: 'closed', reason: 'peer_failed', iceState: 'new', visibility: 'visible' });
});

// a dropped peer (CONTRACT §6; same tests as Swift PeerWatchTests and Kotlin PeerWatchTest)

const closes = (events: VoiceEvent[]) => events.filter((e) => e.type === 'closed');

test('a peer that stays disconnected past the grace ends the session, once', async () => {
  const { voice, peer, events, closed } = await readyNow();
  peer.ice('disconnected');
  fakeDocument.visibilityState = 'hidden';
  vi.advanceTimersByTime(14_999);
  expect(closes(events)).toEqual([]);
  expect(voice.isReady()).toBe(true);
  vi.advanceTimersByTime(1);
  expect(closes(events)).toEqual([{ type: 'closed', reason: 'peer_disconnected', iceState: 'disconnected', visibility: 'hidden' }]);
  expect(closed).toHaveBeenCalledOnce();
  expect(voice.isReady()).toBe(false);
  peer.ice('failed');
  expect(closes(events)).toHaveLength(1);
});

test('a peer that recovers within the grace carries on, and a later drop gets the whole grace', async () => {
  const { voice, peer, events } = await readyNow();
  peer.ice('disconnected');
  vi.advanceTimersByTime(14_000);
  peer.ice('connected');
  vi.advanceTimersByTime(60_000);
  expect(closes(events)).toEqual([]);
  expect(voice.isReady()).toBe(true);
  peer.ice('disconnected');
  vi.advanceTimersByTime(14_999);
  expect(closes(events)).toEqual([]);
  vi.advanceTimersByTime(1);
  expect(closes(events)).toHaveLength(1);
});

test('a peer that fails during the grace ends the session at once', async () => {
  const { peer, events } = await readyNow();
  peer.ice('disconnected');
  vi.advanceTimersByTime(1_000);
  peer.ice('failed');
  expect(closes(events)).toEqual([{ type: 'closed', reason: 'peer_failed', iceState: 'failed', visibility: 'visible' }]);
  vi.advanceTimersByTime(60_000);
  expect(closes(events)).toHaveLength(1);
});

test('the grace is configurable, and 0 leaves the end to a failed peer', async () => {
  const short = await readyNow({ disconnectGraceMs: 2_000 });
  short.peer.ice('disconnected');
  vi.advanceTimersByTime(2_000);
  expect(closes(short.events)).toHaveLength(1);
  const off = await readyNow({ disconnectGraceMs: 0 });
  off.peer.ice('disconnected');
  vi.advanceTimersByTime(10 * 60_000);
  expect(closes(off.events)).toEqual([]);
  off.peer.ice('failed');
  expect(closes(off.events)).toHaveLength(1);
});

test('only ICE starts, ends and confirms the grace', async () => {
  const { peer, events } = await readyNow();
  const connection = (state: string) => { peer.connectionState = state; peer.onconnectionstatechange?.(); };
  peer.ice('connected');
  connection('disconnected');
  vi.advanceTimersByTime(60_000);
  expect(closes(events)).toEqual([]);
  peer.ice('disconnected');
  vi.advanceTimersByTime(10_000);
  peer.ice('connected');   // recovered, with connectionState still behind
  vi.advanceTimersByTime(60_000);
  expect(closes(events)).toEqual([]);
});

/** Connects with the handshake's last step held open, so the peer can change during it. */
function connectingPeer() {
  let finish = () => {};
  vi.spyOn(FakePeerConnection.prototype, 'setRemoteDescription').mockImplementationOnce(() => new Promise((r) => { finish = r; }));
  return { ...timing({}), finish: () => finish() };
}

test('a peer that fails while connecting fails the connect, and is not also reported closed', async () => {
  const { voice, events, connecting, finish } = connectingPeer();
  await vi.advanceTimersByTimeAsync(0);
  FakePeerConnection.last!.ice('failed');
  expect(events.some((e) => e.type === 'closed' || e.type === 'error')).toBe(false);
  finish();
  await expect(connecting).rejects.toThrow('lost while connecting');
  expect(voice.connectFailure?.step).toBe('remote_description');
  expect(closes(events)).toEqual([]);
  expect(FakePeerConnection.last!.closed).toBe(true);
});

test('a channel that closes while connecting fails the connect', async () => {
  const { events, connecting, finish } = connectingPeer();
  await vi.advanceTimersByTimeAsync(0);
  FakePeerConnection.last!.channel.close();
  finish();
  await expect(connecting).rejects.toThrow('lost while connecting');
  expect(closes(events)).toEqual([]);
});

test('a drop while connecting gets its whole grace once connected, and a later one is still reported', async () => {
  const { events, connecting, finish } = connectingPeer();
  await vi.advanceTimersByTimeAsync(0);
  const peer = FakePeerConnection.last!;
  peer.ice('disconnected');
  await vi.advanceTimersByTimeAsync(60_000);
  finish();
  await connecting;
  vi.advanceTimersByTime(14_000);
  expect(closes(events)).toEqual([]);
  peer.ice('connected');
  peer.ice('disconnected');
  vi.advanceTimersByTime(15_000);
  expect(closes(events)).toMatchObject([{ reason: 'peer_disconnected' }]);
});

test('shutdown while the answer is applied ends the connect with nothing left listening', async () => {
  const { voice, connecting, finish } = connectingPeer();
  await vi.advanceTimersByTimeAsync(0);
  voice.shutdown();
  finish();
  await connecting;
  expect(voice.peerConnection).toBeNull();
  expect(fakeMedia.count('devicechange')).toBe(0);
});

test('shutdown, reconnect and a newer connect end the grace', async () => {
  const stopped = await readyNow();
  stopped.peer.ice('disconnected');
  stopped.voice.shutdown();
  const again = await readyNow();
  again.peer.ice('disconnected');
  await again.voice.reconnect();
  const newer = await readyNow();
  newer.peer.ice('disconnected');
  await newer.voice.connect();
  vi.advanceTimersByTime(60_000);
  expect(closes(stopped.events)).toEqual([{ type: 'closed', reason: 'shutdown' }]);
  expect(closes(again.events)).toEqual([]);
  expect(closes(newer.events)).toEqual([]);
});

test('reconnect while ready: a new peer and session, announcements kept, calls and turns dropped', async () => {
  const mint = vi.fn(async () => ({ token: 'ek_test' }));
  const { voice, channel, events } = await readyNow({ session: mint });
  channel.deliver({ type: 'response.created', response: { id: 'r1' } });
  channel.deliver({ type: 'response.function_call_arguments.done', name: 'lookup', call_id: 'c1', arguments: '{}' });
  voice.speak('turn');
  voice.instruct('ALERT');
  const old = FakePeerConnection.last!;
  await voice.reconnect();
  expect(old.closed).toBe(true);
  expect(mint).toHaveBeenCalledTimes(2);
  const sent: any[] = [];
  const fresh = FakePeerConnection.last!;
  expect(fresh).not.toBe(old);
  fresh.channel.sink = (e) => sent.push(e);
  fresh.channel.open();
  vi.advanceTimersByTime(1500);
  expect(sent.filter((e) => e.type === 'response.create')).toEqual([{ type: 'response.create', response: { instructions: 'ALERT' } }]);
  voice.sendToolResult('c1', '{}');   // the old conversation's call: dropped
  expect(sent.some((e) => e.item?.type === 'function_call_output')).toBe(false);
  expect(events.map((e) => e.type)).toContain('reconnecting');
  expect(events.at(-1)?.type === 'reconnected' || events.some((e) => e.type === 'reconnected')).toBe(true);
  expect(events.filter((e) => e.type === 'closed')).toEqual([]);
});

test('reconnect before the first connection was ready keeps what was waiting', async () => {
  const { voice } = await opened();
  voice.instruct('ALERT');
  voice.updateInstructions('new');
  await voice.reconnect();
  const sent: any[] = [];
  const fresh = FakePeerConnection.last!;
  fresh.channel.sink = (e) => sent.push(e);
  fresh.channel.open();
  vi.advanceTimersByTime(1500);
  expect(sent.filter((e) => e.type === 'session.update').at(-1).session.instructions).toBe('new');
  expect(sent.at(-1)).toEqual({ type: 'response.create', response: { instructions: 'ALERT' } });
});

test('events from the old connection after a reconnect do nothing', async () => {
  const calls: string[] = [];
  const { voice, channel } = await readyNow({ onToolCall: (n) => calls.push(n) });
  await voice.reconnect();
  channel.deliver({ type: 'response.function_call_arguments.done', name: 'lookup', call_id: 'c1', arguments: '{}' });
  expect(calls).toEqual([]);
});

// tool arguments and the peer, for the app

test('a tool call carries its raw arguments, and args are {} when they do not parse', async () => {
  const onToolCall = vi.fn();
  const { channel } = await readyNow({ onToolCall });
  const call = (callId: string, args?: string) =>
    channel.deliver({ type: 'response.function_call_arguments.done', name: 'lookup', call_id: callId, arguments: args });
  call('c1', '{"gate":4}');
  call('c2', '{"gate":');
  call('c3');
  expect(onToolCall.mock.calls).toEqual([
    ['lookup', 'c1', { gate: 4 }, '{"gate":4}'],
    ['lookup', 'c2', {}, '{"gate":'],
    ['lookup', 'c3', {}, ''],
  ]);
});

test('peerConnection is null after a failed connect, and shutdown still reports closed', async () => {
  const { voice, events, connecting } = timing({ session: async () => { throw new Error('boom'); } });
  await connecting.catch(() => {});
  expect(voice.peerConnection).toBeNull();
  voice.shutdown();
  expect(closes(events)).toEqual([{ type: 'closed', reason: 'shutdown' }]);
});

test('peerConnection is the current peer: replaced by a reconnect, null after shutdown', async () => {
  const { voice, peer } = await readyNow();
  expect(voice.peerConnection).toBe(peer);
  await voice.reconnect();
  expect(voice.peerConnection).not.toBe(peer);
  expect(voice.peerConnection).toBe(FakePeerConnection.last);
  voice.shutdown();
  expect(voice.peerConnection).toBeNull();
});

// mic recovery

test('a mic track that ends is replaced on the same call, and the session carries on', async () => {
  const { voice, peer, sent, events } = await readyNow();
  const first = FakeTrack.made[0];
  first.end();
  await vi.waitFor(() => expect(events.some((e) => e.type === 'audio.recovered')).toBe(true));
  const second = FakeTrack.made[1];
  expect(peer.senders[0].replaced).toEqual([second]);
  expect(events.find((e) => e.type === 'audio.recovered')).toEqual({ type: 'audio.recovered', reason: 'mic_track_ended', actions: ['mic_reacquired'] });
  expect(FakePeerConnection.all).toHaveLength(1);   // no new connection
  voice.instruct('ALERT');
  expect(sent.at(-1)).toEqual({ type: 'response.create', response: { instructions: 'ALERT' } });
  // The new track is watched: ending it recovers again.
  second.end();
  await vi.waitFor(() => expect(peer.senders[0].replaced).toHaveLength(2));
});

test('a muted mic keeps its mute through recovery', async () => {
  const { voice } = await readyNow();
  voice.muteMic();
  FakeTrack.made[0].end();
  await vi.waitFor(() => expect(FakeTrack.made).toHaveLength(2));
  await vi.waitFor(() => expect(voice.isMuted).toBe(true));
  expect(FakeTrack.made[1].enabled).toBe(false);
});

test('a mic that cannot be re-acquired is reported, not thrown', async () => {
  const { events } = await readyNow();
  fakeMedia.failNext = Object.assign(new Error('Permission denied'), { name: 'NotAllowedError' });
  FakeTrack.made[0].end();
  await vi.waitFor(() => expect(events.at(-1)).toEqual({
    type: 'audio.recoveryFailed', reason: 'mic_track_ended', message: 'Permission denied', name: 'NotAllowedError', trackState: 'ended', trackMuted: false,
  }));
});

test('nothing is recovered while the page is hidden; it happens when the page is visible again', async () => {
  const { events } = await readyNow();
  fakeDocument.visibilityState = 'hidden';
  FakeTrack.made[0].end();
  await Promise.resolve();
  expect(fakeMedia.calls).toBe(1);
  fakeDocument.visibilityState = 'visible';
  fakeDocument.dispatch('visibilitychange');
  await vi.waitFor(() => expect(events.find((e) => e.type === 'audio.recovered')).toMatchObject({ reason: 'page_visible' }));
});

test('a device change with a healthy mic does nothing', async () => {
  const { events } = await readyNow();
  fakeMedia.dispatch('devicechange');
  await Promise.resolve();
  expect(fakeMedia.calls).toBe(1);
  expect(events.some((e) => e.type === 'audio.recovered' || e.type === 'audio.recoveryFailed')).toBe(false);
});

test('shutdown stops listening for route changes', async () => {
  const { voice } = await readyNow();
  expect(fakeMedia.count('devicechange')).toBe(1);
  voice.shutdown();
  expect(fakeMedia.count('devicechange')).toBe(0);
  expect(fakeDocument.count('visibilitychange')).toBe(0);
});

test('a connect that a newer one overtakes closes its own peer and stops its mic', async () => {
  const events: VoiceEvent[] = [];
  const voice = new VoiceController({ session: async () => ({ token: 'ek' }), sessionConfig: () => [], onEvent: (e) => events.push(e) });
  const first = voice.connect();
  const second = voice.connect();
  await Promise.all([first, second]);
  const [peer1, peer2] = FakePeerConnection.all;
  expect(peer1.closed).toBe(true);
  expect(FakeTrack.made[0].readyState).toBe('ended');
  expect(peer2.closed).toBe(false);
  expect(FakeTrack.made[1].readyState).toBe('live');
  expect(events.filter((e) => e.type === 'connect.superseded')).toHaveLength(1);
});

test('connect on a live connection replaces it, leaving no mic running', async () => {
  const { voice } = await readyNow();
  await voice.connect();
  expect(FakePeerConnection.all[0].closed).toBe(true);
  expect(FakeTrack.made[0].readyState).toBe('ended');
  expect(FakeTrack.made[1].readyState).toBe('live');
});

test('what is asked for while a live connection is being replaced waits for the new one', async () => {
  const { voice } = await readyNow();
  const replacing = voice.connect();
  voice.instruct('ALERT');
  await replacing;
  const sent: any[] = [];
  const { channel } = FakePeerConnection.last!;
  channel.sink = (e) => sent.push(e);
  channel.open();
  vi.advanceTimersByTime(1500);
  expect(sent.at(-1)).toEqual({ type: 'response.create', response: { instructions: 'ALERT' } });
});

test('connect on a live connection drops the old conversation and keeps its announcements', async () => {
  const { voice, channel } = await readyNow();
  channel.deliver({ type: 'response.created', response: { id: 'r1' } });
  channel.deliver({ type: 'response.function_call_arguments.done', name: 'lookup', call_id: 'c1', arguments: '{}' });
  voice.instruct('ALERT');
  await voice.connect();
  const sent: any[] = [];
  const fresh = FakePeerConnection.last!.channel;
  fresh.sink = (e) => sent.push(e);
  fresh.open();
  vi.advanceTimersByTime(40_000);   // past the old call's timeout
  expect(sent.filter((e) => e.type !== 'session.update')).toEqual([{ type: 'response.create', response: { instructions: 'ALERT' } }]);
});

test('what an unready session started does not hold the next one, and what waited stays', async () => {
  const { voice, channel } = await opened();   // open, not ready
  voice.speak('hello');
  channel.deliver({ type: 'response.created', response: { id: 'r1' } });
  channel.deliver({ type: 'response.function_call_arguments.done', name: 'lookup', call_id: 'c1', arguments: '{}' });
  await voice.connect();
  const sent: any[] = [];
  const fresh = FakePeerConnection.last!.channel;
  fresh.sink = (e) => sent.push(e);
  fresh.open();
  vi.advanceTimersByTime(1500);
  expect(sent.map((e) => e.type).slice(-2)).toEqual(['conversation.item.create', 'response.create']);
});

test('a turn asked for before the first connection survives a failed connect', async () => {
  const voice = new VoiceController({ session: async () => ({ token: 'ek' }), sessionConfig: () => [] });
  voice.speak('hello');
  fakeMedia.failNext = new Error('boom');
  await voice.connect().catch(() => {});
  await voice.connect();
  const sent: any[] = [];
  const { channel } = FakePeerConnection.last!;
  channel.sink = (e) => sent.push(e);
  channel.open();
  vi.advanceTimersByTime(1500);
  expect(sent.map((e) => e.type)).toEqual(['conversation.item.create', 'response.create']);
});

test('a send that throws is reported and returns false', async () => {
  const { voice, channel, events } = await readyNow();
  channel.send = () => { throw new Error('OperationError'); };
  expect(voice.sendEvent({ type: 'response.create' })).toBe(false);
  expect(events.at(-1)).toEqual({ type: 'message.sendFailed', eventType: 'response.create', bytes: 26, message: 'OperationError' });
});

test('sizes are UTF-8 bytes, as the data channel counts them', async () => {
  const { voice, peer, events } = await readyNow();
  peer.sctp = { maxMessageSize: 60 };
  expect(voice.maxMessageSize).toBe(60);
  // 25 characters, 50 bytes of text: under the limit as a string, over it in bytes.
  const event = { type: 'x', t: 'é'.repeat(25) };
  const text = JSON.stringify(event);
  expect(text.length).toBeLessThanOrEqual(60);
  expect(voice.sendEvent(event)).toBe(false);
  expect(events.at(-1)).toMatchObject({ type: 'message.tooLarge', bytes: new TextEncoder().encode(text).length, limit: 60 });
});

test('the data channel limit is undefined until there is a peer that reports one', async () => {
  const voice = new VoiceController({ session: async () => ({ token: 'ek' }), sessionConfig: () => [] });
  expect(voice.maxMessageSize).toBeUndefined();
});

test('playback refused by the browser is reported', async () => {
  fakeDocument.blockPlay = true;
  const { events } = await readyNow();
  await vi.waitFor(() => expect(events).toContainEqual({ type: 'audio.playbackBlocked', message: 'play() needs a user gesture', name: 'NotAllowedError' }));
});

// stats (CONTRACT §4)

test('the stats report has the audio entries and the chosen pair, numbers only', async () => {
  const { voice, peer } = await readyNow();
  peer.stats = [
    { id: 'in', type: 'inbound-rtp', kind: 'audio', packetsLost: 2, jitter: 0.01, codecId: 'x' },
    { id: 'invid', type: 'inbound-rtp', kind: 'video', packetsLost: 99 },
    { id: 'out', type: 'outbound-rtp', kind: 'audio', packetsSent: 50 },
    { id: 'src', type: 'media-source', kind: 'audio', audioLevel: 0.2 },
    { id: 'p1', type: 'candidate-pair', state: 'succeeded', nominated: true, currentRoundTripTime: 0.08 },
    { id: 'p2', type: 'candidate-pair', state: 'failed', nominated: true, currentRoundTripTime: 9 },
  ];
  const report = await voice.statsReport();
  expect(report).toMatchObject({
    inboundAudio: { packetsLost: 2, jitter: 0.01 },
    outboundAudio: { packetsSent: 50 },
    micSource: { audioLevel: 0.2 },
    candidatePair: { currentRoundTripTime: 0.08 },
  });
  expect(report!.inboundAudio).not.toHaveProperty('codecId');
  expect(typeof report!.takenAt).toBe('number');
});

test("the transport's selected pair wins over a nominated one", () => {
  const report = statsReportFrom([
    { type: 'transport', selectedCandidatePairId: 'p2' },
    { id: 'p1', type: 'candidate-pair', state: 'succeeded', nominated: true, currentRoundTripTime: 1 },
    { id: 'p2', type: 'candidate-pair', state: 'succeeded', currentRoundTripTime: 2 },
  ], 0);
  expect(report.candidatePair).toEqual({ currentRoundTripTime: 2 });
  expect(report.candidatePairState).toBe('succeeded');
});

test('a pair that has not succeeded reports its state and no numbers', () => {
  const report = statsReportFrom([{ id: 'p1', type: 'candidate-pair', state: 'in-progress', nominated: true, currentRoundTripTime: 1 }], 0);
  expect(report.candidatePair).toEqual({});
  expect(report.candidatePairState).toBe('in-progress');
  expect(statsReportFrom([], 0).candidatePairState).toBeNull();
});

test('no peer, no stats', async () => {
  const voice = new VoiceController({ session: async () => ({ token: 'ek' }), sessionConfig: () => [] });
  expect(await voice.statsReport()).toBeNull();
});

// hooks

test('every hook event fires once, in order', async () => {
  vi.stubGlobal('fetch', async () => ({ ok: true, status: 201, text: async () => 'v=0 the answer' }));
  const { channel, events, voice } = await readyNow({ onToolCall: () => {} });
  const types = () => events.map((e) => e.type);
  expect(types()).toEqual(['connect.stage', 'connect.stage', 'sdp.offer', 'connect.stage', 'sdp.answer', 'connect.stage', 'config.sent', 'connect.stage', 'connect.stage']);
  expect(events.filter((e) => e.type === 'connect.stage').map((e: any) => e.stage)).toEqual(['peer', 'mic', 'answer', 'channel_open', 'config_sent', 'ready']);
  expect(events.find((e) => e.type === 'sdp.offer')).toEqual({ type: 'sdp.offer', sdp: 'v=0 offer' });
  expect(events.find((e) => e.type === 'sdp.answer')).toEqual({ type: 'sdp.answer', sdp: 'v=0 the answer' });
  expect((events.find((e) => e.type === 'config.sent') as any).bytes).toHaveLength(2);
  events.length = 0;

  channel.deliver({ type: 'session.updated', session: { instructions: 'agent' } });
  channel.deliver({ type: 'session.updated', session: { instructions: 'agent' } });   // already confirmed
  channel.deliver({ type: 'input_audio_buffer.speech_started' });
  channel.deliver({ type: 'input_audio_buffer.speech_stopped' });
  channel.deliver({ type: 'conversation.item.input_audio_transcription.completed', item_id: 'i1', transcript: 'check the gate' });
  channel.deliver({ type: 'response.created', response: { id: 'r1' } });
  channel.deliver({ type: 'output_audio_buffer.started' });
  channel.deliver({ type: 'response.function_call_arguments.done', name: 'lookup', call_id: 'c1', arguments: '{}' });
  voice.sendToolResult('c1', '{"ok":true}');
  channel.deliver({ type: 'response.output_audio_transcript.done', transcript: 'Checking.' });
  channel.deliver({ type: 'output_audio_buffer.stopped' });
  channel.deliver({ type: 'response.done', response: { id: 'r1', status: 'completed', usage: { total_tokens: 42 } } });
  voice.instruct('ALERT');   // the continuation goes first, so this waits
  channel.deliver({ type: 'error', error: { code: 'conversation_already_has_active_response', message: 'busy' } });
  channel.deliver({ type: 'error', error: { code: 'invalid_value', message: 'bad' } });

  expect(types()).toEqual([
    'config.confirmed', 'speech.started', 'speech.stopped', 'transcript', 'response.started', 'audio.started',
    'tool.started', 'tool.finished', 'transcript', 'audio.stopped', 'response.finished', 'usage',
    'response.refused', 'error', 'error',
  ]);
  expect(events).toContainEqual({ type: 'config.confirmed', field: 'instructions', echoes: 1 });
  expect(events).toContainEqual({ type: 'transcript', role: 'user', text: 'check the gate', itemId: 'i1' });
  expect(events).toContainEqual({ type: 'transcript', role: 'assistant', text: 'Checking.' });
  expect(events).toContainEqual({ type: 'response.started', id: 'r1', metadata: {} });
  expect(events).toContainEqual({ type: 'response.finished', id: 'r1', status: 'completed', metadata: {} });
  expect(events).toContainEqual({ type: 'usage', responseId: 'r1', usage: { total_tokens: 42 } });
  expect(events).toContainEqual({ type: 'tool.finished', name: 'lookup', callId: 'c1', ms: 0, outcome: 'ok', chars: 11 });
  expect(events).toContainEqual({ type: 'response.refused', item: 'continuation', requeued: true });
  expect(events).toContainEqual({ type: 'error', code: 'invalid_value', message: 'bad', fatal: false });
});

test('a tool result for no call is reported as dropped', async () => {
  const { voice, events } = await readyNow();
  voice.sendToolResult('nope', '{}');
  expect(events.at(-1)).toMatchObject({ type: 'tool.finished', callId: 'nope', outcome: 'dropped' });
});

test('a hook that throws never breaks the session', async () => {
  const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
  const { voice, channel, sent } = await readyNow({
    onEvent: () => { throw new Error('telemetry broke'); },
    onServerEvent: () => { throw new Error('observer broke'); },
    onToolCall: () => { throw new Error('tool runner broke'); },
    onNotice: () => { throw new Error('notice broke'); },
  });
  channel.deliver({ type: 'response.created', response: { id: 'r1' } });
  channel.deliver({ type: 'response.function_call_arguments.done', name: 'lookup', call_id: 'c1', arguments: '{}' });
  channel.deliver({ type: 'response.done', response: { id: 'r1', status: 'completed' } });
  voice.sendToolResult('c1', 'x'.repeat(60_000));   // oversized: a notice, which throws
  expect(sent.slice(-2).map((e) => e.type)).toEqual(['conversation.item.create', 'response.create']);
  voice.instruct('ALERT');
  expect(voice.isReady()).toBe(true);
  expect(warn).toHaveBeenCalled();
  warn.mockRestore();
});
