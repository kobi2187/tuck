// Running `tuck`: where it is, what it is run on, and its JSON.
import { execFile } from 'node:child_process';
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import * as vscode from 'vscode';

const windows = process.platform === 'win32';

/** The compiler: the setting, the open folder's own build, or the one on PATH. */
export function tuckExe(): string {
  const set = vscode.workspace.getConfiguration('tuck').get<string>('path');
  if (set) return set;
  for (const f of vscode.workspace.workspaceFolders ?? []) {
    const own = path.join(f.uri.fsPath, windows ? 'tuck.exe' : 'tuck');
    // A Tuck checkout, not any folder with a program of that name in it.
    if (vscode.workspace.isTrusted && fs.existsSync(own) && fs.existsSync(path.join(f.uri.fsPath, 'tuck.nim'))) return own;
  }
  return onPath('tuck') ?? 'tuck';
}

export function onPath(name: string): string | undefined {
  for (const dir of (process.env.PATH ?? '').split(path.delimiter)) {
    const at = path.join(dir, windows ? `${name}.exe` : name);
    if (dir && fs.existsSync(at)) return at;
  }
  return undefined;
}

/** The folder `tuck` was built in, which holds `std/`, `boards/` and `tools/`. */
export function tuckHome(): string {
  const exe = tuckExe();
  return path.isAbsolute(exe) ? path.dirname(fs.realpathSync(exe)) : '';
}

export function serverExe(): string | undefined {
  const set = vscode.workspace.getConfiguration('tuck').get<string>('serverPath');
  if (set) return set;
  const name = windows ? 'tuck-lsp.exe' : 'tuck-lsp';
  const beside = path.join(tuckHome(), name);
  return tuckHome() && fs.existsSync(beside) ? beside : onPath('tuck-lsp');
}

export interface Ran { code: number; stdout: string; stderr: string }

export function run(exe: string, args: string[], cwd?: string, env?: NodeJS.ProcessEnv): Promise<Ran> {
  return new Promise(done => {
    execFile(exe, args, { cwd, env: { ...process.env, ...env }, maxBuffer: 64 << 20 }, (err, stdout, stderr) => {
      const code = !err ? 0 : typeof err.code === 'number' ? err.code : -1;
      done({ code, stdout, stderr: code === -1 && !stderr ? String(err?.message) : stderr });
    });
  });
}

export const tuck = (args: string[], cwd?: string) => run(tuckExe(), args, cwd);

/** A report as data; undefined when the program does not check (it is marked). */
export async function report<T>(verb: string, file: string, ...args: string[]): Promise<T | undefined> {
  const r = await tuck([verb, file, ...args, ...(verb === 'iface' ? ['--json'] : ['--format:json'])], path.dirname(file));
  try {
    const j = JSON.parse(r.stdout);
    return verb !== 'ch' && j.ok === false ? undefined : j;
  } catch {
    return undefined;
  }
}

/** The Tuck file commands are about, saved first: `tuck` reads the disk. */
export async function currentFile(): Promise<string | undefined> {
  const doc = vscode.window.activeTextEditor?.document;
  const any = doc?.languageId === 'tuck' ? doc
    : vscode.window.visibleTextEditors.find(e => e.document.languageId === 'tuck')?.document;
  if (!any || any.uri.scheme !== 'file') {
    vscode.window.showInformationMessage('Open a Tuck file first.');
    return undefined;
  }
  if (any.isDirty) await any.save();
  return any.uri.fsPath;
}

export async function open(at: { path: string; line: number; col?: number }, beside = false): Promise<void> {
  const pos = new vscode.Position(Math.max(at.line - 1, 0), Math.max((at.col ?? 1) - 1, 0));
  await vscode.window.showTextDocument(vscode.Uri.file(at.path), {
    selection: new vscode.Range(pos, pos), viewColumn: beside ? vscode.ViewColumn.One : undefined,
  });
}

/** Say why a command did not work, with the whole text one click away. */
let log: vscode.OutputChannel | undefined;
export async function failed(what: string, r: Ran): Promise<void> {
  const text = (r.stderr || r.stdout).trim();
  log ??= vscode.window.createOutputChannel('Tuck');
  log.appendLine(`${what}\n${text}\n`);
  const chosen = await vscode.window.showErrorMessage(`${what} ${text.split('\n')[0] ?? ''}`, 'Show Details');
  if (chosen) log.show();
}

/** A folder of its own per source file: `tuck` builds beside the source otherwise. */
export function buildDir(file: string): string {
  const dir = path.join(os.tmpdir(), 'tuck-vscode', file.replace(/[^A-Za-z0-9]+/g, '_'));
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

/** Run a program in a terminal of its own, with no shell to quote for. */
export function terminal(name: string, exe: string, args: string[], cwd?: string, env?: Record<string, string>): vscode.Terminal {
  // `sh` keeps the last lines on screen: a terminal closes with its program.
  const t = windows
    ? vscode.window.createTerminal({ name, shellPath: exe, shellArgs: args, cwd, env })
    : vscode.window.createTerminal({
        name, cwd, env, shellPath: '/bin/sh',
        shellArgs: ['-c', '"$0" "$@"; code=$?; printf "\\n[exit %s] Press Enter to close" "$code"; read -r _; exit 0', exe, ...args],
      });
  t.show(true);
  return t;
}
