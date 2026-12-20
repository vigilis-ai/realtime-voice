// Stand-ins for the browser APIs VoiceController uses (RTCPeerConnection, its data channel and
// senders, the mic and its tracks, devicechange and visibility, fetch, an audio element), so the
// scenarios and controller tests run the real controller under Node.

import { vi } from 'vitest';
import type { RealtimeEvent } from '../src/ResponseGate';

/** A tiny EventTarget: what the controller listens to on tracks, mediaDevices and document. */
class Listeners {
  private handlers = new Map<string, Set<() => void>>();
  addEventListener(type: string, fn: () => void): void {
    if (!this.handlers.has(type)) this.handlers.set(type, new Set());
    this.handlers.get(type)!.add(fn);
  }
  removeEventListener(type: string, fn: () => void): void { this.handlers.get(type)?.delete(fn); }
  dispatch(type: string): void { for (const fn of [...(this.handlers.get(type) ?? [])]) fn(); }
  count(type: string): number { return this.handlers.get(type)?.size ?? 0; }
  clear(): void { this.handlers.clear(); }
}

export class FakeTrack extends Listeners {
  static made: FakeTrack[] = [];
  kind = 'audio';
  enabled = true;
  muted = false;
  readyState: 'live' | 'ended' = 'live';
  constructor() { super(); FakeTrack.made.push(this); }
  stop(): void { this.readyState = 'ended'; }
  /** The OS ended the track (an interruption). */
  end(): void { this.readyState = 'ended'; this.dispatch('ended'); }
}

export class FakeDataChannel {
  readyState: 'connecting' | 'open' | 'closed' = 'connecting';
  onopen: (() => void) | null = null;
  onclose: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onmessage: ((e: { data: string }) => void) | null = null;
  /** Where sent events go (the fake server). */
  sink: (event: RealtimeEvent) => void = () => {};

  send(data: string): void {
    if (this.readyState !== 'open') throw new Error('InvalidStateError: channel not open');
    this.sink(JSON.parse(data));
  }
  open(): void { this.readyState = 'open'; this.onopen?.(); }
  close(): void {
    if (this.readyState === 'closed') return;
    this.readyState = 'closed';
    this.onclose?.();
  }
  /** A server event arriving. */
  deliver(event: RealtimeEvent): void { this.onmessage?.({ data: JSON.stringify(event) }); }
}

export class FakeSender {
  constructor(public track: FakeTrack | null) {}
  replaced: FakeTrack[] = [];
  async replaceTrack(track: FakeTrack): Promise<void> { this.replaced.push(track); this.track = track; }
}

export class FakePeerConnection {
  static last: FakePeerConnection | null = null;
  static all: FakePeerConnection[] = [];
  connectionState = 'new';
  iceConnectionState = 'new';
  ontrack: ((e: unknown) => void) | null = null;
  onconnectionstatechange: (() => void) | null = null;
  oniceconnectionstatechange: (() => void) | null = null;
  channel = new FakeDataChannel();
  senders: FakeSender[] = [];
  sctp: { maxMessageSize: number } | null = null;
  /** What `getStats()` resolves to. */
  stats: Record<string, any>[] = [];
  closed = false;
  constructor(public config?: unknown) { FakePeerConnection.last = this; FakePeerConnection.all.push(this); }
  addTrack(track: FakeTrack): void { this.senders.push(new FakeSender(track)); }
  getSenders(): FakeSender[] { return this.senders; }
  createDataChannel(): FakeDataChannel { return this.channel; }
  async createOffer() { return { type: 'offer', sdp: 'v=0 offer' }; }
  async setLocalDescription(): Promise<void> {}
  async setRemoteDescription(): Promise<void> {}
  async getStats(): Promise<Map<string, Record<string, any>>> {
    return new Map(this.stats.map((s, i) => [s.id ?? String(i), s]));
  }
  /** The network gave up on the call. */
  fail(): void { this.connectionState = 'failed'; this.onconnectionstatechange?.(); }
  /** The ICE connection state changed. */
  ice(state: string): void { this.iceConnectionState = state; this.oniceconnectionstatechange?.(); }
  close(): void { this.connectionState = 'closed'; this.iceConnectionState = 'closed'; this.closed = true; }
}

export const fakeMedia = new (class extends Listeners {
  /** Set to make the next `getUserMedia` fail. */
  failNext: Error | null = null;
  calls = 0;
  async getUserMedia() {
    this.calls++;
    if (this.failNext) { const e = this.failNext; this.failNext = null; throw e; }
    const track = new FakeTrack();
    return { getAudioTracks: () => [track], getTracks: () => [track] };
  }
})();

export const fakeDocument = new (class extends Listeners {
  visibilityState: 'visible' | 'hidden' = 'visible';
  /** Set to make audio elements refuse to play (autoplay without a gesture). */
  blockPlay = false;
  createElement() {
    const doc = this;
    return {
      autoplay: false, srcObject: null as unknown, paused: true, plays: 0,
      async play() {
        if (doc.blockPlay) throw Object.assign(new Error('play() needs a user gesture'), { name: 'NotAllowedError' });
        this.plays++; this.paused = false;
      },
    };
  }
})();

export function installFakeBrowser(): void {
  FakePeerConnection.last = null;
  FakePeerConnection.all = [];
  FakeTrack.made = [];
  fakeMedia.failNext = null;
  fakeMedia.calls = 0;
  fakeMedia.clear();
  fakeDocument.clear();
  fakeDocument.visibilityState = 'visible';
  fakeDocument.blockPlay = false;
  vi.stubGlobal('RTCPeerConnection', FakePeerConnection);
  vi.stubGlobal('navigator', { mediaDevices: fakeMedia });
  vi.stubGlobal('document', fakeDocument);
  vi.stubGlobal('fetch', async () => ({ ok: true, status: 201, text: async () => 'v=0 answer' }));
}
