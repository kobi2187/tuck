// Starts the language server and the views. What Tuck means is `tuck`'s and
// `tuck-lsp`'s to say; this draws it.
import * as fs from 'node:fs';
import * as path from 'node:path';
import * as vscode from 'vscode';
import { LanguageClient } from 'vscode-languageclient/node';
import { commands } from './commands';
import { debug } from './debug';
import { android } from './droid';
import { Marks } from './marks';
import { eventNodes, interfaceNodes, interruptNodes, mockNodes, pendingNodes, type IfaceReport } from './nodes';
import { changesIn, codesPage, protocolPage, systemPage } from './pages';
import type { CheckReport, CodeEntry, EventsReport, IsrReport, MockReport, ProtocolReport, SystemReport, TimingReport } from './reports';
import { projectFile, settings } from './settings';
import { tests } from './tests';
import { currentFile, failed, open, report, serverExe, tuck, tuckExe } from './tuck';
import { isShown, showPage, Tree } from './ui';

let client: LanguageClient | undefined;

let starting = Promise.resolve();
/** Start the server, in place of the one that runs; one start at a time. */
function startServer(): Promise<void> {
  return starting = starting.then(restart).catch(e => void vscode.window.showErrorMessage(`Tuck: the language server did not start. ${e}`));
}

async function restart(): Promise<void> {
  await client?.dispose();
  client = undefined;
  const command = serverExe();
  if (!command) {
    vscode.window.showWarningMessage('Tuck: `tuck-lsp` was not found, so errors do not show as you type. Build it beside `tuck` (tools/lsp/README.md), or set tuck.serverPath.');
    return;
  }
  client = new LanguageClient('tuck', 'Tuck Language Server', { command }, {
    documentSelector: [{ scheme: 'file', language: 'tuck' }],
    initializationOptions: { tuck: tuckExe() },
  });
  await client.start();
}

/** The fn the cursor is in: the last one to start at or above it. */
function fnAtCursor(): string | undefined {
  const e = vscode.window.activeTextEditor;
  for (let i = e?.selection.active.line ?? -1; e && i >= 0; i--) {
    const m = /^fn\s+(\w+)/.exec(e.document.lineAt(i).text);
    if (m) return m[1];
  }
  return undefined;
}

/** Where a project keeps its protocol manifest: beside tuck.toml, else the file. */
function manifestOf(file: string): string {
  return path.join(path.dirname(projectFile(file) ?? file), `${path.basename(file, '.tuck')}.protocol`);
}

async function showProtocol(file: string): Promise<void> {
  const r = await report<ProtocolReport>('protocol', file);
  if (!r) return void vscode.window.showInformationMessage('The program does not check: see its errors.');
  const saved = manifestOf(file);
  const changes = fs.existsSync(saved) ? changesIn((await tuck(['protocol', file, `--check:${saved}`])).stdout) : undefined;
  showPage('protocol', `Protocols: ${path.basename(file)}`, protocolPage(r, changes));
}

async function showSystem(file: string): Promise<void> {
  const r = await report<SystemReport>('system', file);
  if (!r) return void vscode.window.showInformationMessage(`${path.basename(file)} declares no system, or does not check.`);
  showPage('system', `System ${r.name}`, systemPage(r));
}

export async function activate(context: vscode.ExtensionContext): Promise<void> {
  const tree = (name: string) => new Tree(context, `tuck.${name}`);
  const pending = tree('pending'), mocks = tree('mocks'), events = tree('events');
  const interrupts = tree('interrupts'), iface = tree('interface'), droid = tree('android');
  let root = '';           // the fn the mocks are listed from; '' for the program

  async function showMocks(file: string): Promise<void> {
    const r = await report<MockReport>('mock', file, ...(root ? [`--from:${root}`] : []));
    if (r) mocks.show(mockNodes(r), root ? `from ${root}` : 'whole program');
  }
  async function views(file: string, check?: CheckReport): Promise<void> {
    if (check?.ok) pending.show(pendingNodes(check), check.pending.length ? `${check.pending.length}` : undefined);
    if (!check?.ok) return;          // the last good answers stay on screen
    const [ev, isr, timing, iff] = await Promise.all([
      report<EventsReport>('audit', file, '--events'), report<IsrReport>('audit', file, '--isr'),
      report<TimingReport>('timing', file), report<IfaceReport>('iface', file), showMocks(file)]);
    if (ev) events.show(eventNodes(ev));
    if (isr && timing) interrupts.show(interruptNodes(isr, timing));
    iface.show(iff ? interfaceNodes(iff, file, fs.readFileSync(file, 'utf8')) : []);
    if (isShown('protocol')) await showProtocol(file);
    if (isShown('system') && /^system\s/m.test(fs.readFileSync(file, 'utf8'))) await showSystem(file);
  }

  const marks = new Marks(context, (file, r) => void views(file, r));
  const add = (id: string, f: (...a: never[]) => unknown) => context.subscriptions.push(vscode.commands.registerCommand(id, f));
  const onFile = (f: (file: string) => Promise<unknown>) => async () => { const file = await currentFile(); if (file) await f(file); };
  add('tuck.open', (at: { path: string; line: number; col?: number }) => open(at));
  add('tuck.refresh', () => marks.refreshAll());
  add('tuck.mocksHere', onFile(async file => { root = fnAtCursor() ?? ''; await showMocks(file); await vscode.commands.executeCommand('tuck.mocks.focus'); }));
  add('tuck.mocksAll', onFile(async file => { root = ''; await showMocks(file); }));
  add('tuck.protocol', onFile(showProtocol));
  add('tuck.protocolSave', onFile(async file => {
    const r = await tuck(['protocol', file, `--write:${manifestOf(file)}`]);
    if (r.code !== 0) return failed('The manifest was not saved.', r);
    vscode.window.showInformationMessage(`Saved ${manifestOf(file)}. Changes to a protocol now show against it.`);
    return undefined;
  }));
  add('tuck.system', onFile(showSystem));
  add('tuck.errorCodes', async () => {
    const r = await tuck(['explain', 'all', '--format:json']);
    if (r.code !== 0) return failed('The codes were not listed.', r);
    showPage('codes', 'Tuck Error Codes', codesPage(JSON.parse(r.stdout) as CodeEntry[]));
    return undefined;
  });
  context.subscriptions.push(vscode.workspace.onDidChangeConfiguration(e => {
    if (e.affectsConfiguration('tuck.path') || e.affectsConfiguration('tuck.serverPath')) void startServer();
  }));
  commands(context);
  tests(context);
  debug(context, tree('tracked'));
  android(context, droid);
  settings(context, () => void marks.refreshAll());
  await Promise.all([startServer(), marks.refreshAll()]);
}

export async function deactivate(): Promise<void> { await client?.dispose(); }
