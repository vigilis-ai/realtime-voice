// A queued announcement waits for the assistant's whole answer, and tool results take part in the
// one-response-at-a-time scheduling. Same tests as Swift `AnswerBeforeAnnouncementTests`, driven
// through the real controller on the fake browser.

import { afterEach, beforeEach, expect, test, vi } from 'vitest';
import { ACTIVE_RESPONSE_ERROR } from '../src/ResponseGate';
import { VoiceController } from '../src/VoiceController';
import { FakePeerConnection, installFakeBrowser, type FakeDataChannel } from './fakeBrowser';

let voice: VoiceController;
let channel: FakeDataChannel;
let sent: any[];

beforeEach(async () => {
  installFakeBrowser();
  vi.useFakeTimers();
  sent = [];
  voice = new VoiceController({ session: async () => ({ token: 'ek_test' }), sessionConfig: () => [], onToolCall: () => {} });
  await voice.connect();
  channel = FakePeerConnection.last!.channel;
  channel.open();
  vi.advanceTimersByTime(1500);
  channel.sink = (e) => sent.push(e);
});
afterEach(() => { vi.useRealTimers(); vi.unstubAllGlobals(); });

const toolCall = (callId: string) =>
  channel.deliver({ type: 'response.function_call_arguments.done', call_id: callId, name: 'lookup', arguments: '{}' });
const responseCreated = (id: string) => channel.deliver({ type: 'response.created', response: { id } });
const responseDone = (id: string, calls: string[] = []) => channel.deliver({
  type: 'response.done', response: { id, status: 'completed', output: calls.map((call_id) => ({ type: 'function_call', call_id })) },
});

/** Outgoing events, summarised: "output:<call>", "create", "create:<instructions>". */
const wire = () => sent.map((e) => {
  if (e.type === 'conversation.item.create' && e.item?.type === 'function_call_output') return `output:${e.item.call_id}`;
  if (e.type === 'response.create') return e.response?.instructions ? `create:${e.response.instructions}` : 'create';
  return e.type;
});

const alertTag = { alertId: 'a1' };

test("a queued announcement waits for the tool result's answer, not the tool call", () => {
  responseCreated('resp_1');
  voice.instruct('ALERT', alertTag);
  toolCall('call_1');
  responseDone('resp_1', ['call_1']);
  expect(wire()).toEqual([]);
  voice.sendToolResult('call_1', '{}');
  expect(wire()).toEqual(['output:call_1', 'create']);
  responseCreated('resp_2');
  responseDone('resp_2');
  expect(wire()).toEqual(['output:call_1', 'create', 'create:ALERT']);
});

test('a multi-step answer keeps the announcement waiting until the last step', () => {
  responseCreated('resp_1');
  voice.instruct('ALERT', alertTag);
  toolCall('call_1');
  responseDone('resp_1', ['call_1']);
  voice.sendToolResult('call_1', '{}');
  responseCreated('resp_2');
  toolCall('call_2');
  responseDone('resp_2', ['call_2']);
  expect(wire()).toEqual(['output:call_1', 'create']);
  voice.sendToolResult('call_2', '{}');
  responseCreated('resp_3');
  responseDone('resp_3');
  expect(wire()).toEqual(['output:call_1', 'create', 'output:call_2', 'create', 'create:ALERT']);
});

test('a tool that answers before its response ends still continues once', () => {
  responseCreated('resp_1');
  toolCall('call_1');
  voice.sendToolResult('call_1', '{}');
  expect(wire()).toEqual(['output:call_1']);
  voice.instruct('ALERT', alertTag);
  responseDone('resp_1', ['call_1']);
  expect(wire()).toEqual(['output:call_1', 'create']);
  responseCreated('resp_2');
  responseDone('resp_2');
  expect(wire().at(-1)).toBe('create:ALERT');
});

test('parallel results continue the answer once, after the last one', () => {
  responseCreated('resp_1');
  toolCall('call_a');
  toolCall('call_b');
  responseDone('resp_1', ['call_a', 'call_b']);
  voice.sendToolResult('call_a', '{}');
  expect(wire()).toEqual(['output:call_a']);
  voice.sendToolResult('call_b', '{}');
  expect(wire()).toEqual(['output:call_a', 'output:call_b', 'create']);
});

test('results arriving while another response runs continue when it ends', () => {
  responseCreated('resp_1');
  toolCall('call_1');
  responseDone('resp_1', ['call_1']);
  responseCreated('resp_vad');
  voice.sendToolResult('call_1', '{}');
  expect(wire()).toEqual(['output:call_1']);
  responseDone('resp_vad');
  expect(wire()).toEqual(['output:call_1', 'create']);
});

test('a refused continuation is sent again once, when the response ends', () => {
  responseCreated('resp_1');
  toolCall('call_1');
  responseDone('resp_1', ['call_1']);
  voice.instruct('ALERT', alertTag);
  voice.sendToolResult('call_1', '{}');
  channel.deliver({ type: 'error', error: { code: ACTIVE_RESPONSE_ERROR, message: 'Conversation already has an active response in progress: resp_x' } });
  expect(wire()).toEqual(['output:call_1', 'create']);
  responseDone('resp_x');
  expect(wire()).toEqual(['output:call_1', 'create', 'create']);
  responseCreated('resp_2');
  responseDone('resp_2');
  expect(wire()).toEqual(['output:call_1', 'create', 'create', 'create:ALERT']);
});

test('a result for a call that was never made sends nothing', () => {
  voice.sendToolResult('call_unknown', '{}');
  expect(wire()).toEqual([]);
});

test('a duplicate result is not sent twice', () => {
  responseCreated('resp_1');
  toolCall('call_1');
  responseDone('resp_1', ['call_1']);
  voice.sendToolResult('call_1', '{}');
  voice.sendToolResult('call_1', '{}');
  expect(wire()).toEqual(['output:call_1', 'create']);
});

test('a duplicate response.done does not release the announcement early', () => {
  responseCreated('resp_1');
  voice.instruct('ALERT', alertTag);
  toolCall('call_1');
  responseDone('resp_1', ['call_1']);
  responseDone('resp_1', ['call_1']);
  expect(wire()).toEqual([]);
});

test("a slow lookup leaves the announcement to the app's deadline, and it is never spoken late", () => {
  responseCreated('resp_1');
  voice.instruct('ALERT', alertTag);
  toolCall('call_1');
  responseDone('resp_1', ['call_1']);
  voice.withdrawInstructions(alertTag);
  expect(wire()).toEqual([]);
  voice.sendToolResult('call_1', '{"error":"timeout"}');
  responseCreated('resp_2');
  responseDone('resp_2');
  expect(wire()).toEqual(['output:call_1', 'create']);
});

test('stopping the assistant drops the continuation but keeps the conversation valid', () => {
  responseCreated('resp_1');
  toolCall('call_1');
  responseDone('resp_1', ['call_1']);
  responseCreated('resp_2');
  voice.stopSpeaking();
  expect(sent.at(-1)).toEqual({ type: 'response.cancel' });
  sent.length = 0;
  voice.sendToolResult('call_1', '{}');
  expect(wire()).toEqual(['output:call_1']);
  voice.instruct('ALERT', alertTag);
  expect(wire()).toEqual(['output:call_1', 'create:ALERT']);
});

test('stop with nothing running sends nothing', () => {
  voice.stopSpeaking();
  expect(wire()).toEqual([]);
});

test('a withdrawn announcement that is running is cancelled by id', () => {
  voice.instruct('ALERT', alertTag);
  expect(sent.at(-1)).toEqual({ type: 'response.create', response: { instructions: 'ALERT', metadata: alertTag } });
  channel.deliver({ type: 'response.created', response: { id: 'resp_a', metadata: alertTag } });
  voice.withdrawInstructions(alertTag);
  expect(sent.at(-1)).toEqual({ type: 'response.cancel', response_id: 'resp_a' });
});

test('a withdrawn announcement sent but not yet created is cancelled as soon as it is', () => {
  voice.instruct('ALERT', alertTag);
  voice.withdrawInstructions(alertTag);
  channel.deliver({ type: 'response.created', response: { id: 'resp_a', metadata: alertTag } });
  expect(sent.at(-1)).toEqual({ type: 'response.cancel', response_id: 'resp_a' });
});

test("the person's turn holds the queue, and 2 s after they stop it is let go if no reply starts", () => {
  channel.deliver({ type: 'input_audio_buffer.speech_started' });
  voice.instruct('ALERT');
  channel.deliver({ type: 'input_audio_buffer.speech_stopped' });
  vi.advanceTimersByTime(1999);
  expect(wire()).toEqual([]);
  vi.advanceTimersByTime(1);
  expect(wire()).toEqual(['create:ALERT']);
});

test('a read goes word for word, with the default or a given prefix', () => {
  voice.readText('REPORT');
  expect(sent.at(-1).response.instructions).toMatch(/^Read the following text exactly as written.*\n\nREPORT$/s);
  responseCreated('r1'); responseDone('r1');
  voice.readText('REPORT', 'Read: ');
  expect(sent.at(-1).response.instructions).toBe('Read: REPORT');
});
