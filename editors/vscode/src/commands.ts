// The commands that start something: run, simulate, decode, generate, import.
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import * as vscode from 'vscode';
import { comparePage, hostRuns } from './pages';
import { setting } from './settings';
import { currentFile, failed, onPath, open, run, terminal, tuck, tuckExe, tuckHome } from './tuck';
import { showPage } from './ui';

const busy = <T>(title: string, f: () => Promise<T>) =>
  vscode.window.withProgress({ location: vscode.ProgressLocation.Window, title }, f);

/** A folder of its own per source file: `tuck b` writes beside the source otherwise. */
function buildDir(file: string): string {
  const dir = path.join(os.tmpdir(), 'tuck-vscode', file.replace(/[^A-Za-z0-9]+/g, '_'));
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

async function build(file: string, ...flags: string[]): Promise<string | undefined> {
  const r = await busy('Tuck: building', () => tuck(['b', file, `-o:${buildDir(file)}`, ...flags], path.dirname(file)));
  const built = /^built (.+?) {2}/m.exec(r.stdout)?.[1];
  if (r.code !== 0) { await failed('It did not build.', r); return undefined; }
  if (!built) vscode.window.showInformationMessage('No program was built: the file has no fn main, or its backend is not installed.');
  return built && path.resolve(path.dirname(file), built);
}

async function sim(): Promise<void> {
  const file = await currentFile();
  if (!file) return;
  const boards = path.join(tuckHome(), 'boards');
  if (!fs.existsSync(boards)) return void vscode.window.showErrorMessage(`No boards folder beside ${tuckExe()}.`);
  const items = fs.readdirSync(boards).flatMap(name => {
    const conf = path.join(boards, name, 'board.conf');
    if (!fs.existsSync(conf)) return [];
    const text = fs.readFileSync(conf, 'utf8');
    if (!/^\s*qemu\s*=/m.test(text)) return [];
    return [{ label: name, description: /^#\s*(.+)$/m.exec(text)?.[1] }];
  });
  const got = await vscode.window.showQuickPick(items, { title: 'Board' });
  if (got) terminal(`Sim on ${got.label}`, tuckExe(), ['sim', file, `--board:${got.label}`], tuckHome());
}

async function simHost(): Promise<void> {
  const file = await currentFile();
  if (!file) return;
  const r = await busy('Tuck: running every backend', () => tuck(['sim', file, '--host'], tuckHome()));
  const runs = hostRuns(r.stdout);
  if (!runs.length) return failed('No backend ran it.', r);
  showPage('compare', `Backends: ${path.basename(file)}`, comparePage(runs));
}

interface Crash { findings: { path: string; line: number }[] }

async function decodeCrash(): Promise<void> {
  const elf = await vscode.window.showOpenDialog({ title: 'The program that crashed (ELF)', openLabel: 'Use This Program' });
  if (!elf) return;
  const clip = (await vscode.env.clipboard.readText()).trim();
  const record = await vscode.window.showInputBox({
    title: 'Fault record', prompt: 'The FAULT line from the board\'s log, or the address it stopped at.',
    value: /FAULT|^0x[0-9a-f]+$/i.test(clip) ? clip.split('\n').find(l => /FAULT|^0x/i.test(l)) : '',
  });
  if (!record) return;
  let args = [record.trim()];
  if (!/^(0x)?[0-9a-f]+$/i.test(record.trim())) {
    const log = path.join(os.tmpdir(), `tuck-fault-${process.pid}.txt`);
    fs.writeFileSync(log, record + '\n');
    args = [`--log:${log}`];
  }
  const r = await tuck(['decode-crash', elf[0].fsPath, ...args]);
  if (r.code !== 0) return failed('The record was not decoded.', r);
  const j = JSON.parse((await tuck(['decode-crash', elf[0].fsPath, ...args, '--format:json'])).stdout) as Crash;
  const at = j.findings[0];
  if (at?.line && fs.existsSync(at.path)) await open(at);
  const doc = await vscode.workspace.openTextDocument({ content: r.stdout });
  await vscode.window.showTextDocument(doc, { viewColumn: vscode.ViewColumn.Beside, preserveFocus: true });
}

const TARGETS = [
  { label: 'Nim', flag: '--nim', ext: '.nim', id: 'nim' }, { label: 'Odin', flag: '--odin', ext: '.odin', id: 'odin' },
  { label: 'D', flag: '--dlang', ext: '.d', id: 'd' }, { label: 'C', flag: '--c', ext: '.c', id: 'c' },
];

async function emitted(): Promise<void> {
  const file = await currentFile();
  if (!file) return;
  const now = setting(file, 'backend') ?? 'nim';
  const got = await vscode.window.showQuickPick(TARGETS.map(t => ({ ...t, description: t.id === now ? 'this project\'s' : '' })), { title: 'Emitted code' });
  if (!got) return;
  const dir = path.join(buildDir(file), `emit-${got.id}`);
  fs.mkdirSync(dir, { recursive: true });
  const r = await tuck(['c', file, got.flag, `-o:${dir}`], path.dirname(file));
  // Imported modules are written first; the file itself is the last one named.
  const wrote = [...r.stdout.matchAll(/^wrote (.+)$/gm)].map(m => m[1]).filter(f => f.endsWith(got.ext));
  const own = wrote.filter(f => path.basename(f, got.ext).includes(path.basename(file, '.tuck').replace(/-/g, '_'))).pop() ?? wrote.pop();
  if (r.code !== 0 || !own) return failed('Nothing was emitted.', r);
  await vscode.window.showTextDocument(vscode.Uri.file(path.resolve(path.dirname(file), own)), { viewColumn: vscode.ViewColumn.Beside, preserveFocus: true });
}

async function generate(): Promise<void> {
  const file = await currentFile();
  if (!file) return;
  const dir = path.join(tuckHome(), 'templates');
  const names = fs.existsSync(dir) ? fs.readdirSync(dir).filter(n => n !== 'tuck-extern') : [];
  const picked = await vscode.window.showQuickPick(names, { title: 'Bindings to generate', canPickMany: true });
  if (!picked?.length) return;
  const to = await vscode.window.showOpenDialog({ canSelectFolders: true, canSelectFiles: false, title: 'Folder to write them in', openLabel: 'Write Here' });
  if (!to) return;
  const r = await tuck(['gen', file, `--with:${picked.join(',')}`, `-o:${to[0].fsPath}`], path.dirname(file));
  if (r.code !== 0) return failed('Nothing was generated.', r);
  const wrote = [...r.stdout.matchAll(/^wrote (.+)$/gm)].map(m => m[1]);
  if (wrote[0]) await vscode.window.showTextDocument(vscode.Uri.file(wrote[0]), { viewColumn: vscode.ViewColumn.Beside });
}

async function saveNew(title: string, near: string, name: string): Promise<vscode.Uri | undefined> {
  return vscode.window.showSaveDialog({ title, defaultUri: vscode.Uri.file(path.join(path.dirname(near), name)), filters: { Tuck: ['tuck'] } });
}

async function importHeader(): Promise<void> {
  const h = await vscode.window.showOpenDialog({ title: 'C header', filters: { 'C header': ['h'] }, openLabel: 'Import' });
  if (!h) return;
  const base = path.basename(h[0].fsPath, '.h');
  const lib = await vscode.window.showInputBox({ title: 'Library to link', prompt: `What -l takes, such as sqlite3. Empty for none.`, value: '' });
  if (lib === undefined) return;
  const to = await saveNew('Tuck module to write', h[0].fsPath, `${base.replace(/\W/g, '_')}.tuck`);
  if (!to) return;
  const r = await tuck(['h2tuck', h[0].fsPath, `-o:${to.fsPath}`, ...(lib ? [`--lib:${lib}`] : [])]);
  if (r.code !== 0) return failed('The header was not imported.', r);
  await vscode.window.showTextDocument(to);
}

async function importSvd(): Promise<void> {
  const src = path.join(tuckHome(), 'tools/svd2tuck/src/svd2tuck.nim');
  if (!fs.existsSync(src)) return void vscode.window.showErrorMessage(`svd2tuck is not beside ${tuckExe()}.`);
  const nim = onPath('nim');
  if (!nim) return void vscode.window.showErrorMessage('svd2tuck is built with Nim, which is not on PATH.');
  const svd = await vscode.window.showOpenDialog({ title: 'CMSIS-SVD file', filters: { SVD: ['svd', 'xml'] }, openLabel: 'Import' });
  if (!svd) return;
  const to = await vscode.window.showOpenDialog({ canSelectFolders: true, canSelectFiles: false, title: 'Folder for the module', openLabel: 'Write Here' });
  if (!to) return;
  const exe = path.join(os.tmpdir(), 'tuck-vscode', 'svd2tuck');
  await busy('Tuck: reading the registers', async () => {
    const b = fs.existsSync(exe) ? { code: 0, stdout: '', stderr: '' } : await run(nim, ['c', '--hints:off', '--warnings:off', `-o:${exe}`, src]);
    if (b.code !== 0) return failed('svd2tuck did not build.', b);
    const before = Date.now();
    const r = await run(exe, [svd[0].fsPath, '--out', to[0].fsPath]);
    if (r.code !== 0) return failed('The file was not imported.', r);
    const made = fs.readdirSync(to[0].fsPath).filter(f => f.endsWith('.tuck')).map(f => path.join(to[0].fsPath, f)).find(f => fs.statSync(f).mtimeMs >= before - 1000);
    if (made) await vscode.window.showTextDocument(vscode.Uri.file(made));
    return undefined;
  });
}

export function commands(context: vscode.ExtensionContext): void {
  const add = (id: string, f: () => Promise<unknown>) => context.subscriptions.push(vscode.commands.registerCommand(id, f));
  const start = async (...flags: string[]) => {
    const file = await currentFile();
    const exe = file && await build(file, ...flags);
    if (exe) terminal(path.basename(file!), exe, [], path.dirname(file!));
  };
  add('tuck.run', () => start());
  add('tuck.runMocked', () => start('--mock'));
  add('tuck.build', async () => { const f = await currentFile(); const exe = f && await build(f); if (exe) vscode.window.showInformationMessage(`Built ${exe}`); });
  add('tuck.sim', sim);
  add('tuck.simHost', simHost);
  add('tuck.decodeCrash', decodeCrash);
  add('tuck.emitted', emitted);
  add('tuck.generate', generate);
  add('tuck.importHeader', importHeader);
  add('tuck.importSvd', importSvd);
}
