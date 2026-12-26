// The project's settings: what `tuck.toml` says, on the status bar, and
// pickers that write it. `tuck` reads the same file, so nothing is passed on.
import * as fs from 'node:fs';
import * as path from 'node:path';
import * as vscode from 'vscode';
import { getKey, setKey } from './toml';
import { leftOut } from './nodes';
import { tuckHome } from './tuck';

export function projectFile(file: string): string | undefined {
  for (let dir = path.dirname(file); ; dir = path.dirname(dir)) {
    const at = path.join(dir, 'tuck.toml');
    if (fs.existsSync(at)) return at;
    if (dir === path.dirname(dir)) return undefined;
  }
}

export function setting(file: string, key: string): string | undefined {
  const toml = projectFile(file);
  return toml && getKey(fs.readFileSync(toml, 'utf8'), key);
}

const BACKENDS: Record<string, string> = { nim: 'Nim', odin: 'Odin', d: 'D', c: 'C' };

interface Choice { key: string; label: string; standard: string; pick: (now: string | undefined) => Thenable<string | number | null | undefined> }

/** A pick from `values`; null means "take the line out", undefined "never mind". */
async function pickOne(title: string, now: string | undefined, values: [value: string, note: string][], standard: string) {
  const items = [
    { label: standard, description: 'default', value: null as string | null, picked: now === undefined },
    ...values.map(([value, note]) => ({ label: value, description: note, value: value as string | null, picked: value === now })),
  ];
  const got = await vscode.window.showQuickPick(items.map(i => ({ ...i, label: (i.picked ? '$(check) ' : '') + i.label })), { title });
  return got === undefined ? undefined : got.value;
}

async function pickNumber(title: string, now: string | undefined) {
  const got = await vscode.window.showInputBox({
    title, value: now ?? '', prompt: 'A whole number; 0 turns the limit off, empty goes back to the default.',
    validateInput: v => (/^\d*$/.test(v) ? undefined : 'A whole number.'),
  });
  return got === undefined ? undefined : got === '' ? null : Number(got);
}

function stdlibs(): [string, string][] {
  const home = tuckHome();
  if (!home) return [];
  return fs.readdirSync(home, { withFileTypes: true })
    .filter(d => d.isDirectory() && fs.existsSync(path.join(home, d.name, 'modules')))
    .map(d => [d.name, path.join(home, d.name)]);
}

/** Every name some `when TARGET == "..."` in the open folders asks for. */
async function targets(): Promise<[string, string][]> {
  const names = new Map<string, number>();
  for (const f of await vscode.workspace.findFiles('**/*.tuck', '**/{node_modules,.tuck-cache}/**', 2000)) {
    const text = Buffer.from(await vscode.workspace.fs.readFile(f)).toString('utf8');
    for (const m of text.matchAll(/^\s*when\s+TARGET\s*==\s*"([^"]+)"/gm)) names.set(m[1], (names.get(m[1]) ?? 0) + 1);
  }
  return [...names].map(([n, c]) => [n, `${c} block${c === 1 ? '' : 's'}`]);
}

const CHOICES: Choice[] = [
  { key: 'backend', label: 'Backend', standard: 'nim', pick: now => pickOne('Backend', now, Object.entries(BACKENDS).slice(1), 'nim') },
  { key: 'stdlib', label: 'Standard library', standard: 'std', pick: now => pickOne('Standard library', now, stdlibs(), 'std') },
  { key: 'target', label: 'Target', standard: 'none', pick: async now => pickOne('Target', now, await targets(), 'none') },
  { key: 'max-complexity', label: 'Complexity limit per fn', standard: '6', pick: now => pickNumber('Complexity limit per fn', now) },
  { key: 'max-fn-lines', label: 'Line limit per fn', standard: '8', pick: now => pickNumber('Line limit per fn', now) },
  { key: 'actors', label: 'Actors', standard: 'thread', pick: now => pickOne('Actors', now, [['single', 'every actor on one thread'], ['batch', 'messages in batches']], 'thread') },
  { key: 'concurrency', label: 'Tasks', standard: 'stackless', pick: now => pickOne('Tasks', now, [['stackful', 'a stack for each']], 'stackless') },
  { key: 'isr-check', label: 'State shared with an interrupt', standard: 'warn', pick: now => pickOne('State shared with an interrupt', now, [['error', 'refuse the build']], 'warn') },
];

/** Write `key`, making the file at the open folder's root when there is none. */
async function write(file: string, key: string, value: string | number | null): Promise<void> {
  const folder = vscode.workspace.getWorkspaceFolder(vscode.Uri.file(file))?.uri.fsPath ?? path.dirname(file);
  const uri = vscode.Uri.file(projectFile(file) ?? path.join(folder, 'tuck.toml'));
  if (!fs.existsSync(uri.fsPath)) {
    if (value === null) return;
    await vscode.workspace.fs.writeFile(uri, Buffer.from('# What this project is checked and built with (docs/project-file.md)\n'));
  }
  const doc = await vscode.workspace.openTextDocument(uri);
  const text = setKey(doc.getText(), key, value ?? undefined);
  const edit = new vscode.WorkspaceEdit();
  edit.replace(uri, new vscode.Range(0, 0, doc.lineCount, 0), text);
  await vscode.workspace.applyEdit(edit);
  await doc.save();
}

async function choose(file: string): Promise<void> {
  const toml = projectFile(file);
  const items = CHOICES.map(c => {
    const now = setting(file, c.key);
    return { label: c.label, description: now ?? c.standard, detail: undefined as string | undefined, choice: c as Choice | undefined };
  });
  if (toml) items.push({ label: '$(go-to-file) Open tuck.toml', description: toml, detail: undefined, choice: undefined });
  const got = await vscode.window.showQuickPick(items, { title: 'Project settings', placeHolder: toml ?? 'Choosing one makes a tuck.toml' });
  if (!got) return;
  if (!got.choice) { await vscode.window.showTextDocument(vscode.Uri.file(toml!)); return; }
  const value = await got.choice.pick(setting(file, got.choice.key));
  if (value !== undefined) await write(file, got.choice.key, value);
}

export function settings(context: vscode.ExtensionContext, changed: () => void): void {
  const bar = vscode.window.createStatusBarItem('tuck.settings', vscode.StatusBarAlignment.Right, 90);
  bar.name = 'Tuck Project Settings';
  bar.command = 'tuck.settings';
  const dim = vscode.window.createTextEditorDecorationType({ opacity: '0.5' });
  const show = () => {
    const doc = vscode.window.activeTextEditor?.document;
    if (doc?.languageId !== 'tuck') { bar.hide(); return; }
    const at = (key: string) => setting(doc.uri.fsPath, key);
    const target = at('target');
    bar.text = `$(settings-gear) ${BACKENDS[at('backend') ?? 'nim'] ?? '?'} · ${path.basename(at('stdlib') ?? 'std')}${target ? ` · ${target}` : ''}`;
    bar.tooltip = `Tuck project settings\n${projectFile(doc.uri.fsPath) ?? 'No tuck.toml: the defaults'}`;
    bar.show();
    for (const e of vscode.window.visibleTextEditors) {
      if (e.document.languageId !== 'tuck') continue;
      const text = e.document.getText(), file = e.document.uri.fsPath;
      const out = [...leftOut(text, 'TARGET', setting(file, 'target') ?? ''),
                   ...leftOut(text, 'STDLIB', path.basename(setting(file, 'stdlib') ?? ''))];
      e.setDecorations(dim, out.map(([a, b]) => new vscode.Range(a, 0, b, Number.MAX_SAFE_INTEGER)));
    }
  };
  const watcher = vscode.workspace.createFileSystemWatcher('**/tuck.toml');
  const again = () => { show(); changed(); };
  context.subscriptions.push(bar, dim, watcher,
    watcher.onDidChange(again), watcher.onDidCreate(again), watcher.onDidDelete(again),
    vscode.window.onDidChangeActiveTextEditor(show),
    vscode.workspace.onDidChangeTextDocument(e => { if (e.document.languageId === 'tuck') show(); }),
    vscode.commands.registerCommand('tuck.settings', async () => {
      const file = vscode.window.activeTextEditor?.document.uri.fsPath
        ?? (vscode.workspace.workspaceFolders?.[0] && path.join(vscode.workspace.workspaceFolders[0].uri.fsPath, 'x.tuck'));
      if (file) await choose(file);
    }));
  show();
}
