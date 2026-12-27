// Between VS Code and lldb-dap: the debugger sees the C that a Tuck program was
// built through; this shows the Tuck. Names lose their mangling, lists, text and
// variants read as Tuck writes them, and the runtime's own frames are left out,
// both of the stack and of stepping. No VS Code here, so it is tested on its own.

export interface Message {
  seq: number; type: 'request' | 'response' | 'event';
  command?: string; event?: string; request_seq?: number; success?: boolean; message?: string;
  arguments?: any; body?: any;
}
export interface Variable { name: string; value: string; type?: string; variablesReference: number; evaluateName?: string }
interface Frame { id: number; name: string; line: number; source?: { path?: string } }
/** The value names of each enum the program was built with: `Mode` -> Off, On. */
export type Enums = Map<string, Map<number, string>>;

const MARK = '\u02D1';   // what the compiler joins a name's parts with
const decode = (s: string) => s.replace(/XCBX91/g, MARK);

/** `tuckXCBX91vXCBX91total__1` and `n_p0` as written; undefined for one of the compiler's own. */
export function plainName(raw: string): string | undefined {
  const s = decode(raw);
  if (s.startsWith(`tuck${MARK}`)) return s.slice(s.lastIndexOf(MARK) + 1).replace(/__\d+$/, '');
  return /^([A-Za-z]\w*?)_p\d+$/.exec(s)?.[1];
}

/** `two::tuckXCBX91fnXCBX91twice_(int)` is `twice`. */
export function plainFrame(raw: string): string {
  const s = decode(raw);
  const m = new RegExp(`(?:tuck|Tuck\\w*?)${MARK}(?:\\w+${MARK})*(\\w+?)(?:_E?)?(?:\\(|$|_E)`).exec(s);
  return m ? m[1] : s.replace(/^\w+::/, '').replace(/_?\(.*$/, '');
}

const PRIMITIVES: Record<string, string> = {
  NI: 'int', NF: 'float', NI8: 'i8', NI16: 'i16', NI32: 'i32', NI64: 'i64', NF32: 'f32', NF64: 'f64',
  NU: 'uint', NU8: 'u8', NU16: 'u16', NU32: 'u32', NU64: 'u64', NIM_BOOL: 'bool', NIM_CHAR: 'char',
};
export function plainType(raw: string): string {
  const t = decode(raw).replace(/\s*\*$/, '');
  if (t === 'NimStringDesc') return 'str';
  if (t.startsWith('tySequence_')) return 'Seq';
  if (t.startsWith('tyObject_TuckResult_')) return 'result';
  const m = /^ty(?:Object|Enum|Tuple|Array)_(.+?)_{2,}\w+$/.exec(t);
  return m ? m[1].slice(m[1].lastIndexOf(MARK) + 1) : PRIMITIVES[t] ?? t;
}

/** The enums in an emitted Nim file: `tuck·type·Mode* = enum Off, On`. */
export function enumsIn(nim: string, into: Enums = new Map()): Enums {
  for (const m of nim.matchAll(/^\s*(?:type\s+)?(\S+?)\*?\s*=\s*enum\s+(.+)$/gm)) {
    const values = new Map<number, string>();
    let next = 0;
    for (const part of m[2].split(',')) {
      const [name, given] = part.split('=').map(s => s.trim());
      if (given !== undefined && Number.isInteger(Number(given))) next = Number(given);
      values.set(next++, name.slice(name.lastIndexOf(MARK) + 1).replace(/`/g, ''));
    }
    into.set(m[1].slice(m[1].lastIndexOf(MARK) + 1), values);
  }
  return into;
}

const ESCAPES: Record<string, number> = { '0': 0, a: 7, b: 8, t: 9, n: 10, v: 11, f: 12, r: 13, e: 27 };
/** A byte, which lldb prints as a character: `'\x01'`, `'\t'`, `'A'`. */
export function byteOf(value: string): number {
  const m = /'(?:\\x([0-9a-fA-F]{1,2})|\\(.)|([^]))'/.exec(value);
  if (!m) return Number.parseInt(value, 10);
  if (m[1]) return Number.parseInt(m[1], 16);
  return m[2] !== undefined ? ESCAPES[m[2]] ?? m[2].charCodeAt(0) : m[3].charCodeAt(0);
}

const isBoxed = (type: string) => /^(tySequence_|NimStringDesc)/.test(type);
/** A loop's name and a large parameter are pointers in C, to what Tuck names. */
const isReference = (type: string) => /\*$/.test(type) && (!isBoxed(type) || /\*\s*\*$/.test(type));

/** A Tuck expression in the debugger's C++, over `names` as the frame has them. */
export function toC(expression: string, names: Map<string, Variable>): string {
  return expression.replace(/"(?:[^"\\]|\\.)*"|(?<![\w.])([A-Za-z_]\w*)(\.len\b(?!\s*\{)|\s*\[)?/g, (all, name: string | undefined, after: string | undefined) => {
    if (name === undefined) return all;
    if (name === 'and') return `&&${after ?? ''}`;
    if (name === 'or') return `||${after ?? ''}`;
    if (name === 'not') return `!${after ?? ''}`;
    const v = names.get(name);
    if (!v) return all;
    const type = v.type ?? '', boxed = isBoxed(type);
    const own = isReference(type) ? `(*${v.evaluateName ?? v.name})` : v.evaluateName ?? v.name;
    if (after === '.len') return boxed ? `(${own} ? ${own}->Sup.len : 0)` : own + after;
    if (after) return boxed ? `${own}->data[` : `${own}[`;
    return own;
  });
}

const isTuck = (f: Frame) => f.source?.path?.endsWith('.tuck') ?? false;
const VIRTUAL = 1 << 30;     // references this module gives out, above lldb's
const SHOWN = 1000;          // elements of one list

export interface Hooks {
  toClient(m: Message): void;
  toAdapter(m: Message): void;
  enums(): Enums;
  /** What the last `--pause-on` or `--assert` stop was about. */
  lastStop(): string | undefined;
}

export class TuckDap {
  private seq = 1;
  private waiting = new Map<number, (m: Message) => void>();
  private stops: ((m: Message) => void)[] = [];
  private frameOf = new Map<number, number>();        // a scope's reference -> its frame
  private locals = new Set<number>();
  private raw = new Map<number, Map<string, string>>(); // a reference -> shown name -> the debugger's
  private lazy = new Map<number, () => Promise<Variable[]>>();
  private nextLazy = VIRTUAL;
  private step = '';                                   // the step under way
  private ended = false;                               // stopped where the program can only end

  constructor(private hooks: Hooks) {}

  // --- from VS Code ---

  async fromClient(m: Message): Promise<void> {
    if (m.type !== 'request') return this.hooks.toAdapter(m);
    try {
      const answer = await this.asked(m);
      if (answer) this.reply(m, answer);
    } catch (e) {
      this.reply(m, undefined, e instanceof Error ? e.message : String(e));
    }
  }

  private asked(m: Message): Promise<object | undefined> | undefined {
    const a = m.arguments ?? {};
    switch (m.command) {
      case 'initialize': return this.initialize(a);
      case 'stackTrace': return this.stackTrace(a);
      case 'scopes': return this.scopes(a.frameId);
      case 'variables': return this.variables(a);
      case 'evaluate': return this.evaluate(a);
      case 'setVariable': return this.setVariable(a);
      case 'next': case 'stepIn': case 'stepOut':
        this.forget();
        this.step = m.command;
        // After a failed check the program only ends: a step lets it.
        if (this.ended) m = { ...m, command: 'continue', arguments: { threadId: a.threadId } };
        return this.ask(m.command!, m.arguments).then(b => b ?? {});
      case 'continue':
        this.forget();
        this.step = '';
        return this.ask('continue', a).then(b => b ?? {});
      default:                     // as it is, under a number of ours
        return this.ask(m.command!, m.arguments).then(b => b ?? {});
    }
  }

  private reply(to: Message, body: object | undefined, error?: string): void {
    this.hooks.toClient({ seq: this.seq++, type: 'response', request_seq: to.seq, command: to.command,
      success: error === undefined, message: error, body: body ?? (error ? { error: { id: 1, format: error.replace(/[{}]/g, '') } } : {}) });
  }

  /** A request of this module's own. */
  private ask(command: string, args?: object): Promise<any> {
    const seq = this.seq++;
    return new Promise((done, fail) => {
      this.waiting.set(seq, m => m.success ? done(m.body) : fail(new Error(m.body?.error?.format ?? m.message ?? `${command} failed`)));
      this.hooks.toAdapter({ seq, type: 'request', command, arguments: args });
    });
  }

  // --- from the debugger ---

  fromAdapter(m: Message): void {
    if (m.type === 'response') {
      const done = this.waiting.get(m.request_seq!);
      this.waiting.delete(m.request_seq!);
      done?.(m);
    } else if (m.type === 'event' && m.event === 'stopped') {
      const hidden = this.stops.shift();
      if (hidden) hidden(m); else void this.stopped(m).catch(() => this.hooks.toClient(m));
    } else if (m.type === 'event' && m.event === 'continued' && this.stops.length) {
      return;                      // a step nobody asked for by name
    } else this.hooks.toClient({ ...m, seq: this.seq++ });
  }

  /** The debugger is gone: nothing asked of it will be answered. */
  closed(): void {
    for (const f of this.waiting.values()) f({ seq: 0, type: 'response', success: false, message: 'The debugger ended.' });
    this.waiting.clear();
  }

  private forget(): void {
    for (const m of [this.frameOf, this.raw, this.lazy]) m.clear();
    this.locals.clear();
  }

  private async frames(threadId: number, levels: number): Promise<Frame[]> {
    return (await this.ask('stackTrace', { threadId, startFrame: 0, levels })).stackFrames;
  }

  private stepHidden(command: string, threadId: number): Promise<Message> {
    const stop = new Promise<Message>(done => this.stops.push(done));
    return this.ask(command, { threadId }).then(() => stop);
  }

  /** A stop, said once the program stands in Tuck code. */
  private async stopped(m: Message): Promise<void> {
    const threadId = m.body.threadId as number, asked = this.step;
    this.step = '';
    this.ended = false;
    let frames = await this.frames(threadId, 60);
    const first = frames.findIndex(isTuck);
    if (m.body.reason === 'exception' && first > 0) {
      if (!frames.slice(0, first).some(f => /\btuck_probe\b|tuck_probe/.test(f.name))) {
        // A failed run-time check, or a crash in the runtime: shown at the Tuck line.
        this.ended = frames.slice(0, first).some(f => /tuck_stop_now/.test(f.name));
        return this.say(m, this.ended ? { description: 'Stopped by a run-time check', text: 'The message is in the Debug Console.' } : {});
      }
      frames = await this.leaveRuntime(threadId, frames);
      return this.say(m, { reason: 'data breakpoint', description: this.hooks.lastStop() ?? 'A tracked value', text: undefined });
    }
    if (asked && m.body.reason === 'step') {
      if (first < 0) { await this.ask('continue', { threadId }); return; }   // main returned
      const from = frames[first];
      for (let i = 0; i < 40 && !isTuck(frames[0]); i++) {
        frames = await this.leaveRuntime(threadId, frames);
        // A step into a line that called the runtime first goes on into the rest of it.
        const same = isTuck(frames[0]) && frames[0].line === from.line && frames[0].name === from.name;
        if (asked !== 'stepIn' || !same) break;
        await this.stepHidden('stepIn', threadId);
        frames = await this.frames(threadId, 60);
        if (!frames.some(isTuck)) { await this.ask('continue', { threadId }); return; }
      }
    }
    this.say(m, {});
  }

  private async leaveRuntime(threadId: number, frames: Frame[]): Promise<Frame[]> {
    for (let i = 0; i < 40 && !isTuck(frames[0]) && frames.some(isTuck); i++) {
      await this.stepHidden('stepOut', threadId);
      frames = await this.frames(threadId, 60);
    }
    return frames;
  }

  private say(m: Message, more: object): void {
    this.hooks.toClient({ ...m, seq: this.seq++, body: { ...m.body, ...more } });
  }

  // --- what is shown ---

  private async initialize(a: object): Promise<object> {
    // A condition would be read as C: "Pause When..." takes one in Tuck.
    return { ...await this.ask('initialize', a), supportsConditionalBreakpoints: false, supportsLogPoints: false,
      supportsFunctionBreakpoints: false, supportsCompletionsRequest: false, supportsDisassembleRequest: false,
      supportsDataBreakpoints: false, supportsSteppingGranularity: false, supportsGotoTargetsRequest: false,
      supportsStepInTargetsRequest: false, supportsReadMemoryRequest: false, supportsWriteMemoryRequest: false,
      supportsSetExpression: false, supportsDelayedStackTraceLoading: false, exceptionBreakpointFilters: [] };
  }

  private async stackTrace(a: { threadId: number }): Promise<object> {
    const all = await this.frames(a.threadId, 1000);
    const own = all.filter(isTuck).map(f => ({ ...f, name: plainFrame(f.name), column: 0 }));
    const stackFrames = own.length ? own : all;
    return { stackFrames, totalFrames: stackFrames.length };
  }

  private async scopes(frameId: number): Promise<object> {
    const got = (await this.ask('scopes', { frameId })).scopes as { name: string; variablesReference: number }[];
    const scopes = got.filter(s => s.name === 'Locals');
    for (const s of scopes) {
      this.frameOf.set(s.variablesReference, frameId);
      this.locals.add(s.variablesReference);
    }
    return { scopes: scopes.map(s => ({ ...s, name: 'Variables' })) };
  }

  private children(variablesReference: number): Promise<Variable[]> {
    return this.ask('variables', { variablesReference }).then(b => b.variables);
  }

  private async variables(a: { variablesReference: number }): Promise<object> {
    const ref = a.variablesReference;
    const lazy = this.lazy.get(ref);
    if (lazy) return { variables: await lazy() };
    const raw = await this.children(ref);
    const frame = this.frameOf.get(ref) ?? 0;
    const own = this.locals.has(ref) ? raw.filter(v => plainName(v.name)) : raw;
    const variables = await Promise.all(own.map(v => this.present(v, frame)));
    this.raw.set(ref, new Map(variables.map((v, i) => [v.name, own[i].name])));
    return { variables };
  }

  private give(children: () => Promise<Variable[]>): number {
    this.lazy.set(this.nextLazy, children);
    return this.nextLazy++;
  }

  /** One value as Tuck writes it; `depth` bounds what is looked into for that. */
  private async present(v: Variable, frame: number, depth = 0): Promise<Variable> {
    const type = v.type ?? '', name = plainName(v.name) ?? v.name;
    const as = (value: string, variablesReference = 0): Variable =>
      ({ ...v, name, value, variablesReference, type: plainType(type), evaluateName: undefined });
    const nil = /\*$/.test(type) && /^0x0*$/.test(v.value);
    if (isReference(type) && !nil && v.variablesReference && !type.startsWith('tyObject_')) {
      const [to] = await this.children(v.variablesReference);
      if (to?.name.startsWith('*')) return { ...await this.present({ ...to, evaluateName: `(*${v.evaluateName ?? v.name})` }, frame, depth), name };
    }
    if (type.startsWith('NimStringDesc')) {
      if (nil) return as('""');
      const data = (await this.children(v.variablesReference)).find(c => c.name === 'data');
      return as(data?.value.startsWith('"') ? data.value : '""');
    }
    if (type.startsWith('tySequence_')) return nil ? as('[]') : this.list(v, frame, depth, as);
    if (type.startsWith('tyEnum_')) return as(this.hooks.enums().get(plainType(type))?.get(byteOf(v.value)) ?? String(byteOf(v.value)));
    if (type === 'NU8' || type === 'NI8') { const n = byteOf(v.value); return as(String(type === 'NI8' && n > 127 ? n - 256 : n)); }
    if (/^tyObject_|^tyTuple_/.test(type) && v.variablesReference && !nil) return this.record(v, frame, depth, as);
    if (/\[\d+\]$|^tyArray_/.test(type) && v.variablesReference) {
      const items = () => this.children(v.variablesReference).then(cs => Promise.all(cs.map(c => this.present(c, frame, depth + 1))));
      return as(depth > 2 ? '[\u2026]' : this.listText(await items()), this.give(items));
    }
    return { ...v, name, type: plainType(type) };
  }

  private listText(items: Variable[], n = items.length): string {
    const some = items.slice(0, 12).map(i => i.value).join(', ');
    return some.length > 120 ? `${n} items` : `[${some}${n > 12 ? `, \u2026 ${n} items` : ''}]`;
  }

  private async list(v: Variable, frame: number, depth: number, as: (t: string, ref?: number) => Variable): Promise<Variable> {
    const [head, data] = await this.children(v.variablesReference);
    const n = Number((await this.children(head.variablesReference)).find(c => c.name === 'len')?.value ?? 0);
    if (!n) return as('[]');
    const element = (data.type ?? '').replace(/\s*\[\]$/, '');
    const items = async (count: number) => {
      const got = await this.ask('evaluate', { frameId: frame, context: 'watch',
        expression: `*(${element} (*)[${count}])(${v.evaluateName ?? v.name})->data` });
      return Promise.all((await this.children(got.variablesReference)).map(c => this.present(c, frame, depth + 1)));
    };
    const text = depth > 2 ? `${n} items` : await items(Math.min(n, 12)).then(xs => this.listText(xs, n), () => `${n} items`);
    return as(text, this.give(() => items(Math.min(n, SHOWN))));
  }

  private async record(v: Variable, frame: number, depth: number, as: (t: string, ref?: number) => Variable): Promise<Variable> {
    let fields = await this.children(v.variablesReference);
    const field = (name: string) => fields.find(f => f.name === name);
    if (/^tyObject_TuckResult_/.test(v.type!)) {
      const status = byteOf(field('status')?.value ?? '0');
      if (status === 1) return as(`err ${field('err')?.value}`);
      if (status === 2) return as('absent');
      const value = await this.present(field('value')!, frame, depth);
      return { ...value, name: as('').name };
    }
    let state = '';
    const kind = field('kind');
    if (kind?.type?.startsWith('tyEnum_')) {
      state = (await this.present(kind, frame)).value;
      fields = await this.fieldsOfState(fields, state);
    }
    const shown = (d: number) => Promise.all(fields.map(f => this.present(f, frame, d)));
    if (state && !fields.length) return as(state);
    const text = depth > 2 ? '\u2026' : (await shown(depth + 1)).map(f => `${f.name}: ${f.value}`).join(', ');
    return as(`${state && `${state} `}{${text.length > 160 ? '\u2026' : text}}`, this.give(() => shown(1)));
  }

  /** A variant's fields: those of the state it is in, found under C's unions. */
  private async fieldsOfState(fields: Variable[], state: string): Promise<Variable[]> {
    let level = fields.filter(f => f.name !== 'kind');
    for (let i = 0; i < 4; i++) {
      const own = level.find(f => decode(f.name).toLowerCase().replace(/_+$/, '').endsWith(`variant${MARK}${state.toLowerCase()}`)
        || decode(f.name).toLowerCase() === `tuckvariant${state.toLowerCase()}`);
      if (own) return own.variablesReference ? this.children(own.variablesReference) : [];
      level = (await Promise.all(level.filter(f => f.variablesReference).map(f => this.children(f.variablesReference)))).flat();
    }
    return [];
  }

  private async namesIn(frameId: number): Promise<Map<string, Variable>> {
    const { scopes } = await this.scopes(frameId) as { scopes: { variablesReference: number }[] };
    const names = new Map<string, Variable>();
    for (const s of scopes) for (const v of await this.children(s.variablesReference)) {
      const name = plainName(v.name);
      if (name) names.set(name, v);
    }
    return names;
  }

  private async evaluate(a: { expression: string; frameId?: number; context?: string }): Promise<object> {
    if (a.frameId === undefined || a.expression.startsWith('`')) return this.ask('evaluate', a);
    const names = await this.namesIn(a.frameId);
    const asked = a.expression.trim();
    // A field's name alone, or a word of the language, is no variable here.
    if (a.context === 'hover' && !names.has(/^\w+/.exec(asked)?.[0] ?? '')) throw new Error('not a variable here');
    const expression = toC(asked, names);
    let r;
    try {
      r = await this.ask('evaluate', { ...a, expression, context: 'watch' });
    } catch {
      throw new Error(`\`${asked}\` cannot be read here`);
    }
    const v = await this.present({ name: asked, value: r.result, type: r.type, variablesReference: r.variablesReference ?? 0, evaluateName: `(${expression})` }, a.frameId);
    return { result: v.value, type: v.type, variablesReference: v.variablesReference };
  }

  private async setVariable(a: { variablesReference: number; name: string }): Promise<object> {
    if (this.lazy.has(a.variablesReference)) throw new Error('only a whole number, a float or a bool of its own can be set');
    return this.ask('setVariable', { ...a, name: this.raw.get(a.variablesReference)?.get(a.name) ?? a.name });
  }
}

/** DAP's framing: `Content-Length: N`, a blank line, N bytes of JSON. */
export class Framed {
  private got = Buffer.alloc(0);
  constructor(private on: (m: Message) => void) {}
  push(chunk: Buffer): void {
    this.got = Buffer.concat([this.got, chunk]);
    for (;;) {
      const end = this.got.indexOf('\r\n\r\n');
      if (end < 0) return;
      const n = Number(/Content-Length: *(\d+)/i.exec(this.got.toString('latin1', 0, end))?.[1] ?? 0);
      if (this.got.length < end + 4 + n) return;
      const text = this.got.toString('utf8', end + 4, end + 4 + n);
      this.got = this.got.subarray(end + 4 + n);
      this.on(JSON.parse(text) as Message);
    }
  }
  static write(m: Message): string {
    const text = JSON.stringify(m);
    return `Content-Length: ${Buffer.byteLength(text)}\r\n\r\n${text}`;
  }
}
