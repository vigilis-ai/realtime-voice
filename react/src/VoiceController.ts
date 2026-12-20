/**
 * The web engine: one OpenAI Realtime session over WebRTC in the browser. App-neutral: the app
 * supplies the token, the session configuration and the tools, runs tool calls, and builds its
 * telemetry on `onEvent` / `onServerEvent`. What is sent when is decided by `ResponseGate`
 * (CONTRACT §5), the same rules as the Swift and Kotlin engines.
 *
 * The transport: mic track and `_oai_dc` data channel before the offer, the SDP posted to the
 * calls URL with the ephemeral token, the session configuration 500 ms after the channel opens and
 * speech allowed 1 s after that, and mic recovery after an OS interruption. App layers
 * (half-duplex, wake lock, instruction budgets, telemetry) stay in the app, on the events below.
 */

import {
  ResponseGate, isActiveResponseError, type GateItem, type Metadata, type RealtimeEvent,
} from './ResponseGate.js';

export interface RealtimeSession {
  /** Ephemeral client secret. */
  token: string;
  /** Where the SDP offer goes. Default: OpenAI's GA calls endpoint. */
  callsUrl?: string;
  /**
   * The transcription model the backend chose with the provider (CONTRACT §6). When set,
   * it replaces the model in the app's `audio.input.transcription`.
   */
  transcriptionModel?: string;
}

export interface TranscriptionVocabulary {
  /** Words the transcriber should expect, as prose (at most 1,024 characters, or the server refuses the update). */
  prompt?: string | null;
  /** Exact terms; sent only to a model that takes them (`transcriptionModelTakesKeywords`). */
  keywords?: string[] | null;
}

export interface VoiceControllerOptions {
  /**
   * Mints an ephemeral session with the app's backend. Called on every connect and reconnect.
   * `signal` aborts when the mint runs past `connectTimeoutMs`: pass it to the app's own fetch.
   */
  session: (signal?: AbortSignal) => Promise<RealtimeSession>;
  /**
   * The `session.update` payloads to send once the channel opens, in order (for example
   * transcription + VAD, tools, then instructions as three events). Called on every connect.
   */
  sessionConfig: () => Record<string, any>[];
  /** The instructions those payloads carry: an `updateInstructions` with the same text sends nothing. */
  initialInstructions?: string;
  /** Applied to every instructions string the engine sends (`instruct`, `updateInstructions`). */
  shapeInstructions?: (instructions: string) => string;
  /** Put before the text of a `speak` turn. Default none (Swift and Kotlin: `systemSpeakDirectivePrefix`). */
  speakPrefix?: string;
  /** Put before the text of a `readText`. Default: read it word for word. */
  verbatimPrefix?: string;
  /** The transcriber's vocabulary, merged into the app's `audio.input.transcription`. */
  transcription?: TranscriptionVocabulary;
  micConstraints?: MediaStreamConstraints;
  iceServers?: RTCIceServer[];
  /** Plays the model's voice. One is created if not given. */
  audioElement?: HTMLAudioElement;
  /** Re-acquire the mic and resume playback after the OS interrupts the audio route. Default true. */
  recoverAudioRoute?: boolean;

  /**
   * The model asked for a tool. Reply with `sendToolResult(callId, output)`; the engine times it out.
   * `rawArguments` is the argument text as the model sent it: when it doesn't parse, `args` is `{}`,
   * so check it before running a tool that writes.
   */
  onToolCall?: (name: string, callId: string, args: Record<string, any>, rawArguments: string) => void;
  /** Every event the server sent, after the engine handled it. Observation only. */
  onServerEvent?: (event: RealtimeEvent) => void;
  /** What the engine did and saw, for the app's telemetry and logs. Observation only. */
  onEvent?: (event: VoiceEvent) => void;
  /** Something the engine did by itself, or a problem it saw (CONTRACT §6). */
  onNotice?: (notice: RealtimeVoiceNotice) => void;
  /** How long a tool call may go without output before it is answered with an error. 0: none. Default 30,000. */
  toolTimeoutMs?: number;
  /** What the assistant is handed when a tool times out (JSON text). Default `TOOL_TIMEOUT_OUTPUT`. */
  toolTimeoutOutput?: string;
  /** The longest tool output sent as is (string length); longer gets a discard notice. Default 50,000. */
  maxToolOutputChars?: number;
  /**
   * How long each network step of `connect()` may take: the `session()` mint, then the SDP
   * exchange with the calls URL, answer body included. Past it the step is aborted and the connect
   * fails with a `ConnectTimeoutError`. 0 or less: no limit. Default 20,000 (CONTRACT §6).
   */
  connectTimeoutMs?: number;
  /**
   * How long the peer connection may stay `disconnected` before the session ends with `closed`,
   * reason `peer_disconnected`. A brief drop (a network handoff) recovers by itself and ends
   * nothing. 0 or less: only `failed` ends it. Default 15,000 (CONTRACT §6).
   */
  disconnectGraceMs?: number;
  onReady?: () => void;
  onClosed?: () => void;
  onError?: (error: Error) => void;
}

/**
 * Something the engine did by itself to keep the assistant talking, or a problem it saw. Same cases on every
 * engine (CONTRACT §6).
 */
export type RealtimeVoiceNotice =
  /** No output within `toolTimeoutMs`: answered with an error; a later result is dropped. */
  | { kind: 'toolTimedOut'; name: string; callId: string; afterMs: number }
  /** Output over `maxToolOutputChars`: a discard notice went instead. An error. */
  | { kind: 'toolOutputDiscarded'; name: string; callId: string; chars: number; limit: number }
  /** `field` not in any `session.updated` 10 s after the config: a warning. */
  | { kind: 'configEchoLate'; field: ConfigField }
  /** A late echo arrived after the warning, before the error deadline. */
  | { kind: 'configEchoArrivedLate'; field: ConfigField }
  /** Still unconfirmed 45 s after the config: the assistant may be running without it. An error. */
  | { kind: 'configNotConfirmed'; field: ConfigField; echoes: number; updatesSent: number };

export type ConfigField = 'instructions' | 'tools';

/**
 * A step of `connect()`: creating the `peer`, `mic` (`getUserMedia`), `offer` (the SDP offer),
 * `session` (the app's mint, `options.session`), `answer` (the SDP exchange with the calls URL)
 * and `remote_description` (applying the answer). Only `session` and `answer` can time out.
 */
export type ConnectStep = 'peer' | 'mic' | 'offer' | 'session' | 'answer' | 'remote_description';

/** Default for `connectTimeoutMs`. */
export const DEFAULT_CONNECT_TIMEOUT_MS = 20_000;
/** Default for `disconnectGraceMs`. */
export const DEFAULT_DISCONNECT_GRACE_MS = 15_000;

/** A connect step got no answer within `connectTimeoutMs`. `connect()` rejects with it. */
export class ConnectTimeoutError extends Error {
  constructor(readonly step: ConnectStep, readonly afterMs: number) {
    super(`Voice connect step "${step}" got no answer within ${afterMs} ms`);
    this.name = 'ConnectTimeoutError';
  }
}

/** The calls endpoint answered the SDP offer with a status outside 2xx. `connect()` rejects with it. */
export class CallsEndpointError extends Error {
  constructor(readonly status: number, readonly host: string) {
    super(`Realtime calls endpoint answered ${status}`);
    this.name = 'CallsEndpointError';
  }
}

/** Why the last `connect()` failed (CONTRACT §6). */
export interface ConnectFailure {
  step: ConnectStep;
  /** What `connect()` rejected with. */
  error: Error;
  /** The step ran past `connectTimeoutMs`. */
  timedOut: boolean;
  /** The calls endpoint's host, when the `answer` step failed. */
  host?: string;
  /** The calls endpoint's HTTP status, when it answered outside 2xx. */
  status?: number;
}

/**
 * What the engine did and saw, so the app can rebuild its telemetry and logs outside the engine.
 * Each fires once per occurrence, in the order it happened.
 */
export type VoiceEvent =
  /** Connect progress, ms since `connect()` was called. */
  | { type: 'connect.stage'; stage: 'peer' | 'mic' | 'answer' | 'channel_open' | 'config_sent' | 'ready'; ms: number }
  /** A newer `connect()` (or a teardown) took over this one, which closed what it had opened. */
  | { type: 'connect.superseded' }
  /** The SDP offer sent and the answer received (for the app's RTC diagnostics). */
  | { type: 'sdp.offer'; sdp: string }
  | { type: 'sdp.answer'; sdp: string }
  /** The session config went out: one entry per `session.update`, its UTF-8 size in bytes (0: not sent). */
  | { type: 'config.sent'; bytes: number[] }
  /** A `session.updated` confirmed a field sent in the config. */
  | { type: 'config.confirmed'; field: ConfigField; echoes: number }
  /** An item the engine sent was refused because a response was running; it waits again. */
  | { type: 'response.refused'; item: GateItem['kind']; requeued: boolean }
  /** A response started (`response.created`), whoever started it. */
  | { type: 'response.started'; id: string; metadata: Metadata }
  /** A response ended (`response.done` / `response.cancelled`). */
  | { type: 'response.finished'; id: string; status: string; metadata: Metadata }
  /** Token usage reported on `response.done` (for the app's llm_calls row). */
  | { type: 'usage'; responseId: string; usage: Record<string, any> }
  | { type: 'tool.started'; name: string; callId: string }
  /** `outcome`: sent as is, replaced by the timeout error, replaced by the discard notice, or dropped (not ready, or no call waits). */
  | { type: 'tool.finished'; name: string; callId: string; ms: number; outcome: 'ok' | 'timeout' | 'oversized' | 'dropped'; chars: number }
  /** The person started or stopped talking (server VAD). */
  | { type: 'speech.started' }
  | { type: 'speech.stopped' }
  /** The assistant's voice started or stopped playing (`output_audio_buffer.*`). */
  | { type: 'audio.started' }
  | { type: 'audio.stopped' }
  /** A final transcript: what the person said, or what the assistant said. `itemId`: its conversation item. */
  | { type: 'transcript'; role: 'user' | 'assistant'; text: string; itemId?: string }
  /** The mic or playback was brought back after an interruption. */
  | { type: 'audio.recovered'; reason: string; actions: ('mic_reacquired' | 'playback_resumed')[] }
  | { type: 'audio.recoveryFailed'; reason: string; message: string; name: string; trackState: string | null; trackMuted: boolean | null }
  /** The browser refused to play the assistant's audio (autoplay without a gesture): the app asks for a tap. */
  | { type: 'audio.playbackBlocked'; message: string; name: string }
  /** An event too large for the data channel (UTF-8 bytes over `maxMessageSize`) was not sent. */
  | { type: 'message.tooLarge'; eventType: string; bytes: number; limit: number }
  /** The data channel threw on send: the event was lost. */
  | { type: 'message.sendFailed'; eventType: string; bytes: number; message: string }
  /**
   * A server `error` event (`fatal: false`), or a failure that ended the session (`fatal: true`):
   * code `connect_timeout` when a step ran past `connectTimeoutMs`, else `connect_failed`. Fatal
   * ones carry the `step`; `answer` adds the calls endpoint's `host`, and its HTTP `status` when it
   * answered outside 2xx.
   */
  | { type: 'error'; code: string; message: string; fatal: boolean; step?: ConnectStep; host?: string; status?: number }
  | { type: 'reconnecting' }
  /** The new connection from `reconnect()` is ready. */
  | { type: 'reconnected' }
  /**
   * The session ended: `shutdown()`, the data channel closing, the peer failing, or the peer staying
   * disconnected past `disconnectGraceMs`. The two peer reasons carry the ICE connection state and
   * the page's visibility at that moment.
   */
  | { type: 'closed'; reason: 'shutdown' | 'channel_closed' }
  | { type: 'closed'; reason: 'peer_failed' | 'peer_disconnected'; iceState?: RTCIceConnectionState; visibility?: DocumentVisibilityState };

/** The current WebRTC audio stats (CONTRACT §4): numeric W3C fields only. Counters are cumulative. */
export interface RealtimeStatsReport {
  /** `inbound-rtp`, kind audio: the model's voice arriving. */
  inboundAudio: Record<string, number>;
  /** `outbound-rtp`, kind audio: the mic going out. */
  outboundAudio: Record<string, number>;
  /** `media-source`, kind audio: the local mic track. */
  micSource: Record<string, number>;
  /** The selected (or nominated) ICE candidate pair that succeeded. */
  candidatePair: Record<string, number>;
  /** The state of the selected pair (or else the nominated one), succeeded or not; null when there is none. */
  candidatePairState: string | null;
  /** When the report was taken (ms since the epoch). */
  takenAt: number;
}

/** Whether a transcription model takes `keywords`. */
export function transcriptionModelTakesKeywords(model: string): boolean {
  return model.startsWith('gpt-live-transcribe') || model.startsWith('gpt-transcribe');
}

/** What the assistant is handed when a tool times out. */
export const TOOL_TIMEOUT_OUTPUT = '{"error":"Tool execution failed"}';

/** The discard notice: the assistant asks the person to narrow the request. */
export function discardNotice(tool: string, chars: number): string {
  return JSON.stringify({
    error: 'Tool result exceeded the realtime channel size limit and was discarded.',
    hint: 'Ask the user to narrow the request, or call a smaller-scoped tool.',
    originalSizeBytes: chars,
    toolName: tool,
  });
}

/** The echo check warns at the first deadline and reports an error at the second. */
export const CONFIG_ECHO_FIRST_DEADLINE_MS = 10_000;
export const CONFIG_ECHO_ERROR_DEADLINE_MS = 45_000;
/** How long after the person stops talking the queue waits for their reply to start (CONTRACT §5). */
export const PERSON_TURN_GRACE_MS = 2_000;
export const DEFAULT_VERBATIM_PREFIX =
  'Read the following text exactly as written, word for word. Do not summarize, interpret, or add commentary. Just read it aloud:\n\n';

const DEFAULT_CALLS_URL = 'https://api.openai.com/v1/realtime/calls';

/** Either state says the connection is over for good. */
function peerFailed(peer: RTCPeerConnection): boolean {
  return peer.iceConnectionState === 'failed' || peer.connectionState === 'failed';
}

/** The host of a URL, or the URL itself when it doesn't parse. */
function hostOf(url: string): string {
  try { return new URL(url).host; } catch { return url; }
}

type Call = { name: string; startedAt: number; timer?: ReturnType<typeof setTimeout> };

export class VoiceController {
  private peer: RTCPeerConnection | null = null;
  private channel: RTCDataChannel | null = null;
  private stream: MediaStream | null = null;
  private audio: HTMLAudioElement | null = null;
  private readonly gate = new ResponseGate();
  /** Tool calls waiting on output: their names, start times and timeouts. */
  private readonly calls = new Map<string, Call>();
  private echo = { epoch: 0, updatesSent: 0, echoes: 0, instructions: false, tools: false, late: new Set<string>() };
  /** Bumped on every connect and teardown: callbacks from an older connection do nothing. */
  private generation = 0;
  private lastSentInstructions: string | null;
  /** An `updateInstructions` that came before the channel was ready: sent once it is. */
  private pendingInstructions: string | null = null;
  /** `addContext` items that came before the channel was ready. */
  private pendingContext: RealtimeEvent[] = [];
  private vocabulary: TranscriptionVocabulary | null;
  private mintedTranscriptionModel: string | null = null;
  /** The `audio.input` the session was configured with, so a vocabulary change resends all of it. */
  private audioInput: Record<string, any> | null = null;
  private reconnecting = false;
  /** `connect()` hasn't finished: a loss seen now is judged when it does. */
  private connecting = false;
  /** The session was ready: the gate and tool calls hold its conversation until `dropConversation`. */
  private conversing = false;
  private failure: ConnectFailure | null = null;
  /** Runs while the peer is `disconnected` (`disconnectGraceMs`). */
  private disconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private shuttingDown = false;
  private watchedTrack: MediaStreamTrack | null = null;
  private recovery: Promise<void> | null = null;
  private timers = new Set<ReturnType<typeof setTimeout>>();

  constructor(private readonly options: VoiceControllerOptions) {
    this.lastSentInstructions = options.initialInstructions ?? null;
    this.vocabulary = options.transcription ?? null;
  }

  // MARK: connecting

  async connect(): Promise<void> {
    const generation = ++this.generation;
    this.shuttingDown = false;
    this.closedReported = false;
    this.failure = null;
    this.connecting = true;
    const startedAt = Date.now();
    const stage = (s: Extract<VoiceEvent, { type: 'connect.stage' }>['stage']) =>
      this.emit({ type: 'connect.stage', stage: s, ms: Date.now() - startedAt });

    // A connect() on a live connection replaces it: its peer, mic and conversation must not linger.
    if (this.conversing) this.dropConversation(true);
    this.closeTransport();
    let peer: RTCPeerConnection;
    try {
      peer = new RTCPeerConnection({ iceServers: this.options.iceServers ?? [{ urls: 'stun:stun.l.google.com:19302' }] });
    } catch (error) {
      throw this.connectFailed('peer', error);
    }
    this.peer = peer;
    let step: ConnectStep = 'mic';
    let host: string | undefined;
    let stream: MediaStream | null = null;
    /** A newer connect() or a teardown took over: this attempt closes what it opened and stops. */
    const superseded = () => {
      stream?.getTracks().forEach((t) => t.stop());
      peer.close();
      this.emit({ type: 'connect.superseded' });
    };
    this.audio = this.audio ?? this.options.audioElement ?? Object.assign(document.createElement('audio'), { autoplay: true });
    peer.ontrack = (e) => { if (this.audio && generation === this.generation) this.audio.srcObject = e.streams[0]; };
    const peerChanged = () => { if (generation === this.generation) this.peerStateChanged(peer); };
    peer.onconnectionstatechange = peerChanged;
    peer.oniceconnectionstatechange = peerChanged;
    stage('peer');

    try {
      stream = await navigator.mediaDevices.getUserMedia(this.options.micConstraints ?? { audio: true });
      if (generation !== this.generation) return superseded();
      this.stream = stream;
      stage('mic');
      for (const track of stream.getAudioTracks()) peer.addTrack(track, stream);
      this.watchMic(stream.getAudioTracks()[0] ?? null);

      const channel = peer.createDataChannel('_oai_dc');
      this.channel = channel;
      channel.onopen = () => { if (generation === this.generation) { stage('channel_open'); this.channelOpened(generation, stage); } };
      channel.onclose = () => { if (generation === this.generation) this.lost('channel_closed'); };
      channel.onerror = () => { if (generation === this.generation) this.gate.ready = false; };
      channel.onmessage = (e) => { if (generation === this.generation) this.received(e.data); };

      step = 'offer';
      const offer = await peer.createOffer();
      await peer.setLocalDescription(offer);
      this.emit({ type: 'sdp.offer', sdp: offer.sdp ?? '' });
      step = 'session';
      const session = await this.withConnectDeadline('session', (signal) => this.options.session(signal));
      if (generation !== this.generation) return superseded();
      this.mintedTranscriptionModel = session.transcriptionModel ?? null;
      step = 'answer';
      const callsUrl = session.callsUrl ?? DEFAULT_CALLS_URL;
      host = hostOf(callsUrl);
      const answer = await this.withConnectDeadline('answer', async (signal) => {
        const response = await fetch(callsUrl, {
          method: 'POST',
          headers: { Authorization: `Bearer ${session.token}`, 'Content-Type': 'application/sdp' },
          body: offer.sdp,
          signal,
        });
        if (!response.ok) throw new CallsEndpointError(response.status, hostOf(callsUrl));
        return response.text();
      });
      if (generation !== this.generation) return superseded();
      step = 'remote_description';
      await peer.setRemoteDescription({ type: 'answer', sdp: answer });
      if (generation !== this.generation) return superseded();
      this.connecting = false;
      if (channel.readyState === 'closed' || peerFailed(peer)) throw new Error('Voice connection lost while connecting');
      this.peerStateChanged(peer);   // a drop seen while connecting gets its grace from now
      stage('answer');
      this.emit({ type: 'sdp.answer', sdp: answer });
      this.listenForRouteChanges(true);
    } catch (error) {
      stream?.getTracks().forEach((t) => t.stop());
      peer.close();
      if (generation !== this.generation) return;   // superseded: the newer connect reports for itself
      this.connectFailed(step, error, step === 'answer' ? host : undefined);
      throw error;
    }
  }

  /** Records and reports a failed connect. Returns `error`, for the caller to throw. */
  private connectFailed(step: ConnectStep, error: unknown, host?: string): unknown {
    const asError = error instanceof Error ? error : new Error(String(error));
    const timedOut = error instanceof ConnectTimeoutError;
    const status = error instanceof CallsEndpointError ? error.status : undefined;
    const endpoint = { ...(host ? { host } : {}), ...(status !== undefined ? { status } : {}) };
    this.failure = { step, error: asError, timedOut, ...endpoint };
    this.connecting = false;
    this.clearDisconnectTimer();
    this.emit({ type: 'error', code: timedOut ? 'connect_timeout' : 'connect_failed', message: asError.message, fatal: true, step, ...endpoint });
    this.call(() => this.options.onError?.(asError));
    return error;
  }

  /** Why the last `connect()` failed: its step, and the calls endpoint's host and HTTP status. Null if it didn't. */
  get connectFailure(): ConnectFailure | null { return this.failure; }

  /**
   * Runs one network step of the connect against `connectTimeoutMs`. Past it, `work`'s signal
   * aborts and the step rejects with a `ConnectTimeoutError`, whether or not `work` stops.
   */
  private withConnectDeadline<T>(step: ConnectStep, work: (signal: AbortSignal) => Promise<T>): Promise<T> {
    const timeoutMs = this.options.connectTimeoutMs ?? DEFAULT_CONNECT_TIMEOUT_MS;
    const abort = new AbortController();
    if (timeoutMs <= 0) return work(abort.signal);
    let timer: ReturnType<typeof setTimeout> | undefined;
    const deadline = new Promise<never>((_, reject) => {
      timer = setTimeout(() => {
        reject(new ConnectTimeoutError(step, timeoutMs));   // first: work may reject on the abort
        abort.abort();
      }, timeoutMs);
    });
    const running = (async () => work(abort.signal))();   // a synchronous throw rejects too
    return Promise.race([running, deadline]).finally(() => clearTimeout(timer));
  }

  private channelOpened(generation: number, stage: (s: 'config_sent' | 'ready') => void): void {
    this.later(() => {
      if (generation !== this.generation || this.channel?.readyState !== 'open') return;
      const sessions = this.options.sessionConfig().map((s) => this.withVocabulary(s));
      const bytes = sessions.map((session) => {
        const event = { type: 'session.update', session };
        return this.sendEvent(event) ? utf8Bytes(JSON.stringify(event)) : 0;
      });
      this.emit({ type: 'config.sent', bytes });
      stage('config_sent');
      this.checkConfigEchoes(sessions);
      this.later(() => {
        if (generation !== this.generation || this.channel?.readyState !== 'open') return;
        this.playAudio();   // unblocks audio on iOS Safari
        this.gate.ready = true;
        this.conversing = true;
        stage('ready');
        if (this.reconnecting) { this.reconnecting = false; this.emit({ type: 'reconnected' }); }
        this.call(() => this.options.onReady?.());
        if (this.pendingInstructions !== null) {
          const pending = this.pendingInstructions;
          this.pendingInstructions = null;
          this.updateInstructions(pending);
        }
        const context = this.pendingContext;
        this.pendingContext = [];
        for (const event of context) this.sendEvent(event);
        this.sendNext();
      }, 1000);
    }, 500);
  }

  /**
   * The peer's ICE or connection state changed. `failed` is final. `disconnected` often recovers by
   * itself, so it ends the session only if it lasts `disconnectGraceMs`. Only ICE says
   * `disconnected` here: `connectionState` can lag behind a recovery.
   */
  private peerStateChanged(peer: RTCPeerConnection): void {
    if (this.connecting) return;
    if (peerFailed(peer)) return this.lost('peer_failed');
    const ice = peer.iceConnectionState;
    if (ice === 'connected' || ice === 'completed') this.clearDisconnectTimer();
    if (ice !== 'disconnected') return;
    const graceMs = this.options.disconnectGraceMs ?? DEFAULT_DISCONNECT_GRACE_MS;
    if (graceMs <= 0 || this.disconnectTimer || this.closedReported) return;
    this.disconnectTimer = setTimeout(() => {
      this.disconnectTimer = null;
      if (this.peer === peer && peer.iceConnectionState === 'disconnected') this.lost('peer_disconnected');
    }, graceMs);
  }

  private clearDisconnectTimer(): void {
    if (this.disconnectTimer) clearTimeout(this.disconnectTimer);
    this.disconnectTimer = null;
  }

  /** The connection went away by itself. The app decides whether to `reconnect()`. */
  private lost(reason: 'channel_closed' | 'peer_failed' | 'peer_disconnected'): void {
    this.clearDisconnectTimer();
    this.gate.ready = false;
    if (this.connecting || this.shuttingDown || this.closedReported) return;   // once per connection
    this.closedReported = true;
    this.emit(reason === 'channel_closed' ? { type: 'closed', reason } : {
      type: 'closed', reason,
      iceState: this.peer?.iceConnectionState,
      visibility: typeof document !== 'undefined' ? document.visibilityState : undefined,
    });
    this.call(() => this.options.onClosed?.());
  }
  private closedReported = false;

  /**
   * Replaces a lost connection with a new one (a new peer and session). Announcements (`instruct`,
   * `readText`) and context (`addContext`) still waiting are kept and sent once it is ready; tool
   * calls and turns of the old conversation are dropped (a new session has none of it).
   */
  async reconnect(): Promise<void> {
    this.emit({ type: 'reconnecting' });
    this.teardown(true);
    this.reconnecting = true;
    await this.connect();
  }

  /** Ends the session and drops everything waiting. */
  shutdown(): void {
    if (this.channel?.readyState === 'open') {
      try {
        this.channel.send(JSON.stringify({ type: 'response.cancel' }));
        this.channel.send(JSON.stringify({ type: 'input_audio_buffer.clear' }));
      } catch { /* closing anyway */ }
    }
    const wasConnected = this.peer !== null;
    this.teardown(false);
    this.shuttingDown = true;
    if (wasConnected) {
      this.emit({ type: 'closed', reason: 'shutdown' });
      this.call(() => this.options.onClosed?.());
    }
  }

  private teardown(keepAnnouncements: boolean): void {
    this.generation++;
    this.dropConversation(keepAnnouncements);
    if (!keepAnnouncements) { this.pendingInstructions = null; this.pendingContext = []; }
    this.reconnecting = false;
    this.connecting = false;
    this.closeTransport();
  }

  /** Forgets the old session's response, tool calls, turns and timers: a new session has none of it. */
  private dropConversation(keepAnnouncements: boolean): void {
    this.conversing = false;
    this.gate.reset(keepAnnouncements);
    for (const call of this.calls.values()) if (call.timer) clearTimeout(call.timer);
    this.calls.clear();
    for (const timer of this.timers) clearTimeout(timer);
    this.timers.clear();
    this.echo.epoch++;
  }

  /** Closes the peer, channel and mic of the current connection, silently. */
  private closeTransport(): void {
    this.clearDisconnectTimer();
    this.gate.ready = false;
    this.listenForRouteChanges(false);
    this.watchMic(null);
    const channel = this.channel;
    if (channel) { channel.onmessage = null; channel.onclose = null; channel.onopen = null; channel.onerror = null; }
    this.stream?.getTracks().forEach((t) => t.stop());
    channel?.close();
    this.peer?.close();
    this.channel = null;
    this.peer = null;
    this.stream = null;
    if (this.audio) this.audio.srcObject = null;
  }

  /** Starts the assistant's audio; a refusal (autoplay without a gesture) is reported, not thrown. */
  private playAudio(): void {
    const played = this.audio?.play();
    played?.catch((error: unknown) => this.emit({
      type: 'audio.playbackBlocked',
      message: error instanceof Error ? error.message : String(error),
      name: error instanceof Error ? error.name : '',
    }));
  }

  /**
   * The data channel's negotiated message limit (`RTCPeerConnection.sctp.maxMessageSize`), raw:
   * undefined before the channel is negotiated or where the browser doesn't report it, Infinity
   * where it has no limit. The app sizes its payloads against it.
   */
  get maxMessageSize(): number | undefined {
    return this.peer?.sctp?.maxMessageSize;
  }

  isReady(): boolean {
    return this.gate.ready && this.channel?.readyState === 'open';
  }

  // MARK: speaking (all through the gate)

  /** Adds `text` as the user's turn and asks for a reply. Waits its turn behind anything running. */
  speak(text: string): void {
    this.submit({ kind: 'speech', text });
  }

  /**
   * Asks for one reply governed by `instructions` alone (an announcement). `metadata` is echoed
   * on that response's `response.created` / `response.done` and lets `withdrawInstructions` find it.
   */
  instruct(instructions: string, metadata?: Metadata): void {
    this.submit(metadata ? { kind: 'instructions', text: instructions, metadata } : { kind: 'instructions', text: instructions });
  }

  /**
   * Takes back `instruct` calls tagged with `metadata` the app no longer wants spoken (it showed
   * the alert another way): dropped if still waiting, cancelled if their response is running or as
   * soon as it is created. Other responses are left alone.
   */
  withdrawInstructions(metadata: Metadata): void {
    const running = this.gate.withdraw(metadata);
    if (running) this.sendEvent({ type: 'response.cancel', response_id: running });
  }

  /** Reads `text` word for word, ahead of anything waiting; a newer read replaces one still waiting. */
  readText(text: string, verbatimPrefix?: string): void {
    this.submit(verbatimPrefix === undefined ? { kind: 'read', text } : { kind: 'read', text, prefix: verbatimPrefix });
  }

  /** Stops what the assistant is saying and drops what was waiting, the rest of the answer included. */
  stopSpeaking(): void {
    if (!this.gate.isActive) return;
    this.sendEvent({ type: 'response.cancel' });
    this.gate.cancelled();
  }

  /**
   * Adds text the assistant should know, with no reply asked for. The assistant may use it in its
   * next answer to the person; nothing is spoken because of it.
   *
   * One `conversation.item.create` (a user message), no `response.create`. It isn't a response, so
   * it doesn't wait for one: when the session is ready it goes at once, even while a response is
   * running or a tool call is unanswered. Before then (connecting, or a reconnect in progress) it
   * waits and goes, in call order, as soon as the session is ready; `reconnect()` keeps it,
   * `shutdown()` drops it.
   *
   * `options.images` are attached to the same user message after the text, one
   * `input_image` each, in order: a `data:image/…;base64,` URL (or any URL the Realtime API takes).
   * The message travels whole on the data channel, so size the images to the negotiated message
   * limit: an event over it is refused and nothing of it is sent.
   *
   * Web also takes a `role` first (`assistant`, `system`), for background turns.
   */
  addContext(text: string, options?: { images?: string[] }): void;
  addContext(role: 'user' | 'assistant' | 'system', text: string): void;
  addContext(roleOrText: string, second?: string | { images?: string[] }): void {
    const [role, text] = typeof second === 'string' ? [roleOrText, second] : ['user', roleOrText];
    const images = typeof second === 'object' && second ? (second.images ?? []) : [];
    const content: Record<string, unknown>[] = [{ type: role === 'assistant' ? 'output_text' : 'input_text', text }];
    for (const image of images) content.push({ type: 'input_image', image_url: image });
    const event = { type: 'conversation.item.create', item: { type: 'message', role, content } };
    if (this.isReady()) this.sendEvent(event);
    else this.pendingContext.push(event);
  }

  /**
   * Replaces the session's instructions. Sent now when ready (true); otherwise kept and sent once
   * the channel is ready (false). The same text as last sent sends nothing.
   */
  updateInstructions(instructions: string): boolean {
    if (!this.isReady()) {
      this.pendingInstructions = instructions;
      return false;
    }
    if (instructions === this.lastSentInstructions) return true;
    const sent = this.sendEvent({ type: 'session.update', session: { type: 'realtime', instructions: this.shape(instructions) } });
    if (sent) this.lastSentInstructions = instructions;
    return sent;
  }

  /**
   * Replaces the transcriber's vocabulary for the rest of the session and any reconnect. Sent now
   * when ready, else with the session config. The whole `audio.input` goes again, turn detection
   * included: the server merges `session.update` at the top level only, so a partial one would
   * drop turn detection. Nothing goes if the config carried no `audio.input`.
   */
  updateTranscription(vocabulary: TranscriptionVocabulary): boolean {
    this.vocabulary = vocabulary;
    if (!this.isReady() || !this.audioInput) return false;
    const input = this.mergeVocabulary(this.audioInput);
    this.audioInput = input;
    return this.sendEvent({ type: 'session.update', session: { type: 'realtime', audio: { input } } });
  }

  private submit(item: GateItem): void {
    const now = this.gate.submit(item);
    if (now) this.send(now);
  }

  private sendNext(): void {
    const item = this.gate.next();
    if (item) this.send(item);
  }

  /** Puts a gated item on the wire. The gate is already held for its response. */
  private send(item: GateItem): void {
    switch (item.kind) {
      case 'speech':
        this.sendEvent({
          type: 'conversation.item.create',
          item: { type: 'message', role: 'user', content: [{ type: 'input_text', text: (this.options.speakPrefix ?? '') + item.text }] },
        });
        this.sendEvent({ type: 'response.create' });
        break;
      case 'instructions': {
        const response: Record<string, any> = { instructions: this.shape(item.text) };
        if (item.metadata) response.metadata = item.metadata;
        this.sendEvent({ type: 'response.create', response });
        break;
      }
      case 'read':
        this.sendEvent({ type: 'response.create', response: { instructions: (item.prefix ?? this.options.verbatimPrefix ?? DEFAULT_VERBATIM_PREFIX) + item.text } });
        break;
      case 'continuation':
        this.sendEvent({ type: 'response.create' });
        break;
    }
  }

  private shape(instructions: string): string {
    return this.options.shapeInstructions ? this.options.shapeInstructions(instructions) : instructions;
  }

  // MARK: tools

  /**
   * The output of a tool call from `onToolCall` (JSON text). Each output is added as it comes; the
   * answer goes on once every call has its output and nothing else is running. Longer than
   * `maxToolOutputChars`: a discard notice goes instead. A call already answered (it timed out),
   * never made, or from before a reconnect drops it.
   */
  sendToolResult(callId: string, output: string): void {
    const call = this.calls.get(callId);
    const name = call?.name ?? '';
    const limit = this.options.maxToolOutputChars ?? 50_000;
    const tooLong = output.length > limit;
    const sent = this.deliverToolResult(callId, tooLong ? discardNotice(name, output.length) : output);
    this.emit({ type: 'tool.finished', name, callId, ms: call ? Date.now() - call.startedAt : 0, outcome: !sent ? 'dropped' : tooLong ? 'oversized' : 'ok', chars: output.length });
    if (sent && tooLong) this.notice({ kind: 'toolOutputDiscarded', name, callId, chars: output.length, limit });
  }

  /** Sends one output through the gate. False when nothing was sent (not ready, or no call waits). */
  private deliverToolResult(callId: string, output: string): boolean {
    if (!this.isReady()) return false;
    const action = this.gate.toolResult(callId);
    if (action.kind === 'stale') return false;
    const call = this.calls.get(callId);
    if (call?.timer) clearTimeout(call.timer);
    this.calls.delete(callId);
    this.sendEvent({ type: 'conversation.item.create', item: { type: 'function_call_output', call_id: callId, output } });
    if (action.continueNow) this.send({ kind: 'continuation' });
    return true;
  }

  private toolCallTimedOut(callId: string, afterMs: number): void {
    const call = this.calls.get(callId);
    if (!call || !this.gate.pendingCalls.has(callId)) return;
    if (this.deliverToolResult(callId, this.options.toolTimeoutOutput ?? TOOL_TIMEOUT_OUTPUT)) {
      this.emit({ type: 'tool.finished', name: call.name, callId, ms: Date.now() - call.startedAt, outcome: 'timeout', chars: 0 });
      this.notice({ kind: 'toolTimedOut', name: call.name, callId, afterMs });
    }
  }

  // MARK: server events

  private received(data: unknown): void {
    let message: RealtimeEvent;
    try { message = JSON.parse(String(data)); } catch { return; }
    const type: string = message.type ?? '';
    switch (type) {
      case 'output_audio_buffer.started': this.emit({ type: 'audio.started' }); break;
      case 'output_audio_buffer.stopped': this.emit({ type: 'audio.stopped' }); break;
      case 'conversation.item.input_audio_transcription.completed':
        if (message.transcript) this.emit({ type: 'transcript', role: 'user', text: message.transcript, itemId: message.item_id });
        break;
      case 'response.output_audio_transcript.done':
        if (message.transcript) this.emit({ type: 'transcript', role: 'assistant', text: message.transcript, itemId: message.item_id });
        break;
      case 'response.function_call_arguments.done': {
        let args: Record<string, any> = {};
        try { args = message.arguments ? JSON.parse(message.arguments) : {}; } catch { /* empty */ }
        const callId: string = message.call_id;
        const name: string = message.name || '';
        // The answer now waits on this call's output (see ResponseGate), for so long.
        this.gate.toolCall(callId);
        const timeoutMs = this.options.toolTimeoutMs ?? 30_000;
        const call: Call = { name, startedAt: Date.now() };
        if (timeoutMs > 0) call.timer = setTimeout(() => this.toolCallTimedOut(callId, timeoutMs), timeoutMs);
        this.calls.set(callId, call);
        this.emit({ type: 'tool.started', name, callId });
        this.call(() => this.options.onToolCall?.(name, callId, args, message.arguments ?? ''));
        break;
      }
      case 'input_audio_buffer.speech_started':
        // The person's turn comes before anything queued.
        this.gate.handle(type, message);
        this.emit({ type: 'speech.started' });
        break;
      case 'input_audio_buffer.speech_stopped': {
        // The server starts the person's reply now. If it never does, don't hold the queue.
        const stamp = this.gate.speechStopped();
        this.later(() => {
          const item = this.gate.personTurnOver(stamp);
          if (item) this.send(item);
        }, PERSON_TURN_GRACE_MS);
        this.emit({ type: 'speech.stopped' });
        break;
      }
      case 'response.created': {
        this.gate.handle(type, message);
        const withdrawn = this.gate.takeCancellation();
        if (withdrawn) this.sendEvent({ type: 'response.cancel', response_id: withdrawn });
        this.emit({ type: 'response.started', id: message.response?.id ?? '', metadata: this.gate.currentResponse?.metadata ?? {} });
        break;
      }
      case 'response.done':
      case 'response.cancelled': {
        const response = message.response ?? {};
        const metadata = this.gate.currentResponse?.metadata ?? {};
        const item = this.gate.handle(type, message);
        this.emit({ type: 'response.finished', id: response.id ?? '', status: response.status ?? (type === 'response.cancelled' ? 'cancelled' : ''), metadata });
        if (response.usage) this.emit({ type: 'usage', responseId: response.id ?? '', usage: response.usage });
        if (item) this.send(item);
        break;
      }
      case 'session.updated':
        this.recordConfigEcho(message);
        break;
      case 'error': {
        const refused = isActiveResponseError(message) ? this.gate.sentItem : null;
        this.gate.handle(type, message);
        if (refused) this.emit({ type: 'response.refused', item: refused.kind, requeued: true });
        this.emit({ type: 'error', code: message.error?.code ?? '', message: message.error?.message ?? '', fatal: false });
        break;
      }
    }
    this.call(() => this.options.onServerEvent?.(message));
  }

  // MARK: transcription vocabulary

  /** The app's `session.update` payload with the vocabulary (and the mint's model) put into its `audio.input.transcription`. */
  private withVocabulary(session: Record<string, any>): Record<string, any> {
    const input = session?.audio?.input;
    if (!input || typeof input !== 'object') return session;
    const merged = this.mergeVocabulary(input);
    this.audioInput = merged;
    return { ...session, audio: { ...session.audio, input: merged } };
  }

  private mergeVocabulary(input: Record<string, any>): Record<string, any> {
    if (!input.transcription || typeof input.transcription !== 'object') return input;
    const transcription: Record<string, any> = { ...input.transcription };
    if (this.mintedTranscriptionModel) transcription.model = this.mintedTranscriptionModel;
    if (this.vocabulary) {
      const prompt = this.vocabulary.prompt?.trim();
      if (prompt) transcription.prompt = prompt; else delete transcription.prompt;
      if (this.vocabulary.keywords?.length) transcription.keywords = this.vocabulary.keywords;
      else delete transcription.keywords;
    }
    if (!transcriptionModelTakesKeywords(String(transcription.model ?? ''))) delete transcription.keywords;
    return { ...input, transcription };
  }

  // MARK: config echo check (CONTRACT §6)

  /** Watches the `session.updated` echoes for the instructions and tools just sent. Observation only. */
  private checkConfigEchoes(sessions: Record<string, any>[]): void {
    const epoch = this.echo.epoch + 1;
    this.echo = { epoch, updatesSent: sessions.length, echoes: 0, instructions: false, tools: false, late: new Set() };
    const fields: ConfigField[] = [];
    if (sessions.some((s) => typeof s.instructions === 'string' && s.instructions.length > 0)) fields.push('instructions');
    if (sessions.some((s) => Array.isArray(s.tools) && s.tools.length > 0)) fields.push('tools');
    if (fields.length === 0) return;
    const missing = () => (this.channel?.readyState !== 'open' || this.echo.epoch !== epoch)
      ? [] : fields.filter((f) => !this.echo[f]);
    this.later(() => {
      for (const field of missing()) {
        this.echo.late.add(field);
        this.notice({ kind: 'configEchoLate', field });
      }
    }, CONFIG_ECHO_FIRST_DEADLINE_MS);
    this.later(() => {
      for (const field of missing()) {
        this.notice({ kind: 'configNotConfirmed', field, echoes: this.echo.echoes, updatesSent: this.echo.updatesSent });
      }
    }, CONFIG_ECHO_ERROR_DEADLINE_MS);
  }

  /** One `session.updated`: what it confirms. An echo that omits a field doesn't clear one already confirmed. */
  private recordConfigEcho(message: RealtimeEvent): void {
    this.echo.echoes++;
    const session = message.session ?? {};
    const confirm = (field: ConfigField) => {
      if (this.echo[field]) return;
      this.echo[field] = true;
      this.emit({ type: 'config.confirmed', field, echoes: this.echo.echoes });
      if (this.echo.late.delete(field)) this.notice({ kind: 'configEchoArrivedLate', field });
    };
    if (typeof session.instructions === 'string' && session.instructions.length > 0) confirm('instructions');
    if (Array.isArray(session.tools) && session.tools.length > 0) confirm('tools');
  }

  // MARK: observation

  /** The current WebRTC audio stats (CONTRACT §4). Null when there is no peer connection. */
  async statsReport(): Promise<RealtimeStatsReport | null> {
    const peer = this.peer;
    if (!peer) return null;
    const report = await peer.getStats();
    const entries: Record<string, any>[] = [];
    report.forEach((stat: Record<string, any>) => entries.push(stat));
    return statsReportFrom(entries);
  }

  /** The mic stream going out (for the app's level meter). */
  get localStream(): MediaStream | null { return this.stream; }

  /** The current peer connection, null when there is none. For stats and diagnostics only; the engine owns it. */
  get peerConnection(): RTCPeerConnection | null {
    return this.peer?.connectionState === 'closed' ? null : this.peer;   // a failed connect's
  }

  // MARK: microphone

  muteMic(): void { this.stream?.getAudioTracks().forEach((t) => { t.enabled = false; }); }
  unmuteMic(): void { this.stream?.getAudioTracks().forEach((t) => { t.enabled = true; }); }
  get isMuted(): boolean { return !(this.stream?.getAudioTracks().some((t) => t.enabled) ?? false); }

  /**
   * Puts a live session back on a working audio route after the OS interrupted it. On iOS a screenshot, the camera or a moment in the background mutes or
   * ends the mic track and pauses the assistant's audio, and nothing restarts them. A fresh `getUserMedia`
   * re-activates the route and `replaceTrack` swaps it onto the call without renegotiation, so the
   * conversation carries on. Does nothing when the route is healthy. Runs by itself on track
   * `ended` / `mute` / `unmute`, `devicechange` and the page becoming visible.
   */
  recoverAudio(reason = 'app'): Promise<void> {
    if (this.recovery) return this.recovery;
    this.recovery = this.doRecoverAudio(reason).finally(() => { this.recovery = null; });
    return this.recovery;
  }

  private async doRecoverAudio(reason: string): Promise<void> {
    const generation = this.generation;
    if (this.shuttingDown || !this.peer) return;
    if (typeof document !== 'undefined' && document.visibilityState && document.visibilityState !== 'visible') return;
    const actions: ('mic_reacquired' | 'playback_resumed')[] = [];
    const oldTrack = this.stream?.getAudioTracks()[0] ?? null;
    const micBroken = !oldTrack || oldTrack.readyState !== 'live' || oldTrack.muted;
    if (micBroken) {
      try {
        const stream = await navigator.mediaDevices.getUserMedia(this.options.micConstraints ?? { audio: true });
        const newTrack = stream.getAudioTracks()[0];
        // The session may have ended or moved on while the mic was being acquired.
        if (generation !== this.generation || this.shuttingDown || !this.peer || !newTrack) {
          stream.getTracks().forEach((t) => t.stop());
          return;
        }
        if (oldTrack) newTrack.enabled = oldTrack.enabled;
        const sender = this.peer.getSenders().find((s) => s.track?.kind === 'audio' || s.track === oldTrack)
          ?? this.peer.getSenders()[0];
        if (!sender) {
          stream.getTracks().forEach((t) => t.stop());
          this.emit({ type: 'audio.recoveryFailed', reason, message: 'no audio sender on the call', name: '', trackState: oldTrack?.readyState ?? null, trackMuted: oldTrack?.muted ?? null });
          return;
        }
        await sender.replaceTrack(newTrack);
        try { oldTrack?.stop(); } catch { /* already gone */ }
        this.stream = stream;
        this.watchMic(newTrack);
        actions.push('mic_reacquired');
      } catch (error) {
        this.emit({
          type: 'audio.recoveryFailed', reason,
          message: error instanceof Error ? error.message : String(error),
          name: error instanceof Error ? error.name : '',
          trackState: oldTrack?.readyState ?? null, trackMuted: oldTrack?.muted ?? null,
        });
        return;
      }
    }
    if (this.audio?.srcObject && this.audio.paused) {
      try { await this.audio.play(); actions.push('playback_resumed'); } catch (error) {
        this.emit({ type: 'audio.playbackBlocked', message: error instanceof Error ? error.message : String(error), name: error instanceof Error ? error.name : '' });
      }
    }
    if (actions.length > 0) this.emit({ type: 'audio.recovered', reason, actions });
  }

  private readonly onTrackEnded = () => { void this.recoverAudio('mic_track_ended'); };
  private readonly onTrackUnmuted = () => { void this.recoverAudio('mic_track_unmuted'); };
  private readonly onTrackMuted = () => {
    // A mute while the page is hidden is the interruption itself: recovery runs when it is visible
    // again. A mute while visible (the camera sheet, a call banner) gets a moment to clear.
    if (typeof document !== 'undefined' && document.visibilityState && document.visibilityState !== 'visible') return;
    this.later(() => { if (this.watchedTrack?.muted) void this.recoverAudio('mic_track_muted'); }, 1000);
  };
  private readonly onDeviceChange = () => { void this.recoverAudio('device_change'); };
  private readonly onVisible = () => {
    if (typeof document === 'undefined' || document.visibilityState === 'visible') void this.recoverAudio('page_visible');
  };

  private watchMic(track: MediaStreamTrack | null): void {
    if (this.options.recoverAudioRoute === false || this.watchedTrack === track) return;
    const old = this.watchedTrack;
    old?.removeEventListener?.('ended', this.onTrackEnded);
    old?.removeEventListener?.('mute', this.onTrackMuted);
    old?.removeEventListener?.('unmute', this.onTrackUnmuted);
    this.watchedTrack = track;
    track?.addEventListener?.('ended', this.onTrackEnded);
    track?.addEventListener?.('mute', this.onTrackMuted);
    track?.addEventListener?.('unmute', this.onTrackUnmuted);
  }

  private listening = false;
  private listenForRouteChanges(on: boolean): void {
    if (this.options.recoverAudioRoute === false || this.listening === on) return;
    this.listening = on;
    const media = navigator.mediaDevices as MediaDevices | undefined;
    const doc = typeof document !== 'undefined' ? document : undefined;
    if (on) {
      media?.addEventListener?.('devicechange', this.onDeviceChange);
      doc?.addEventListener?.('visibilitychange', this.onVisible);
    } else {
      media?.removeEventListener?.('devicechange', this.onDeviceChange);
      doc?.removeEventListener?.('visibilitychange', this.onVisible);
    }
  }

  // MARK: plumbing

  /**
   * Puts one event on the data channel. False when the channel isn't open (the event is lost) or
   * the event is larger than the channel takes. Raw: it skips the gate, so use `speak`, `instruct`,
   * `readText` and `addContext` for anything that may start or join a response.
   */
  sendEvent(event: RealtimeEvent): boolean {
    if (this.channel?.readyState !== 'open') return false;
    const text = JSON.stringify(event);
    const bytes = utf8Bytes(text);
    const limit = this.peer?.sctp?.maxMessageSize;
    if (limit && Number.isFinite(limit) && limit > 0 && bytes > limit) {
      this.emit({ type: 'message.tooLarge', eventType: String(event.type), bytes, limit });
      return false;
    }
    try {
      this.channel.send(text);
    } catch (error) {
      // The channel closed under us, or the browser refused the message.
      this.emit({ type: 'message.sendFailed', eventType: String(event.type), bytes, message: error instanceof Error ? error.message : String(error) });
      return false;
    }
    return true;
  }

  private later(fn: () => void, ms: number): void {
    const timer = setTimeout(() => { this.timers.delete(timer); fn(); }, ms);
    this.timers.add(timer);
  }

  private emit(event: VoiceEvent): void {
    this.call(() => this.options.onEvent?.(event));
  }

  private notice(notice: RealtimeVoiceNotice): void {
    this.call(() => this.options.onNotice?.(notice));
  }

  /** Runs an app callback. A throwing callback never breaks the session. */
  private call(fn: () => void): void {
    try { fn(); } catch (error) { console.warn('[realtime-voice] app callback threw', error); }
  }
}

/** Picks the audio entries out of a stats report's entries (CONTRACT §4). Separate so it is tested without a peer. */
export function statsReportFrom(entries: Record<string, any>[], takenAt = Date.now()): RealtimeStatsReport {
  const numbers = (stat: Record<string, any>) => {
    const out: Record<string, number> = {};
    for (const [key, value] of Object.entries(stat)) if (typeof value === 'number' && Number.isFinite(value)) out[key] = value;
    return out;
  };
  const isAudio = (stat: Record<string, any>) => (stat.kind ?? stat.mediaType) === 'audio';
  const selectedPairId = entries.find((s) => s.type === 'transport' && typeof s.selectedCandidatePairId === 'string')?.selectedCandidatePairId;
  const report: RealtimeStatsReport = { inboundAudio: {}, outboundAudio: {}, micSource: {}, candidatePair: {}, candidatePairState: null, takenAt };
  for (const stat of entries) {
    switch (stat.type) {
      case 'inbound-rtp': if (isAudio(stat)) report.inboundAudio = numbers(stat); break;
      case 'outbound-rtp': if (isAudio(stat)) report.outboundAudio = numbers(stat); break;
      case 'media-source': if (isAudio(stat)) report.micSource = numbers(stat); break;
      case 'candidate-pair': {
        const chosen = selectedPairId ? stat.id === selectedPairId : (stat.nominated || stat.selected);
        if (!chosen) break;
        if (report.candidatePairState !== 'succeeded' && typeof stat.state === 'string') report.candidatePairState = stat.state;
        if (stat.state === 'succeeded') report.candidatePair = numbers(stat);
        break;
      }
    }
  }
  return report;
}

const encoder = new TextEncoder();
/** What the data channel counts: UTF-8 bytes, not UTF-16 string length. */
function utf8Bytes(text: string): number {
  return encoder.encode(text).length;
}
