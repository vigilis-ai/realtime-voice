// The engine's three safeguards (CONTRACT §6): a tool that
// never answers is answered with an error after `toolTimeoutMs`; an output over
// `maxToolOutputChars` is replaced by a discard notice; the session config is checked against the
// `session.updated` echoes; plus the transcription vocabulary. Same tests as Swift `SafeguardTests`
// and Kotlin `SafeguardTest`. On web the app builds the session payloads, so the engine merges the
// vocabulary (and the mint's model) into the app's `audio.input.transcription`.

import { afterEach, beforeEach, expect, test, vi } from 'vitest';
import {
  VoiceController, TOOL_TIMEOUT_OUTPUT, transcriptionModelTakesKeywords, type RealtimeVoiceNotice,
} from '../src/VoiceController';
import { FakePeerConnection, installFakeBrowser } from './fakeBrowser';

beforeEach(() => { installFakeBrowser(); vi.useFakeTimers(); });
afterEach(() => { vi.useRealTimers(); vi.unstubAllGlobals(); });

const withTools = () => [{ type: 'realtime', instructions: 'agent' }, { type: 'realtime', tools: [{ name: 'lookup' }] }];

async function ready(options: Partial<ConstructorParameters<typeof VoiceController>[0]> = {}) {
  const sent: any[] = [];
  const notices: RealtimeVoiceNotice[] = [];
  const voice = new VoiceController({
    session: async () => ({ token: 'ek_test' }),
    sessionConfig: withTools,
    initialInstructions: 'agent',
    onToolCall: () => {},
    onNotice: (n) => notices.push(n),
    ...options,
  });
  await voice.connect();
  const channel = FakePeerConnection.last!.channel;
  channel.sink = (e) => sent.push(e);
  channel.open();
  vi.advanceTimersByTime(1500);
  return { voice, channel, sent, notices };
}

function toolCall(channel: any, callId: string, name = 'lookup') {
  channel.deliver({ type: 'response.created', response: { id: 'r1' } });
  channel.deliver({ type: 'response.function_call_arguments.done', call_id: callId, name, arguments: '{}' });
  channel.deliver({ type: 'response.done', response: { id: 'r1', status: 'completed', output: [{ type: 'function_call', call_id: callId }] } });
}

const outputs = (sent: any[]) => sent
  .filter((e) => e.type === 'conversation.item.create' && e.item?.type === 'function_call_output')
  .map((e) => e.item.output);

// tool timeout

test('a tool that never answers is answered with an error', async () => {
  const { voice, channel, sent, notices } = await ready();
  toolCall(channel, 'c1');
  vi.advanceTimersByTime(30_000);
  expect(outputs(sent)).toEqual([TOOL_TIMEOUT_OUTPUT]);
  expect(notices).toContainEqual({ kind: 'toolTimedOut', name: 'lookup', callId: 'c1', afterMs: 30_000 });
  voice.sendToolResult('c1', '{}');   // late: dropped
  expect(outputs(sent)).toHaveLength(1);
});

test('a tool that answers in time is left alone', async () => {
  const { voice, channel, sent, notices } = await ready();
  toolCall(channel, 'c1');
  voice.sendToolResult('c1', '{"ok":true}');
  vi.advanceTimersByTime(30_000);
  expect(outputs(sent)).toEqual(['{"ok":true}']);
  expect(notices.filter((n) => n.kind.startsWith('tool'))).toEqual([]);
});

test('the timeout is configurable', async () => {
  const { channel, notices } = await ready({ toolTimeoutMs: 5_000 });
  toolCall(channel, 'c1');
  vi.advanceTimersByTime(5_000);
  expect(notices).toContainEqual({ kind: 'toolTimedOut', name: 'lookup', callId: 'c1', afterMs: 5_000 });
});

test('the timeout output is configurable', async () => {
  const { channel, sent } = await ready({ toolTimeoutOutput: '{"error":"No answer yet"}' });
  toolCall(channel, 'c1');
  vi.advanceTimersByTime(30_000);
  expect(outputs(sent)).toEqual(['{"error":"No answer yet"}']);
});

// oversized output

test('an output over the limit is replaced by a discard notice', async () => {
  const { voice, channel, sent, notices } = await ready({ maxToolOutputChars: 10 });
  toolCall(channel, 'c1', 'site_report');
  voice.sendToolResult('c1', 'x'.repeat(11));
  const notice = JSON.parse(outputs(sent)[0]);
  expect(notice).toMatchObject({
    toolName: 'site_report', originalSizeBytes: 11,
    error: 'Tool result exceeded the realtime channel size limit and was discarded.',
  });
  expect(notices).toContainEqual({ kind: 'toolOutputDiscarded', name: 'site_report', callId: 'c1', chars: 11, limit: 10 });
});

test('an output at the limit goes as is', async () => {
  const { voice, channel, sent } = await ready({ maxToolOutputChars: 10 });
  toolCall(channel, 'c1');
  voice.sendToolResult('c1', 'x'.repeat(10));
  expect(outputs(sent)).toEqual(['x'.repeat(10)]);
});

// config echo check (deadlines count from the config at 500 ms)

test('a confirmed config raises nothing', async () => {
  const { channel, notices } = await ready();
  channel.deliver({ type: 'session.updated', session: { instructions: 'agent', tools: [{ name: 'lookup' }] } });
  vi.advanceTimersByTime(45_000);
  expect(notices).toEqual([]);
});

test('a missing echo warns then errs', async () => {
  const { notices } = await ready();
  vi.advanceTimersByTime(10_000 - 1000);
  expect(notices).toEqual([{ kind: 'configEchoLate', field: 'instructions' }, { kind: 'configEchoLate', field: 'tools' }]);
  vi.advanceTimersByTime(35_000);
  expect(notices.slice(2)).toEqual([
    { kind: 'configNotConfirmed', field: 'instructions', echoes: 0, updatesSent: 2 },
    { kind: 'configNotConfirmed', field: 'tools', echoes: 0, updatesSent: 2 },
  ]);
});

test('a late echo is reported and clears the error', async () => {
  const { channel, notices } = await ready();
  channel.deliver({ type: 'session.updated', session: { instructions: 'agent' } });
  vi.advanceTimersByTime(10_000 - 1000);
  expect(notices).toEqual([{ kind: 'configEchoLate', field: 'tools' }]);
  channel.deliver({ type: 'session.updated', session: { tools: [{ name: 'lookup' }] } });
  vi.advanceTimersByTime(35_000);
  expect(notices).toEqual([{ kind: 'configEchoLate', field: 'tools' }, { kind: 'configEchoArrivedLate', field: 'tools' }]);
});

test('no tools means no tools check', async () => {
  const { channel, notices } = await ready({ sessionConfig: () => [{ type: 'realtime', instructions: 'agent' }] });
  channel.deliver({ type: 'session.updated', session: { instructions: 'agent' } });
  vi.advanceTimersByTime(45_000);
  expect(notices).toEqual([]);
});

// transcription: the keywords rule

test('keywords go only to a model that takes them', () => {
  expect(transcriptionModelTakesKeywords('gpt-live-transcribe')).toBe(true);
  expect(transcriptionModelTakesKeywords('gpt-transcribe')).toBe(true);
  expect(transcriptionModelTakesKeywords('whisper-1')).toBe(false);
  expect(transcriptionModelTakesKeywords('gpt-4o-mini-transcribe')).toBe(false);
});

// transcription vocabulary, merged into the app's audio.input

const critical = (model = 'gpt-live-transcribe') => ({
  type: 'realtime',
  audio: { input: { transcription: { model, language: 'en' }, turn_detection: { type: 'server_vad', create_response: true } } },
});
const transcriptionOf = (e: any) => e.session?.audio?.input?.transcription;

test('the config carries the vocabulary in the transcription', async () => {
  const { sent } = await ready({ sessionConfig: () => [critical()], transcription: { prompt: ' North Gate, Dock 4 ', keywords: ['Dock 4', 'Kaleb'] } });
  expect(transcriptionOf(sent[0])).toEqual({ model: 'gpt-live-transcribe', language: 'en', prompt: 'North Gate, Dock 4', keywords: ['Dock 4', 'Kaleb'] });
});

test('keywords are left out for a model that does not take them', async () => {
  const { sent } = await ready({ sessionConfig: () => [critical('gpt-4o-mini-transcribe')], transcription: { keywords: ['Kaleb'] } });
  expect(transcriptionOf(sent[0])).not.toHaveProperty('keywords');
});

test("the mint's transcription model replaces the app's", async () => {
  const { sent } = await ready({
    session: async () => ({ token: 'ek_test', transcriptionModel: 'gpt-live-transcribe' }),
    sessionConfig: () => [critical('whisper-1')],
    transcription: { keywords: ['Kaleb'] },
  });
  expect(transcriptionOf(sent[0])).toMatchObject({ model: 'gpt-live-transcribe', keywords: ['Kaleb'] });
});

test('no vocabulary leaves the app payload as it is', async () => {
  const payload = critical();
  (payload.audio.input.transcription as any).prompt = 'the app prompt';
  const { sent } = await ready({ sessionConfig: () => [payload] });
  expect(transcriptionOf(sent[0])).toEqual({ model: 'gpt-live-transcribe', language: 'en', prompt: 'the app prompt' });
});

test('updating the vocabulary resends the whole audio input', async () => {
  const { voice, sent } = await ready({ sessionConfig: () => [critical(), { type: 'realtime', instructions: 'agent' }] });
  expect(voice.updateTranscription({ prompt: 'Dock 4', keywords: ['Dock 4', 'Kaleb'] })).toBe(true);
  const update = sent.at(-1);
  expect(update.session.instructions).toBeUndefined();
  expect(update.session.audio.input.turn_detection).toEqual({ type: 'server_vad', create_response: true });
  expect(transcriptionOf(update)).toEqual({ model: 'gpt-live-transcribe', language: 'en', prompt: 'Dock 4', keywords: ['Dock 4', 'Kaleb'] });
});

test('a vocabulary update before ready goes with the config; with no audio input there is nothing to resend', async () => {
  const sent: any[] = [];
  const voice = new VoiceController({ session: async () => ({ token: 'ek' }), sessionConfig: () => [critical()] });
  expect(voice.updateTranscription({ prompt: 'Dock 4' })).toBe(false);
  await voice.connect();
  const channel = FakePeerConnection.last!.channel;
  channel.sink = (e) => sent.push(e);
  channel.open();
  vi.advanceTimersByTime(1500);
  expect(transcriptionOf(sent[0]).prompt).toBe('Dock 4');

  const { voice: bare } = await ready({ sessionConfig: () => [{ type: 'realtime', instructions: 'agent' }] });
  expect(bare.updateTranscription({ prompt: 'x' })).toBe(false);
});
