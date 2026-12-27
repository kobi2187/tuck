// Run inside VS Code: opens the sample and looks at what a person would see.
import assert from 'node:assert/strict';
import * as fs from 'node:fs';
import * as path from 'node:path';
import * as vscode from 'vscode';

const until = async <T>(what: string, f: () => T | undefined | false | Thenable<T | undefined | false>): Promise<T> => {
  for (let i = 0; i < 100; i++) {
    const got = await f();
    if (got) return got;
    await new Promise(r => setTimeout(r, 100));
  }
  throw new Error(`never happened: ${what}`);
};

export async function run(): Promise<void> {
  const steps: [string, () => Promise<void>][] = [];
  const step = (name: string, f: () => Promise<void>) => steps.push([name, f]);
  await vscode.workspace.getConfiguration('tuck').update('path', process.env.TUCK, vscode.ConfigurationTarget.Global);
  const root = vscode.workspace.workspaceFolders![0].uri.fsPath;
  const uri = vscode.Uri.file(path.join(root, 'door.tuck'));
  const doc = await vscode.workspace.openTextDocument(uri);
  const editor = await vscode.window.showTextDocument(doc);
  const line = (text: string) => doc.getText().split('\n').findIndex(l => l.includes(text));

  step('it is a Tuck file, and the extension is on', async () => {
    assert.equal(doc.languageId, 'tuck');
    await until('active', () => vscode.extensions.getExtension('tuck-lang.tuck')?.isActive);
  });
  step('an error shows as it is typed, and goes', async () => {
    const at = new vscode.Position(line('return {n: 3} size'), 2);
    await editor.edit(e => e.insert(at, 'return "a"\n  '));
    const [d] = await until('the error', () => { const ds = vscode.languages.getDiagnostics(uri); return ds.length ? ds : undefined; });
    assert.equal(d.range.start.line, at.line);
    assert.ok(doc.isDirty);
    await vscode.commands.executeCommand('undo');
    await until('no error', () => vscode.languages.getDiagnostics(uri).length === 0);
  });
  step('hover, definition and outline', async () => {
    const at = new vscode.Position(line('return {n: 3} size'), 18);
    const hover = await until('hover', async () => {
      const h = await vscode.commands.executeCommand<vscode.Hover[]>('vscode.executeHoverProvider', uri, at);
      return h.length ? h : undefined;
    });
    assert.match((hover[0].contents[0] as vscode.MarkdownString).value, /fn size\(\{n: int\}\) -> int/);
    const [def] = await vscode.commands.executeCommand<vscode.Location[]>('vscode.executeDefinitionProvider', uri, at);
    assert.equal(def.range.start.line, line('fn size'));
    const outline = await vscode.commands.executeCommand<vscode.DocumentSymbol[]>('vscode.executeDocumentSymbolProvider', uri);
    assert.ok(outline.some(s => s.name === 'Door') && outline.some(s => s.name === 'spanOf'));
  });
  step('above the fns: run, and the size against tuck.toml\'s limit', async () => {
    await until('lenses', async () => {
      const ls = await vscode.commands.executeCommand<vscode.CodeLens[]>('vscode.executeCodeLensProvider', uri);
      return ls.some(l => l.command?.title.includes('complexity 2 of 1')) && ls.some(l => l.command?.command === 'tuck.run');
    });
  });
  step('a change to tuck.toml is taken up', async () => {
    const toml = path.join(root, 'tuck.toml');
    fs.writeFileSync(toml, fs.readFileSync(toml, 'utf8').replace('= 1', '= 9'));
    await until('no size lens', async () => {
      const ls = await vscode.commands.executeCommand<vscode.CodeLens[]>('vscode.executeCodeLensProvider', uri);
      return !ls.some(l => l.command?.title.includes('complexity'));
    });
  });
  step('the pages open', async () => {
    for (const [command, title] of [['tuck.protocol', 'Protocols'], ['tuck.errorCodes', 'Tuck Error Codes']]) {
      await vscode.window.showTextDocument(doc, vscode.ViewColumn.One);
      await vscode.commands.executeCommand(command);
      await until(title, () => vscode.window.tabGroups.all.some(g => g.tabs.some(t => t.label.startsWith(title))));
    }
  });
  step('the emitted code opens beside', async () => {
    await vscode.window.showTextDocument(doc, vscode.ViewColumn.One);
    const picked = vscode.commands.executeCommand('tuck.emitted');
    await new Promise(r => setTimeout(r, 700));
    await vscode.commands.executeCommand('workbench.action.acceptSelectedQuickOpenItem');
    await picked;
    await until('door.nim', () => vscode.window.visibleTextEditors.some(e => e.document.fileName.endsWith('door.nim')));
  });
  step('Android: the connected phone gets the app, by its serial', async () => {
    // A stand-in SDK: its adb lists one phone. The project is this folder.
    const sdk = path.join(path.dirname(root), 'sdk');
    fs.mkdirSync(path.join(sdk, 'platform-tools'), { recursive: true });
    fs.writeFileSync(path.join(sdk, 'platform-tools/adb'),
      '#!/bin/sh\nprintf "List of devices attached\\nR5CT device usb:1 model:Test_Phone\\n"\n', { mode: 0o755 });
    fs.mkdirSync(path.join(root, 'app'));
    fs.writeFileSync(path.join(root, 'settings.gradle.kts'), '');
    await vscode.workspace.getConfiguration('tuck').update('androidSdk', sdk, vscode.ConfigurationTarget.Global);
    await vscode.window.showTextDocument(doc, vscode.ViewColumn.One);
    await vscode.commands.executeCommand('tuck.android.run');
    const t = await until('its terminal', () => vscode.window.terminals.find(x => x.name === 'Tuck: run on device'));
    const o = t.creationOptions as vscode.TerminalOptions;
    assert.equal(o.env!.ANDROID_SERIAL, 'R5CT');
    assert.deepEqual((o.shellArgs as string[]).slice(-3), ['droid', uri.fsPath, '--run']);
  });
  step('Debug: it pauses as a tracked value changes, at the Tuck line', async () => {
    if (!process.env.PATH!.split(':').some(d => fs.existsSync(d) && fs.readdirSync(d).some(f => f.startsWith('lldb-dap')))) return console.log('  SKIP  no lldb-dap');
    const hunt = await vscode.workspace.openTextDocument(path.join(root, 'hunt.tuck'));
    const e = await vscode.window.showTextDocument(hunt, vscode.ViewColumn.One);
    const row = (text: string) => hunt.getText().split('\n').findIndex(l => l.includes(text));
    const lens = await vscode.commands.executeCommand<vscode.CodeLens[]>('vscode.executeCodeLensProvider', hunt.uri);
    assert.ok(lens.some(l => l.command?.command === 'tuck.debug'));
    e.selection = new vscode.Selection(row('total += x'), 6, row('total += x'), 6);
    await vscode.commands.executeCommand('tuck.pauseOnChange');
    await vscode.window.showTextDocument(hunt, vscode.ViewColumn.One);
    const said: { event?: string; body?: { description?: string } }[] = [];
    const spy = vscode.debug.registerDebugAdapterTrackerFactory('tuck', { createDebugAdapterTracker: () => ({ onDidSendMessage: m => void said.push(m) }) });
    void vscode.commands.executeCommand('tuck.debug');
    const item = await until('a stop', () => vscode.debug.activeStackItem instanceof vscode.DebugStackFrame ? vscode.debug.activeStackItem : undefined);
    assert.ok(said.some(m => m.event === 'stopped' && m.body?.description === 'look.total changed: 2 \u2192 6'), JSON.stringify(said.filter(m => m.event === 'stopped')));
    await until('the line', () => vscode.window.activeTextEditor?.document === hunt && vscode.window.activeTextEditor.selection.active.line === row('total += x'));
    const r = await item.session.customRequest('evaluate', { expression: 'xs', frameId: item.frameId, context: 'watch' });
    assert.equal(r.result, '[4, 5, 6]');
    await vscode.commands.executeCommand('tuck.untrackAll');
    await vscode.debug.stopDebugging(item.session);
    await until('the end', () => !vscode.debug.activeDebugSession);
    spy.dispose();
  });
  step('every command is registered', async () => {
    const all = new Set(await vscode.commands.getCommands(true));
    const own = vscode.extensions.getExtension('tuck-lang.tuck')!.packageJSON.contributes.commands as { command: string }[];
    assert.deepEqual(own.map(c => c.command).filter(c => !all.has(c)), []);
  });

  let bad = 0;
  for (const [name, f] of steps) {
    try { await f(); console.log(`  PASS  ${name}`); } catch (e) { bad++; console.log(`  FAIL  ${name}\n${e}`); }
  }
  if (bad) throw new Error(`${bad} failed`);
}
