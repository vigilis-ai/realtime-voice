#!/usr/bin/env node
// The web live smoke: serves smoke/index.html and the built engine
// on 127.0.0.1, mints ephemeral tokens with your OpenAI key (the key never reaches the page), and
// prints the page's results. The page connects, checks the config echo, runs one tool call, one
// announcement, one withdraw and one reconnect against the real Realtime API, and reads the stats.
//
//   OPENAI_API_KEY=sk-... node scripts/web-smoke.mjs                 open the printed URL yourself
//   OPENAI_API_KEY=sk-... node scripts/web-smoke.mjs --headless      runs it in headless Chrome
//                                                                     (silent fake mic), exits 0/1
//   options: --model gpt-realtime-2.1   --port 8787   --chrome "/path/to/Chrome"
//
// By hand, not in CI: it costs a few cents. iPhone Safari needs HTTPS for the microphone, so on a
// phone open it through an HTTPS tunnel to this port (the page and token stay on your machine).

import { execFileSync, spawn } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, extname, join, normalize, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const key = process.env.OPENAI_API_KEY;
if (!key) { console.error('Set OPENAI_API_KEY.'); process.exit(2); }
const arg = (name, fallback) => { const i = process.argv.indexOf(`--${name}`); return i > 0 ? process.argv[i + 1] : fallback; };
const headless = process.argv.includes('--headless');
const model = arg('model', 'gpt-realtime-2.1');
const port = Number(arg('port', '8787'));
const pkgDir = resolve(dirname(fileURLToPath(import.meta.url)), '..');

execFileSync('npm', ['run', '-s', 'build'], { cwd: pkgDir, stdio: 'inherit' });

const types = { '.html': 'text/html', '.js': 'text/javascript', '.map': 'application/json' };
let chrome = null;
let profile = null;

const server = createServer(async (req, res) => {
  try {
    if (req.method === 'POST' && req.url === '/token') {
      const r = await fetch('https://api.openai.com/v1/realtime/client_secrets', {
        method: 'POST',
        headers: { Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({ session: { type: 'realtime', model } }),
      });
      const body = await r.json();
      if (!r.ok) { res.writeHead(r.status, { 'Content-Type': 'text/plain' }); return res.end(body?.error?.message ?? 'mint failed'); }
      res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      return res.end(JSON.stringify({ token: body.value }));
    }
    if (req.method === 'POST' && req.url === '/result') {
      let text = '';
      for await (const chunk of req) text += chunk;
      res.writeHead(204).end();
      setImmediate(() => report(JSON.parse(text)));
      return;
    }
    const path = new URL(req.url, 'http://x').pathname;
    const rel = path === '/' ? 'smoke/index.html' : path.startsWith('/dist/') ? normalize(path.slice(1)) : null;
    if (!rel || rel.includes('..')) { res.writeHead(404).end(); return; }
    const file = join(pkgDir, rel);
    if (!existsSync(file)) { res.writeHead(404).end(); return; }
    res.writeHead(200, { 'Content-Type': types[extname(file)] ?? 'application/octet-stream' });
    res.end(readFileSync(file));
  } catch (error) {
    if (!res.headersSent) res.writeHead(500, { 'Content-Type': 'text/plain' });
    res.end(String(error));
  }
});

function report({ userAgent, results, notices }) {
  console.log(`\n${userAgent}\nmodel ${model}`);
  for (const r of results) console.log(`  ${r.ok ? '✓' : '✗'} ${r.name}${r.ok ? (r.detail ? ' ' + r.detail : '') : ': ' + r.detail}`);
  if (notices.length) console.log('  notices:', JSON.stringify(notices));
  const ok = results.length > 0 && results.every((r) => r.ok);
  console.log(ok ? 'PASS' : 'FAIL');
  if (headless) stop(ok ? 0 : 1);
}

/** Closes Chrome, then removes its profile (Chrome writes to it until it exits), then exits. */
function stop(code) {
  server.close();
  const done = () => {
    try { if (profile) rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }); } catch { /* temp dir */ }
    process.exit(code);
  };
  if (chrome && chrome.exitCode === null) { chrome.once('exit', done); chrome.kill(); setTimeout(done, 5000).unref(); }
  else done();
}

/** One second of silence, 48 kHz mono PCM16: the fake mic, so server VAD hears nobody. */
function silenceWav(path) {
  const rate = 48000, samples = rate;
  const b = Buffer.alloc(44 + samples * 2);
  b.write('RIFF', 0); b.writeUInt32LE(36 + samples * 2, 4); b.write('WAVE', 8); b.write('fmt ', 12);
  b.writeUInt32LE(16, 16); b.writeUInt16LE(1, 20); b.writeUInt16LE(1, 22); b.writeUInt32LE(rate, 24);
  b.writeUInt32LE(rate * 2, 28); b.writeUInt16LE(2, 32); b.writeUInt16LE(16, 34); b.write('data', 36); b.writeUInt32LE(samples * 2, 40);
  writeFileSync(path, b);
}

server.listen(port, '127.0.0.1', () => {
  const url = `http://127.0.0.1:${port}/`;
  if (!headless) { console.log(`Open ${url} and press Run (Ctrl-C to stop).`); return; }
  const binary = arg('chrome', '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome');
  if (!existsSync(binary)) { console.error(`No Chrome at ${binary}; pass --chrome <path>.`); stop(2); return; }
  profile = mkdtempSync(join(tmpdir(), 'web-smoke-'));
  const wav = join(profile, 'silence.wav');
  silenceWav(wav);
  chrome = spawn(binary, [
    '--headless=new', `--user-data-dir=${profile}`, '--no-first-run', '--no-default-browser-check',
    '--use-fake-ui-for-media-stream', '--use-fake-device-for-media-stream', `--use-file-for-fake-audio-capture=${wav}`,
    '--autoplay-policy=no-user-gesture-required', `${url}?auto=1`,
  ], { stdio: 'ignore' });
  setTimeout(() => { console.error('FAIL: no result within 3 minutes'); stop(1); }, 180_000).unref();
});
