// Debugging: a `--debug` build under lldb-dap, seen through `TuckDap`, and the
// values being tracked with every change they went through.
import { spawn, type ChildProcess } from 'node:child_process';
import * as fs from 'node:fs';
import * as path from 'node:path';
import * as vscode from 'vscode';
import { build } from './commands';
import { enumsIn, Framed, TuckDap, type Enums, type Message } from './dap';
import { buildDir, currentFile, onPath } from './tuck';
import type { Tree } from './ui';
import { changesOf, flagOf, labelOf, nameAt, ownerAt, stopText, watchNodes, type Change, type Watch } from './watches';

const KEY = 'tuck.watches';

/** lldb-dap: the setting, or the newest on PATH (Debian adds the version to its name). */
function debuggerExe(): string | undefined {
  const set = vscode.workspace.getConfiguration('tuck').get<string>('debuggerPath');
  if (set) return set;
  for (const name of ['lldb-dap', ...Array.from({ length: 13 }, (_, i) => `lldb-dap-${30 - i}`), 'lldb-vscode']) {
    const at = onPath(name);
    if (at) return at;
  }
  const xcode = ['/Applications/Xcode.app/Contents/Developer/usr/bin/lldb-dap', '/Library/Developer/CommandLineTools/usr/bin/lldb-dap'];
  return process.platform === 'darwin' ? xcode.find(f => fs.existsSync(f)) : undefined;
}

/** The debugger as a process, with `TuckDap` between it and VS Code. */
class Adapter implements vscode.DebugAdapter {
  private out = new vscode.EventEmitter<vscode.DebugProtocolMessage>();
  readonly onDidSendMessage = this.out.event;
  private child: ChildProcess;
  private dap: TuckDap;
  private gone = false;

  constructor(exe: string, dir: string, lastStop: () => string | undefined) {
    let enums: Enums | undefined;
    // Ubuntu sets DEBUGINFOD_URLS for everyone, and lldb then fetches the C
    // library's symbols before the program starts: up to 40 s, for no Tuck line.
    const { DEBUGINFOD_URLS: _, ...env } = process.env;
    this.child = spawn(exe, [], { stdio: ['pipe', 'pipe', 'ignore'], env });
    this.dap = new TuckDap({
      toClient: m => this.out.fire(m as vscode.DebugProtocolMessage),
      toAdapter: m => { if (!this.gone) this.child.stdin!.write(Framed.write(m)); },
      enums: () => enums ??= fs.readdirSync(dir).filter(f => f.endsWith('.nim'))
        .reduce((all, f) => enumsIn(fs.readFileSync(path.join(dir, f), 'utf8'), all), new Map() as Enums),
      lastStop,
    });
    const framed = new Framed(m => this.dap.fromAdapter(m));
    this.child.stdout!.on('data', (b: Buffer) => framed.push(b));
    this.child.stdin!.on('error', () => undefined);
    this.child.on('error', e => this.end(`${exe} did not start: ${e.message}`));
    this.child.on('exit', () => this.end());
  }
  private end(why?: string): void {
    if (this.gone) return;
    this.gone = true;
    if (why) void vscode.window.showErrorMessage(`Tuck: ${why}`);
    this.dap.closed();
    this.out.fire({ type: 'event', event: 'terminated', seq: 0 } as vscode.DebugProtocolMessage);
  }
  handleMessage(m: vscode.DebugProtocolMessage): void { void this.dap.fromClient(m as Message); }
  dispose(): void { this.gone = true; this.child.kill(); this.dap.closed(); this.out.dispose(); }
}

interface Launch extends vscode.DebugConfiguration {
  program?: string; args?: string[]; cwd?: string; env?: Record<string, string>; console?: string;
  tuckBuild?: string; tuckLog?: string;    // filled in here
}

export function debug(context: vscode.ExtensionContext, tree: Tree): void {
  let watches = context.workspaceState.get<Watch[]>(KEY, []);
  let changes: Change[] = [];
  const show = () => tree.show(watchNodes(watches, changes), changes.length ? `${changes.length} changes` : undefined);
  const keep = async (all: Watch[]) => {
    watches = all;
    await context.workspaceState.update(KEY, all);
    show();
    // Not waited for: the command is done whether or not this is answered.
    if (vscode.debug.activeDebugSession?.type === 'tuck') {
      void vscode.window.showInformationMessage('This takes effect when the program is built again.', 'Restart Now')
        .then(again => again && vscode.commands.executeCommand('workbench.action.debug.restart'));
    }
  };
  const add = (w: Watch) => watches.some(x => flagOf(x) === flagOf(w)) ? Promise.resolve()
    : keep([...watches.filter(x => labelOf(x) !== labelOf(w)), w]);

  /** The variable at the cursor and the code it belongs to. */
  function atCursor(): { owner: string; name?: string } | undefined {
    const e = vscode.window.activeTextEditor;
    if (e?.document.languageId !== 'tuck') return undefined;
    const at = e.selection.active, lines = e.document.getText().split(/\r?\n/);
    const owner = ownerAt(lines, at.line);
    if (!owner) void vscode.window.showInformationMessage('Put the cursor on a variable inside a fn, a task or an actor.');
    return owner ? { owner, name: nameAt(lines[at.line], at.character) } : undefined;
  }
  const track = (kind: 'track' | 'pause-on') => async () => {
    const at = atCursor();
    if (!at) return;
    const what = at.name ?? await vscode.window.showInputBox({ title: `Variable of ${at.owner}` });
    if (!what) return;
    await add({ kind, owner: at.owner, what });
    await vscode.commands.executeCommand('tuck.tracked.focus', { preserveFocus: true });
  };
  async function pauseWhen(): Promise<void> {
    const at = atCursor();
    if (!at) return;
    const what = await vscode.window.showInputBox({ title: `Pause in ${at.owner} where this stops being true`,
      prompt: 'A Tuck condition over its variables. It is asked after each change of one.', placeHolder: 'low <= high' });
    if (what?.trim()) await add({ kind: 'assert', owner: at.owner, what: what.trim() });
  }

  // The record of the running program, read as it grows.
  let log = '';
  const read = () => {
    let text = '';
    for (const f of [`${log}.1`, log]) if (log && fs.existsSync(f)) text += fs.readFileSync(f, 'utf8');
    changes = changesOf(text);
  };
  let size = -1;
  const poll = () => {
    const now = log && fs.existsSync(log) ? fs.statSync(log).size : 0;
    if (now === size) return;
    size = now;
    read();
    show();
  };
  let timer: NodeJS.Timeout | undefined;

  const provider: vscode.DebugConfigurationProvider = {
    provideDebugConfigurations: () => [{ type: 'tuck', request: 'launch', name: 'Debug Tuck Program', program: '${file}' }],
    resolveDebugConfiguration: (_f, c) => c.type ? c : { type: 'tuck', request: 'launch', name: 'Debug Tuck Program', program: '${file}' },
    async resolveDebugConfigurationWithSubstitutedVariables(_f, c: Launch) {
      const exe = debuggerExe();
      if (!exe) {
        void vscode.window.showErrorMessage('Tuck: debugging needs LLVM\'s lldb-dap (LLVM 18 or later), which is not on PATH. Install it, or set tuck.debuggerPath.');
        return undefined;
      }
      const file = c.program?.endsWith('.tuck') ? c.program : await currentFile();
      if (!file) return undefined;
      await vscode.workspace.saveAll(false);
      const dir = path.join(buildDir(file), 'debug');
      fs.mkdirSync(dir, { recursive: true });
      const flags = watches.length ? watches.map(flagOf) : ['--debug'];
      const program = await build(file, dir, '--nim', ...flags);
      if (!program) return undefined;
      const record = path.join(dir, 'changes.jsonl');
      for (const f of [record, `${record}.1`]) fs.rmSync(f, { force: true });
      const env = { ...c.env, TUCK_TRACK_LOG: record, TUCK_DEBUGGER: '1' };
      return { ...c, program, tuckBuild: dir, tuckLog: record, cwd: c.cwd ?? path.dirname(file), args: c.args ?? [],
        env: Object.entries(env).map(([k, v]) => `${k}=${v}`), runInTerminal: c.console === 'integratedTerminal' };
    },
  };

  context.subscriptions.push(
    vscode.debug.registerDebugConfigurationProvider('tuck', provider),
    vscode.debug.registerDebugAdapterDescriptorFactory('tuck', {
      createDebugAdapterDescriptor: s => {
        // Here, not as the session starts: the first stop can come before VS Code says that it did.
        log = s.configuration.tuckLog as string;
        size = -1;
        return new vscode.DebugAdapterInlineImplementation(
          new Adapter(debuggerExe()!, s.configuration.tuckBuild as string, () => { read(); show(); return stopText(changes); }));
      },
    }),
    vscode.debug.onDidStartDebugSession(s => {
      if (s.type !== 'tuck') return;
      clearInterval(timer);
      timer = setInterval(poll, 300);
    }),
    vscode.debug.onDidTerminateDebugSession(s => {
      if (s.type !== 'tuck' || s.configuration.tuckLog !== log) return;
      clearInterval(timer);
      poll();
    }),
    { dispose: () => clearInterval(timer) });
  const command = (id: string, f: (...a: never[]) => unknown) => context.subscriptions.push(vscode.commands.registerCommand(id, f));
  command('tuck.debug', async () => {
    const program = await currentFile();
    if (program) await vscode.debug.startDebugging(undefined, { type: 'tuck', request: 'launch', name: path.basename(program), program });
  });
  command('tuck.track', track('track'));
  command('tuck.pauseOnChange', track('pause-on'));
  command('tuck.pauseWhen', pauseWhen);
  command('tuck.untrack', (n?: { data?: string }) => n?.data && keep(watches.filter(w => flagOf(w) !== n.data)));
  command('tuck.untrackAll', () => { changes = []; return keep([]); });
  show();
}
