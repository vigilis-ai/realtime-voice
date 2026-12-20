/**
 * ResponseGate: one response at a time, counting the ones the server starts itself (CONTRACT §5).
 *
 * A port of Swift `ResponseGate.swift` and Kotlin `ResponseGate.kt`, rule for rule; the shared
 * scenarios in docs/scenarios check all three. Pure (no WebRTC, no DOM, no timers): VoiceController
 * owns one and sends what it returns.
 *
 * The Realtime API runs one response per conversation. With server VAD the person's own speech
 * starts one (`response.created`) the engine never asked for, so "is a response running?" follows
 * the server's events, not only the engine's own `response.create`s.
 *
 * Rules:
 *  - `response.created` (any origin) → active. `response.done` / `response.cancelled` → idle, and
 *    the next queued item goes.
 *  - `speech` / `instructions` submitted while not ready or active wait in order.
 *  - A verbatim read goes ahead of the queue; a newer read replaces one still waiting.
 *  - An item the server refuses because a response is already active goes back to the front of
 *    the queue and is sent when that response ends, once.
 *  - `withdraw(tag)` takes back tagged instructions the app no longer wants spoken: dropped if
 *    still waiting, cancelled if their response is running or once it is created. Never resent.
 *  - A response that ends with function calls is not the end of the answer. While a call has no
 *    output yet, or the answer's continuation is owed, nothing queued goes: an announcement
 *    follows the whole answer, so it never lands in the middle of one.
 *  - Tool results go through the gate: each output is added as it comes, and the continuation
 *    (`response.create`) goes once, when every call has its output and nothing else is running.
 *    Refused, it is owed again. A result for a call the gate doesn't know (never made, already
 *    answered, from before a reset) sends nothing; one for a call abandoned by `cancelled()` adds
 *    the output only, so the conversation stays valid without an answer.
 *  - While the person is talking (`input_audio_buffer.speech_started` until their reply's
 *    `response.created`), nothing queued goes: their turn comes first. `personTurnOver()` releases
 *    the queue if the server never starts that reply.
 *  - `reset(true)` (a reconnect) keeps instructions and reads still waiting; tool calls and turns
 *    belong to the old conversation and go.
 */

export type RealtimeEvent = Record<string, any>;
export type Metadata = Record<string, string>;

export type GateItem =
  /** A turn as the user: `conversation.item.create` (role user), then `response.create`. */
  | { kind: 'speech'; text: string }
  /** One reply governed by `text` (an announcement). `metadata` tags the response. */
  | { kind: 'instructions'; text: string; metadata?: Metadata }
  /** A verbatim read: ahead of everything queued; a newer one replaces it. */
  | { kind: 'read'; text: string; prefix?: string }
  /** The answer going on after its tool outputs: a bare `response.create`. Never queued. */
  | { kind: 'continuation' };

/** What to do with a tool result. */
export type ToolResultAction =
  /** Not a call the gate is waiting on: send nothing. */
  | { kind: 'stale' }
  /** Add the output. `continueNow`: then send the continuation (the gate is held for it). */
  | { kind: 'send'; continueNow: boolean };

export const ACTIVE_RESPONSE_ERROR = 'conversation_already_has_active_response';

export class ResponseGate {
  /** The data channel is open and the session configured. */
  get ready(): boolean { return this.open; }
  set ready(value: boolean) { this.open = value; if (value) this.wasReady = true; }
  private open = false;
  /** This session was ready at some point: what waits may belong to its conversation. */
  private wasReady = false;
  private active = false;
  private items: GateItem[] = [];
  /** The last item sent, until its response is accounted for: what to resend if refused. */
  private inFlight: GateItem | null = null;
  /** The response the server is running, as `response.created` reported it. */
  private current: { id: string; metadata: Metadata } | null = null;
  /** Tags withdrawn after their item was sent but before its response was created. */
  private withdrawn: Metadata[] = [];
  /** A response to cancel now: created with a withdrawn tag (`takeCancellation`). */
  private cancellation: string | null = null;
  /** Calls the model made whose output hasn't come yet. */
  private calls = new Set<string>();
  /** Calls dropped by `cancelled()`: their outputs are still added, without an answer. */
  private abandoned = new Set<string>();
  private owed = false;
  private person = false;
  /** Counts `speech_stopped`s, so a grace timer from an earlier one does nothing. */
  private speechStops = 0;

  get isActive(): boolean { return this.active; }
  get queue(): readonly GateItem[] { return this.items; }
  get pendingCalls(): ReadonlySet<string> { return this.calls; }
  /** Outputs are in and the answer hasn't been continued yet. */
  get continuationOwed(): boolean { return this.owed; }
  /** The person is talking or their reply hasn't started: queued items wait for it. */
  get personTurn(): boolean { return this.person; }
  /** The assistant's answer isn't finished: a call is out or its continuation hasn't gone. */
  get answerInProgress(): boolean { return this.calls.size > 0 || this.owed; }
  /** The response running now, if the server has reported it. */
  get currentResponse(): { id: string; metadata: Metadata } | null { return this.current; }
  /** The last item sent whose response isn't accounted for yet. */
  get sentItem(): GateItem | null { return this.inFlight; }

  /** Asks to send `item`. Returns it when it should go now (the gate is then held for its response), or null when queued. */
  submit(item: GateItem): GateItem | null {
    if (item.kind === 'read') {
      this.items = this.items.filter((i) => i.kind !== 'read');
      this.items.unshift(item);
    } else {
      this.items.push(item);
    }
    return this.next();
  }

  /** The next queued item, if one may go now; the gate is then held for its response. The continuation comes first. */
  next(): GateItem | null {
    if (!this.ready || this.active || this.person) return null;
    if (this.owed) {
      if (this.calls.size > 0) return null;
      this.owed = false;
      this.active = true;
      this.inFlight = { kind: 'continuation' };
      return this.inFlight;
    }
    if (this.calls.size > 0 || this.items.length === 0) return null;
    const item = this.items.shift()!;
    this.active = true;
    this.inFlight = item;
    return item;
  }

  /** The model asked for a tool (`response.function_call_arguments.done`). */
  toolCall(callId: string): void {
    this.calls.add(callId);
  }

  /** The app has the output for `callId`. */
  toolResult(callId: string): ToolResultAction {
    if (this.abandoned.delete(callId)) return { kind: 'send', continueNow: false };
    if (!this.calls.delete(callId)) return { kind: 'stale' };
    this.owed = true;
    if (!(this.ready && !this.active && !this.person && this.calls.size === 0)) return { kind: 'send', continueNow: false };
    this.next();
    return { kind: 'send', continueNow: true };
  }

  /** The engine cancelled the running response (the person stopped the assistant) and dropped what was waiting, the rest of the answer included. */
  cancelled(): void {
    this.active = false;
    this.inFlight = null;
    this.items = [];
    for (const call of this.calls) this.abandoned.add(call);
    this.calls.clear();
    this.owed = false;
  }

  /** A server event. Returns an item to send now, if this event freed the gate for one. */
  handle(type: string, payload: RealtimeEvent): GateItem | null {
    switch (type) {
      case 'input_audio_buffer.speech_started':
        this.person = true;
        return null;
      case 'response.created': {
        this.active = true;
        this.person = false;
        const response = payload.response ?? {};
        const id: string = typeof response.id === 'string' ? response.id : '';
        const metadata: Metadata = stringMap(response.metadata);
        this.current = { id, metadata };
        if (id) {
          const i = this.withdrawn.findIndex((tag) => matches(metadata, tag));
          if (i >= 0) {
            this.withdrawn.splice(i, 1);
            this.cancellation = id;
          }
        }
        return null;
      }
      case 'response.done':
      case 'response.cancelled':
        this.active = false;
        this.inFlight = null;
        this.current = null;
        return this.next();
      case 'error': {
        if (!isActiveResponseError(payload)) return null;
        // Refused: another response is running. Ours goes back first in line and is sent when that one ends.
        this.active = true;
        if (this.inFlight?.kind === 'continuation') {
          this.owed = true;
        } else if (this.inFlight) {
          this.items.unshift(this.inFlight);
        }
        this.inFlight = null;
        this.withdrawn = [];   // a refused response is never created
        return null;
      }
      default:
        return null;
    }
  }

  /**
   * Takes back instructions tagged `tag` (all of its keys and values): drops them if still waiting,
   * and returns the id of their running response to cancel now. If they were sent but the response
   * isn't created yet, it is cancelled when it is (`takeCancellation`).
   */
  withdraw(tag: Metadata): string | null {
    this.items = this.items.filter((i) => !carries(i, tag));
    const running = this.current && this.current.id && matches(this.current.metadata, tag) ? this.current.id : null;
    if (this.inFlight && carries(this.inFlight, tag)) {
      this.inFlight = null;   // never resent, even if refused
      if (running === null) this.withdrawn.push(tag);
    }
    return running;
  }

  /** After `response.created`: the id of that response if it carries a withdrawn tag (cancel it). */
  takeCancellation(): string | null {
    const id = this.cancellation;
    this.cancellation = null;
    return id;
  }

  /** The person stopped talking (`speech_stopped`). Returns the stamp to hand `personTurnOver`. */
  speechStopped(): number {
    this.speechStops += 1;
    return this.speechStops;
  }

  /** The person's reply never started: let the queue go. `stamp` from `speechStopped()`; a later stop makes it stale. */
  personTurnOver(stamp: number): GateItem | null {
    if (!this.person || stamp !== this.speechStops) return null;
    this.person = false;
    return this.next();
  }

  /**
   * A new connection replaces this one (`connect()`). As on a reconnect if the session had been
   * ready; else everything waiting was asked for before any session, and stays.
   */
  replaceConnection(): void {
    const waiting = this.wasReady ? null : this.items;
    this.reset(true);
    if (waiting) this.items = waiting;
  }

  /** The connection was shut down, or a new one replaces it. `keepAnnouncements`: instructions and reads still waiting survive (a reconnect). */
  reset(keepAnnouncements = false): void {
    const kept = keepAnnouncements ? this.items.filter((i) => i.kind === 'instructions' || i.kind === 'read') : [];
    this.ready = false;
    this.wasReady = false;
    this.speechStops += 1;   // an old session's grace timer does nothing
    this.active = false;
    this.items = kept;
    this.inFlight = null;
    this.current = null;
    this.withdrawn = [];
    this.cancellation = null;
    this.calls = new Set();
    this.abandoned = new Set();
    this.owed = false;
    this.person = false;
  }
}

export function isActiveResponseError(payload: RealtimeEvent): boolean {
  const error = payload.error ?? {};
  if (error.code === ACTIVE_RESPONSE_ERROR) return true;
  return typeof error.message === 'string' && error.message.toLowerCase().includes('already has an active response');
}

function stringMap(value: unknown): Metadata {
  if (!value || typeof value !== 'object') return {};
  const out: Metadata = {};
  for (const [k, v] of Object.entries(value as Record<string, unknown>)) if (typeof v === 'string') out[k] = v;
  return out;
}

function matches(metadata: Metadata, tag: Metadata): boolean {
  const keys = Object.keys(tag);
  return keys.length > 0 && keys.every((k) => metadata[k] === tag[k]);
}

function carries(item: GateItem, tag: Metadata): boolean {
  return item.kind === 'instructions' && !!item.metadata && matches(item.metadata, tag);
}
