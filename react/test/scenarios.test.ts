// Runs every scenario in docs/scenarios through the web engine (the real VoiceController, on fake
// browser APIs with fake timers, so the whole path from data channel to gate and back) against the
// fake server, and compares the log with the scenario's "web" record. Same runner as Swift
// `ScenarioTests` and Kotlin `ScenarioTest`, step for step.

import { readdirSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { afterEach, beforeEach, expect, test, vi } from 'vitest';
import { VoiceController } from '../src/VoiceController';
import { FakeRealtimeServer, SPEAK_PREFIX } from './FakeRealtimeServer';
import { FakePeerConnection, installFakeBrowser, type FakeDataChannel } from './fakeBrowser';

const dir = join(dirname(fileURLToPath(import.meta.url)), '../../docs/scenarios');

beforeEach(() => { installFakeBrowser(); vi.useFakeTimers(); });
afterEach(() => { vi.useRealTimers(); vi.unstubAllGlobals(); });

/** Opens the controller's newest channel onto the fake server and waits until it is ready. */
function openChannel(server: () => FakeRealtimeServer): FakeDataChannel {
  const channel = FakePeerConnection.last!.channel;
  channel.sink = (event) => server().received(event);
  channel.open();
  vi.advanceTimersByTime(1500);   // session config at 500 ms, ready 1 s later
  return channel;
}

async function run(steps: Record<string, any>[]): Promise<string[]> {
  let channel!: FakeDataChannel;
  const server: FakeRealtimeServer = new FakeRealtimeServer(
    (event) => channel.deliver(event),
    () => {
      if (vi.getTimerCount() === 0) return false;
      vi.runOnlyPendingTimers();
      return true;
    },
  );
  const voice = new VoiceController({
    session: async () => ({ token: 'ek_test' }),
    sessionConfig: () => [],
    initialInstructions: 'agent',
    onToolCall: () => {},   // the scenario's toolResult step answers it
    toolTimeoutMs: 0,       // every scenario answers its calls; the timeout has its own tests
    speakPrefix: SPEAK_PREFIX,   // tells a speak turn from context in the log
  });
  await voice.connect();
  channel = openChannel(() => server);
  expect(voice.isReady()).toBe(true);

  for (const step of steps) {
    switch (step.app) {
      case undefined:
        server.step(step);
        if (step.connection === 'drops') channel.close();
        if (step.connection === 'returns') {
          // The app calls reconnect(): announcements kept, then a new peer and channel.
          vi.clearAllTimers();
          await voice.reconnect();
          channel = openChannel(() => server);
        }
        break;
      case 'instruct': voice.instruct(step.text, step.tag ? { alert: step.tag } : undefined); break;
      case 'withdraw': voice.withdrawInstructions({ alert: step.tag }); break;
      case 'readText': voice.readText(step.text); break;
      case 'speak': voice.speak(step.text); break;
      case 'addContext': voice.addContext(step.text); break;
      case 'toolResult': voice.sendToolResult(step.call, '{}'); break;
      case 'stop': voice.stopSpeaking(); break;
      case 'updateInstructions': voice.updateInstructions(step.text); break;
      default: throw new Error(`unknown app step "${step.app}"`);
    }
    server.flush();
  }
  return server.log;
}

test('every scenario matches its web record', async () => {
  const files = readdirSync(dir).filter((f) => f.endsWith('.json')).sort();
  expect(files.length).toBeGreaterThan(0);
  const failures: string[] = [];
  for (const file of files) {
    const scenario = JSON.parse(readFileSync(join(dir, file), 'utf8'));
    const record = scenario.engines?.web;
    if (!record?.log) { failures.push(`${file}: no "web" log (every scenario runs on web)`); continue; }
    const actual = await run(scenario.steps);
    if (JSON.stringify(actual) !== JSON.stringify(record.log)) {
      failures.push(`${file}\n  expected: ${JSON.stringify(record.log)}\n  actual:   ${JSON.stringify(actual)}`);
    }
  }
  if (failures.length) throw new Error('Web scenarios that differ from their record:\n' + failures.join('\n'));
});

test('the web, Swift and Kotlin records are the same for every scenario', () => {
  const differ: string[] = [];
  for (const file of readdirSync(dir).filter((f) => f.endsWith('.json'))) {
    const { engines } = JSON.parse(readFileSync(join(dir, file), 'utf8'));
    const logs = ['swift', 'kotlin', 'web'].map((e) => JSON.stringify(engines[e]?.log));
    if (new Set(logs).size !== 1) differ.push(file);
  }
  expect(differ).toEqual([]);
});
