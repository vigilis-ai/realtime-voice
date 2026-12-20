// The gate alone: the same tests as Swift `ResponseGateTests` and `PersonTurnAndReconnectTests`
// (Kotlin `ResponseGateTest`, `PersonTurnAndReconnectTest`), one for one.

import { expect, test } from 'vitest';
import { ACTIVE_RESPONSE_ERROR, ResponseGate, type GateItem } from '../src/ResponseGate';

function ready(): ResponseGate {
  const gate = new ResponseGate();
  gate.ready = true;
  return gate;
}

const instructions = (text: string, metadata?: Record<string, string>): GateItem =>
  metadata ? { kind: 'instructions', text, metadata } : { kind: 'instructions', text };
const refused = { error: { type: 'invalid_request_error', code: ACTIVE_RESPONSE_ERROR, message: 'Conversation already has an active response in progress: resp_1' } };
const created = (id: string, metadata?: Record<string, string>) => ({ response: metadata ? { id, metadata } : { id } });

test('a server-started response holds an announcement until it is done', () => {
  const gate = ready();
  expect(gate.handle('response.created', {})).toBeNull();
  expect(gate.isActive).toBe(true);
  expect(gate.submit(instructions('alert'))).toBeNull();
  expect(gate.queue).toEqual([instructions('alert')]);
  expect(gate.handle('response.done', {})).toEqual(instructions('alert'));
  expect(gate.isActive).toBe(true);
  expect(gate.queue).toEqual([]);
});

test('an announcement refused for an active response is queued again, not dropped', () => {
  const gate = ready();
  expect(gate.submit(instructions('alert'))).toEqual(instructions('alert'));
  expect(gate.handle('error', refused)).toBeNull();
  expect(gate.isActive).toBe(true);
  expect(gate.queue).toEqual([instructions('alert')]);
  expect(gate.handle('response.done', {})).toEqual(instructions('alert'));
  expect(gate.handle('response.done', {})).toBeNull();
});

test('the refusal is recognised by its message too', () => {
  const gate = ready();
  gate.submit(instructions('alert'));
  gate.handle('error', { error: { message: 'Conversation already has an active response' } });
  expect(gate.queue).toEqual([instructions('alert')]);
});

test('an unrelated error does not resend anything', () => {
  const gate = ready();
  gate.submit({ kind: 'speech', text: 'hello' });
  expect(gate.handle('error', { error: { code: 'invalid_value', message: 'bad' } })).toBeNull();
  expect(gate.queue).toEqual([]);
});

test('queued items go in order, one per response', () => {
  const gate = ready();
  expect(gate.submit({ kind: 'speech', text: 'one' })).toEqual({ kind: 'speech', text: 'one' });
  expect(gate.submit(instructions('two'))).toBeNull();
  expect(gate.submit({ kind: 'speech', text: 'three' })).toBeNull();
  expect(gate.handle('response.done', {})).toEqual(instructions('two'));
  expect(gate.handle('response.cancelled', {})).toEqual({ kind: 'speech', text: 'three' });
  expect(gate.handle('response.done', {})).toBeNull();
  expect(gate.isActive).toBe(false);
});

test('a verbatim read goes first, and a newer one replaces it', () => {
  const gate = ready();
  gate.handle('response.created', {});
  expect(gate.submit({ kind: 'speech', text: 'queued' })).toBeNull();
  expect(gate.submit({ kind: 'read', text: 'old report' })).toBeNull();
  expect(gate.submit({ kind: 'read', text: 'new report', prefix: 'Read:' })).toBeNull();
  expect(gate.handle('response.done', {})).toEqual({ kind: 'read', text: 'new report', prefix: 'Read:' });
  expect(gate.handle('response.done', {})).toEqual({ kind: 'speech', text: 'queued' });
});

test('nothing is sent before the channel is ready', () => {
  const gate = new ResponseGate();
  expect(gate.submit({ kind: 'speech', text: 'early' })).toBeNull();
  gate.ready = true;
  expect(gate.next()).toEqual({ kind: 'speech', text: 'early' });
  expect(gate.isActive).toBe(true);
});

test('a refused tagged announcement keeps its tag when resent', () => {
  const gate = ready();
  const tagged = instructions('alert', { alertId: 'm2' });
  gate.submit(tagged);
  gate.handle('error', { error: { code: ACTIVE_RESPONSE_ERROR } });
  expect(gate.handle('response.done', {})).toEqual(tagged);
});

test('reset forgets everything', () => {
  const gate = ready();
  gate.handle('response.created', {});
  gate.submit({ kind: 'speech', text: 'x' });
  gate.reset();
  expect(gate.isActive).toBe(false);
  expect(gate.ready).toBe(false);
  expect(gate.queue).toEqual([]);
});

// withdrawal

const tag = { alertId: 'm2' };

test('a withdrawn announcement still waiting is never sent', () => {
  const gate = ready();
  gate.handle('response.created', created('resp_answer'));
  gate.submit(instructions('alert', tag));
  gate.submit(instructions('other', { alertId: 'm9' }));
  expect(gate.withdraw(tag)).toBeNull();
  expect(gate.handle('response.done', created('resp_answer'))).toEqual(instructions('other', { alertId: 'm9' }));
  expect(gate.handle('response.done', {})).toBeNull();
});

test('a withdrawn announcement whose response is running is cancelled', () => {
  const gate = ready();
  gate.submit(instructions('alert', tag));
  gate.handle('response.created', created('resp_a', tag));
  expect(gate.withdraw(tag)).toBe('resp_a');
  expect(gate.takeCancellation()).toBeNull();
});

test('a withdrawn announcement sent but not yet created is cancelled when created', () => {
  const gate = ready();
  gate.submit(instructions('alert', tag));
  expect(gate.withdraw(tag)).toBeNull();
  gate.handle('response.created', created('resp_answer'));
  expect(gate.takeCancellation()).toBeNull();   // a response without the tag is left alone
  gate.handle('response.done', created('resp_answer'));
  gate.handle('response.created', created('resp_a', tag));
  expect(gate.takeCancellation()).toBe('resp_a');
  expect(gate.takeCancellation()).toBeNull();
});

test('a withdrawn announcement that is then refused is not sent again', () => {
  const gate = ready();
  gate.submit(instructions('alert', tag));
  gate.withdraw(tag);
  gate.handle('error', { error: { code: ACTIVE_RESPONSE_ERROR } });
  expect(gate.handle('response.done', {})).toBeNull();
  expect(gate.queue).toEqual([]);
});

test('an empty tag withdraws nothing', () => {
  const gate = ready();
  gate.handle('response.created', {});
  gate.submit(instructions('alert', tag));
  expect(gate.withdraw({})).toBeNull();
  expect(gate.queue).toHaveLength(1);
});

// disconnect and cancel

test('a reset forgets calls still out, and their late results are stale', () => {
  const gate = ready();
  gate.handle('response.created', {});
  gate.toolCall('call_1');
  gate.submit(instructions('alert', tag));
  gate.handle('response.done', {});
  expect(gate.answerInProgress).toBe(true);
  gate.reset();
  gate.ready = true;
  expect(gate.answerInProgress).toBe(false);
  expect(gate.toolResult('call_1')).toEqual({ kind: 'stale' });
  expect(gate.next()).toBeNull();
});

test('a call abandoned by cancel adds its output once, without an answer', () => {
  const gate = ready();
  gate.toolCall('call_1');
  gate.cancelled();
  expect(gate.toolResult('call_1')).toEqual({ kind: 'send', continueNow: false });
  expect(gate.toolResult('call_1')).toEqual({ kind: 'stale' });
  expect(gate.isActive).toBe(false);
});

// the person's turn

test('an announcement waits while the person talks', () => {
  const gate = ready();
  gate.handle('input_audio_buffer.speech_started', {});
  expect(gate.submit(instructions('ALERT'))).toBeNull();
  gate.handle('response.created', created('r1'));
  expect(gate.handle('response.done', {})).toEqual(instructions('ALERT'));
});

test("the queue goes if the person's reply never starts", () => {
  const gate = ready();
  gate.handle('input_audio_buffer.speech_started', {});
  expect(gate.submit(instructions('ALERT'))).toBeNull();
  const stamp = gate.speechStopped();
  expect(gate.personTurnOver(stamp)).toEqual(instructions('ALERT'));
});

test('a grace timer from an earlier stop does nothing', () => {
  const gate = ready();
  gate.handle('input_audio_buffer.speech_started', {});
  expect(gate.submit(instructions('ALERT'))).toBeNull();
  const first = gate.speechStopped();
  gate.handle('input_audio_buffer.speech_started', {});
  const second = gate.speechStopped();
  expect(gate.personTurnOver(first)).toBeNull();
  expect(gate.personTurnOver(second)).toEqual(instructions('ALERT'));
});

test('a reconnect keeps announcements and drops the rest', () => {
  const gate = ready();
  gate.handle('response.created', created('r1'));
  gate.toolCall('c1');
  gate.submit({ kind: 'speech', text: 'turn' });
  gate.submit(instructions('ALERT'));
  gate.submit({ kind: 'read', text: 'REPORT' });
  gate.reset(true);
  expect(gate.queue).toEqual([{ kind: 'read', text: 'REPORT' }, instructions('ALERT')]);
  expect(gate.pendingCalls.size).toBe(0);
  expect(gate.isActive).toBe(false);
  gate.ready = true;
  expect(gate.next()).toEqual({ kind: 'read', text: 'REPORT' });
});

test('a shutdown drops everything', () => {
  const gate = ready();
  gate.handle('response.created', created('r1'));
  gate.submit(instructions('ALERT'));
  gate.reset();
  expect(gate.queue).toEqual([]);
});

test("an old session's grace timer leaves the new person's turn alone", () => {
  const gate = new ResponseGate();
  gate.ready = true;
  gate.handle('input_audio_buffer.speech_started', {});
  const old = gate.speechStopped();
  gate.reset(true);
  gate.ready = true;
  gate.handle('input_audio_buffer.speech_started', {});
  expect(gate.submit({ kind: 'instructions', text: 'ALERT' })).toBeNull();
  expect(gate.personTurnOver(old)).toBeNull();
  gate.speechStopped();   // the new person's own stop has a stamp of its own
  expect(gate.personTurnOver(old)).toBeNull();
});
