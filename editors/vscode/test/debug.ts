// `TuckDap` over a real lldb-dap and a real `--debug` build: what a person sees
// at each stop. Skipped where lldb-dap or tuck is missing.
import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import test from 'node:test';
import { enumsIn, Framed, TuckDap, type Enums, type Message, type Variable } from '../src/dap';
import { changesOf, stopText } from '../src/watches';

const tuck = path.resolve('../../tuck');
const exe = ['lldb-dap', 'lldb-dap-20', 'lldb-dap-19', 'lldb-dap-18'].find(n => !spawnSync(n, ['--help']).error);
const skip = !exe ? 'no lldb-dap' : !fs.existsSync(tuck) ? 'tuck is not built' : false;
const source = path.resolve('test/sample/hunt.tuck');
const line = (text: string) => fs.readFileSync(source, 'utf8').split('\n').findIndex(l => l.includes(text)) + 1;

/** One program under the debugger, asked things as VS Code does. */
class Session {
  private seq = 1;
  private answers = new Map<number, (m: Message) => void>();
  private events: Message[] = [];
  private wants: { event: string; done: (m: Message) => void }[] = [];
  output = '';
  private child;
  private dap: TuckDap;

  constructor(dir: string, log: string) {
    const enums: Enums = new Map();
    for (const f of fs.readdirSync(dir).filter(f => f.endsWith('.nim'))) enumsIn(fs.readFileSync(path.join(dir, f), 'utf8'), enums);
    this.child = spawn(exe!, [], { stdio: ['pipe', 'pipe', 'ignore'] });
    this.dap = new TuckDap({
      toClient: m => this.got(m), toAdapter: m => void this.child.stdin.write(Framed.write(m)),
      enums: () => enums, lastStop: () => stopText(changesOf(fs.readFileSync(log, 'utf8'))),
    });
    const framed = new Framed(m => this.dap.fromAdapter(m));
    this.child.stdout.on('data', (b: Buffer) => framed.push(b));
  }
  private got(m: Message): void {
    if (m.type === 'response') return this.answers.get(m.request_seq!)?.(m);
    if (m.event === 'output') this.output += m.body.output;
    const i = this.wants.findIndex(w => w.event === m.event);
    if (i >= 0) this.wants.splice(i, 1)[0].done(m); else this.events.push(m);
  }
  ask(command: string, args: object = {}): Promise<any> {
    const seq = this.seq++;
    return new Promise((done, fail) => {
      this.answers.set(seq, m => m.success ? done(m.body) : fail(new Error(m.message)));
      void this.dap.fromClient({ seq, type: 'request', command, arguments: args });
    });
  }
  event(event: string): Promise<Message> {
    const i = this.events.findIndex(e => e.event === event);
    if (i >= 0) return Promise.resolve(this.events.splice(i, 1)[0]);
    return new Promise((done, fail) => {
      const t = setTimeout(() => fail(new Error(`no ${event}`)), 15000);
      this.wants.push({ event, done: m => { clearTimeout(t); done(m); } });
    });
  }
  async start(program: string, log: string, lines: number[]): Promise<void> {
    await this.ask('initialize', { adapterID: 'tuck', linesStartAt1: true, columnsStartAt1: true, pathFormat: 'path' });
    const launched = this.ask('launch', { program, env: [`TUCK_TRACK_LOG=${log}`] });
    await this.event('initialized');
    await this.ask('setBreakpoints', { source: { path: source }, breakpoints: lines.map(line => ({ line })) });
    await this.ask('configurationDone');
    await launched;
  }
  thread = 0;
  async stop(): Promise<{ why: string; text?: string; at: string[]; frame: number }> {
    const m = await this.event('stopped');
    this.thread = m.body.threadId;
    const { stackFrames } = await this.ask('stackTrace', { threadId: this.thread });
    return { why: m.body.reason, text: m.body.description, frame: stackFrames[0].id,
      at: stackFrames.map((f: { name: string; line: number }) => `${f.name}:${f.line}`) };
  }
  async then(command: string) { await this.ask(command, { threadId: this.thread }); return this.stop(); }
  async locals(frameId: number): Promise<Variable[]> {
    const { scopes } = await this.ask('scopes', { frameId });
    return (await this.ask('variables', { variablesReference: scopes[0].variablesReference })).variables;
  }
  close(): void { this.child.kill(); }
}

async function debug(flags: string[], lines: number[], f: (s: Session) => Promise<void>): Promise<void> {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'tuck-debug-'));
  const log = path.join(dir, 'log');
  execFileSync(tuck, ['b', source, `-o:${dir}`, ...flags], { stdio: 'ignore' });
  const s = new Session(dir, log);
  try { await s.start(path.join(dir, 'hunt'), log, lines); await f(s); } finally { s.close(); fs.rmSync(dir, { recursive: true, force: true }); }
}

test('variables read as Tuck, and so do expressions', { skip }, () => debug(['--debug'], [line('if none5.ok')], async s => {
  const at = await s.stop();
  assert.deepEqual(at.at, [`main:${line('if none5.ok')}`]);
  const vs = await s.locals(at.frame);
  const text = Object.fromEntries(vs.map(v => [v.name, v.value]));
  assert.deepEqual(text, { ...text, xs: '[4, 5, 6]', names: '["ann", "bob"]', s: 'Busy {left: 3, who: "ann"}',
    mode: 'On', none5: 'absent', p: '{x: 1, y: 2}', small: '200', n: '17' });
  assert.ok(!vs.some(v => /nimErr|result|^T\d/.test(v.name)), vs.map(v => v.name).join());
  const under = await s.ask('variables', { variablesReference: vs.find(v => v.name === 's')!.variablesReference });
  assert.deepEqual(under.variables.map((v: Variable) => `${v.name}=${v.value}`), ['left=3', 'who="ann"']);
  const ask = async (expression: string, context = 'watch') => (await s.ask('evaluate', { expression, frameId: at.frame, context })).result;
  assert.equal(await ask('xs[1] + p.y'), '7');
  assert.equal(await ask('n > 3 and not (xs.len == 2)'), 'true');
  assert.equal(await ask('names', 'hover'), '["ann", "bob"]');
  await assert.rejects(ask('nothing'), /cannot be read here/);
}));

test('steps stay in Tuck code, and go into a Tuck fn', { skip }, () => debug(['--debug'], [line('p.y =')], async s => {
  await s.stop();
  assert.deepEqual((await s.then('stepIn')).at, [`twice:${line('let d')}`, `main:${line('p.y =')}`]);
  assert.equal((await s.then('stepIn')).at[0], `twice:${line('return d')}`);
  assert.equal((await s.then('stepOut')).at[0], `main:${line('p.y =')}`);
  assert.equal((await s.then('next')).at[0], `main:${line('let small')}`);
}));

test('it pauses as a value changes, and where a condition fails', { skip }, async () => {
  await debug(['--pause-on:look.total'], [], async s => {
    const first = await s.stop();
    assert.equal(first.text, 'look.total changed: 2 \u2192 6');
    assert.equal(first.at[0], `look:${line('total += x')}`);
    assert.equal((await s.locals(first.frame)).find(v => v.name === 'x')?.value, '4');
    assert.equal((await s.ask('evaluate', { expression: 'x + total', frameId: first.frame, context: 'watch' })).result, '10');
    assert.equal((await s.then('continue')).text, 'look.total changed: 6 \u2192 11');
    assert.equal((await s.then('next')).at[0], `look:${line('for x in xs')}`);
  });
  await debug(['--assert:look:total < 11'], [], async s => {
    const at = await s.stop();
    assert.equal(at.text, 'Not true: total < 11');
    assert.equal((await s.locals(at.frame)).find(v => v.name === 'total')?.value, '11');
  });
});

test('a failed run-time check pauses at its Tuck line', { skip }, () => debug(['--debug'], [], async s => {
  const at = await s.stop();
  assert.equal(at.text, 'Stopped by a run-time check');
  assert.deepEqual(at.at, [`main:${line('let bad')}`]);
  await s.ask('next', { threadId: s.thread });
  await s.event('exited');
}));
