#!/usr/bin/env node
// Packs the web engine the way an app would receive it (`npm pack`), installs the tarball into
// a fresh consumer project, type-checks an import of its public API there, and loads it in Node.
// Proves the package is installable and complete without publishing it anywhere.
//
//   npm run check:pack      (Node 22+; runs in a temp directory, removed afterwards)

import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const pkgDir = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const work = mkdtempSync(join(tmpdir(), 'realtime-voice-pack-'));
const run = (cmd, args, cwd) => execFileSync(cmd, args, { cwd, stdio: ['ignore', 'pipe', 'inherit'], encoding: 'utf8' });

try {
  const [{ filename, files }] = JSON.parse(run('npm', ['pack', '--json', '--pack-destination', work], pkgDir));
  const paths = files.map((f) => f.path);
  for (const needed of ['dist/index.js', 'dist/index.d.ts', 'dist/VoiceController.js', 'dist/ResponseGate.js', 'package.json']) {
    if (!paths.includes(needed)) throw new Error(`the tarball has no ${needed}`);
  }
  if (paths.some((p) => p.startsWith('test/'))) throw new Error('the tarball carries the tests');

  const consumer = join(work, 'consumer');
  run('mkdir', ['-p', consumer], work);
  writeFileSync(join(consumer, 'package.json'), JSON.stringify({ name: 'consumer', private: true, type: 'module' }));
  writeFileSync(join(consumer, 'tsconfig.json'), JSON.stringify({
    compilerOptions: { target: 'ES2022', module: 'ESNext', moduleResolution: 'Bundler', lib: ['ES2022', 'DOM'], strict: true, noEmit: true, skipLibCheck: false, types: [] },
    include: ['use.ts'],
  }));
  writeFileSync(join(consumer, 'use.ts'), [
    "import { VoiceController, ResponseGate, transcriptionModelTakesKeywords, type VoiceEvent, type RealtimeVoiceNotice, type RealtimeStatsReport } from '@vigilisai/realtime-voice';",
    "const events: VoiceEvent[] = [];",
    "const voice = new VoiceController({ session: async () => ({ token: 'ek' }), sessionConfig: () => [], onEvent: (e) => events.push(e), onNotice: (n: RealtimeVoiceNotice) => void n });",
    "voice.instruct('ALERT', { alert: 'a1' }); voice.withdrawInstructions({ alert: 'a1' }); voice.readText('x'); voice.stopSpeaking();",
    "const stats: Promise<RealtimeStatsReport | null> = voice.statsReport(); void stats; void voice.reconnect;",
    "const gate = new ResponseGate(); gate.ready = transcriptionModelTakesKeywords('gpt-live-transcribe');",
    '',
  ].join('\n'));
  run('npm', ['install', '--no-audit', '--no-fund', '--silent', join(work, filename), `typescript@${JSON.parse(run('node', ['-p', "JSON.stringify(require('./package.json').devDependencies.typescript)"], pkgDir))}`], consumer);
  run('npx', ['--no-install', 'tsc', '-p', '.'], consumer);
  const loaded = run('node', ['--input-type=module', '-e', "import * as kit from '@vigilisai/realtime-voice'; console.log(Object.keys(kit).sort().join(','))"], consumer).trim();
  for (const name of ['VoiceController', 'ResponseGate', 'transcriptionModelTakesKeywords', 'statsReportFrom']) {
    if (!loaded.split(',').includes(name)) throw new Error(`the package does not export ${name} at runtime`);
  }
  console.log(`ok: ${filename} (${files.length} files) installs, type-checks and loads; exports ${loaded}`);
} finally {
  rmSync(work, { recursive: true, force: true });
}
