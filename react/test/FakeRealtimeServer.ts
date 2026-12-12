// FakeRealtimeServer: the Realtime API as far as scheduling goes, reacting to what an engine sends.
// Same rules as the Swift and Kotlin `FakeRealtimeServer` (docs/scenarios/README.md): change all
// three together.

import type { RealtimeEvent } from '../src/ResponseGate';

export const ACTIVE_RESPONSE = 'conversation_already_has_active_response';
export const VERBATIM_PREFIX = 'Read the following text exactly as written';
/**
 * The runners give `speak` this prefix, so an app turn that asks for a reply (`→ item`) is told
 * apart from context added without one (`→ context:TEXT`).
 */
export const SPEAK_PREFIX = '[speak] ';

export class FakeRealtimeServer {
  readonly log: string[] = [];
  private active: string | null = null;
  private count = 0;
  private outstanding: string[] = [];
  private currentCalls: string[] = [];
  private queue: RealtimeEvent[] = [];
  /** The person cut in and is still talking: their reply starts once the queue drains. */
  private personTurnPending = false;
  private down = false;

  /**
   * `deliver` hands one event to the engine. `tick` runs the engine's timers that are due before
   * anything else happens (the web engine waits 100 ms before sending queued speech) and says
   * whether it ran any.
   */
  constructor(
    private readonly deliver: (event: RealtimeEvent) => void,
    private readonly tick: () => boolean = () => false,
  ) {}

  /** Something the engine put on the data channel. */
  received(event: RealtimeEvent): void {
    const type: string = event.type ?? '?';
    if (this.down) { this.log.push(`→ ${type} (lost: no connection)`); return; }
    switch (type) {
      case 'response.create': {
        const response = event.response;
        const label = FakeRealtimeServer.label(response?.instructions);
        if (this.active !== null) {
          this.log.push(`→ ${label} refused`);
          this.queue.push({ type: 'error', error: {
            type: 'invalid_request_error', code: ACTIVE_RESPONSE,
            message: 'Conversation already has an active response',
          } });
        } else {
          const id = this.start();
          const metadata: Record<string, string> = response?.metadata ?? {};
          const keys = Object.keys(metadata).sort();
          const tag = keys.length ? ` [${keys.map((k) => metadata[k]).join(',')}]` : '';
          this.log.push(`→ ${label} ${id}${tag}`);
          const created: RealtimeEvent = { id };
          if (response?.metadata) created.metadata = response.metadata;
          this.queue.push({ type: 'response.created', response: created });
        }
        break;
      }
      case 'conversation.item.create': {
        const item = event.item ?? {};
        if (item.type === 'function_call_output') {
          const call: string = item.call_id ?? '?';
          this.outstanding = this.outstanding.filter((c) => c !== call);
          this.log.push(`→ output ${call}`);
        } else {
          const text: string = item.content?.[0]?.text ?? '';
          this.log.push(text.startsWith(SPEAK_PREFIX) ? '→ item' : `→ context:${text}`);
        }
        break;
      }
      case 'response.cancel': {
        const wanted: string | undefined = event.response_id;
        const id = this.active;
        if (id === null || (wanted !== undefined && wanted !== id)) {
          this.log.push(wanted !== undefined ? `→ cancel ${wanted} (not running)` : '→ cancel (nothing running)');
          return;
        }
        this.log.push(`→ cancel ${id}`);
        this.queue.push(this.done(id, 'cancelled'));
        this.active = null;
        break;
      }
      case 'session.update':
        this.log.push('→ session.update');
        break;
      default:
        this.log.push(`→ ${type}`);
    }
  }

  /** One scripted step from the person, the model or the network (app steps are the runner's). */
  step(step: Record<string, any>): void {
    if (step.user === 'speaks') {
      const id = this.active;
      if (id !== null) {
        // Server VAD with interrupt_response (the default): the person's speech cuts the running
        // response off; their reply starts when they stop talking.
        this.log.push(`person cuts in on ${id}`);
        this.queue.push({ type: 'input_audio_buffer.speech_started' });
        this.queue.push(this.done(id, 'cancelled'));
        this.active = null;
        this.personTurnPending = true;
        return;
      }
      this.queue.push({ type: 'input_audio_buffer.speech_started' });
      this.startPersonTurn();
    } else if (step.model === 'calls') {
      const call: string = step.call;
      if (this.active === null) { this.log.push(`(nothing running to call ${call})`); return; }
      this.outstanding.push(call);
      this.currentCalls.push(call);
      this.log.push(`call ${call}`);
      this.queue.push({ type: 'response.function_call_arguments.done', call_id: call, name: 'lookup', arguments: '{}' });
    } else if (step.model === 'finishes') {
      const id = this.active;
      if (id === null) { this.log.push('(nothing to finish)'); return; }
      this.log.push(`done ${id}`);
      this.queue.push(this.done(id, 'completed'));
      this.active = null;
    } else if (step.connection === 'drops') {
      this.log.push('connection drops' + (this.active !== null ? ` (${this.active} lost)` : ''));
      this.active = null;
      this.outstanding = [];
      this.currentCalls = [];
      this.queue = [];
      this.personTurnPending = false;
      this.down = true;
    } else if (step.connection === 'returns') {
      this.log.push('new session');
      this.down = false;
    } else {
      throw new Error(`unknown step ${JSON.stringify(step)}`);
    }
  }

  /**
   * Hands queued events to the engine, one at a time, and lets its due timers run, until nothing
   * is left. A person who cut in gets their reply once the engine has reacted to the cut-off.
   */
  flush(): void {
    for (;;) {
      while (this.queue.length > 0) this.deliver(this.queue.shift()!);
      if (this.tick()) continue;
      if (!this.personTurnPending) return;
      this.personTurnPending = false;
      if (this.active !== null) { this.log.push(`(no reply to the person: ${this.active} running)`); return; }
      this.startPersonTurn();
    }
  }

  private startPersonTurn(): void {
    const id = this.start();
    this.log.push(`vad ${id}`);
    this.queue.push({ type: 'input_audio_buffer.speech_stopped' });
    this.queue.push({ type: 'response.created', response: { id } });
  }

  private static label(instructions: unknown): string {
    if (typeof instructions !== 'string' || instructions === '') return 'create';
    const split = instructions.indexOf('\n\n');
    if (instructions.startsWith(VERBATIM_PREFIX) && split >= 0) return `create:read:${instructions.slice(split + 2)}`;
    return `create:${instructions}`;
  }

  private start(): string {
    this.count += 1;
    const id = `r${this.count}`;
    this.active = id;
    this.currentCalls = [];
    return id;
  }

  private done(id: string, status: string): RealtimeEvent {
    return { type: 'response.done', response: {
      id, status, output: this.currentCalls.map((call_id) => ({ type: 'function_call', call_id })),
    } };
  }
}
