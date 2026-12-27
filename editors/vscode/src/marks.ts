// What the saved file's reports say, at the lines they say it of: pending fns,
// unproven casts and pauses as marks, sizes, effects and runs above a fn.
import * as fs from 'node:fs';
import * as path from 'node:path';
import * as vscode from 'vscode';
import type { CheckReport, EffectsReport, FramesReport } from './reports';
import { report } from './tuck';

const wants = (what: string) => vscode.workspace.getConfiguration('tuck.marks').get<boolean>(what);

interface Known { check?: CheckReport; effects?: EffectsReport; frames?: FramesReport }

export class Marks implements vscode.CodeLensProvider {
  private known = new Map<string, Known>();
  private changed = new vscode.EventEmitter<void>();
  readonly onDidChangeCodeLenses = this.changed.event;
  private pending = this.mark('editorInfo.foreground', ' not written yet');
  private casts = this.mark('editorWarning.foreground');
  private pauses = this.mark('charts.blue');

  constructor(context: vscode.ExtensionContext, private onCheck: (file: string, r?: CheckReport) => void) {
    context.subscriptions.push(this.pending, this.casts, this.pauses, this.changed,
      vscode.languages.registerCodeLensProvider('tuck', this),
      vscode.commands.registerCommand('tuck.addMarkers', (uri: vscode.Uri, line: number, names: string[]) => this.addMarkers(uri, line, names)),
      vscode.workspace.onDidSaveTextDocument(d => { if (d.languageId === 'tuck') void this.refreshAll(); }),
      vscode.window.onDidChangeActiveTextEditor(e => { if (e?.document.languageId === 'tuck') void this.refresh(e.document); }),
      vscode.workspace.onDidChangeConfiguration(e => { if (e.affectsConfiguration('tuck')) void this.refreshAll(); }));
  }

  private mark(colour: string, after = ''): vscode.TextEditorDecorationType {
    const c = new vscode.ThemeColor(colour);
    return vscode.window.createTextEditorDecorationType({
      overviewRulerColor: c, overviewRulerLane: vscode.OverviewRulerLane.Left,
      borderColor: c, borderStyle: 'dotted', borderWidth: '0 0 2px 0',
      after: after ? { contentText: after, color: new vscode.ThemeColor('descriptionForeground'), margin: '0 0 0 1em' } : undefined,
    });
  }

  async refreshAll(): Promise<void> {
    const seen = new Set(vscode.window.visibleTextEditors.map(e => e.document).filter(d => d.languageId === 'tuck'));
    await Promise.all([...seen].map(d => this.refresh(d)));
  }

  async refresh(doc: vscode.TextDocument): Promise<void> {
    if (doc.uri.scheme !== 'file') return;
    const file = doc.uri.fsPath;
    const [check, effects, frames] = await Promise.all([
      report<CheckReport>('ch', file),
      wants('effects') ? report<EffectsReport>('effects', file) : undefined,
      wants('pauses') ? report<FramesReport>('frames', file) : undefined,
    ]);
    this.known.set(file, { check, effects, frames });
    if (vscode.window.activeTextEditor?.document === doc) this.onCheck(file, check);
    this.changed.fire();
    this.draw();
  }

  private draw(): void {
    for (const e of vscode.window.visibleTextEditors) {
      const file = e.document.uri.fsPath;
      const k = this.known.get(file);
      if (!k) continue;
      const here = <T extends { path: string }>(xs: T[] | undefined) => (xs ?? []).filter(x => path.normalize(x.path) === file);
      const whole = (line: number) => {
        const l = e.document.lineAt(Math.min(line, e.document.lineCount) - 1);
        return new vscode.Range(l.lineNumber, l.firstNonWhitespaceCharacterIndex, l.lineNumber, l.range.end.character);
      };
      e.setDecorations(this.pending, wants('pending') ? here(k.check?.pending).map(p => ({ range: whole(p.line) })) : []);
      e.setDecorations(this.casts, wants('casts') ? here(k.check?.narrowing).filter(n => !n.proven).map(n => ({
        range: whole(n.line), hoverMessage: `\`${n.frm} ~${n.to}\`: the compiler could not prove the value fits.`,
      })) : []);
      e.setDecorations(this.pauses, wants('pauses') ? here(k.frames?.frames).flatMap(f => f.pauses.map(p => ({
        range: whole(p.line), hoverMessage: `Can pause here: ${p.what}`,
      }))) : []);
    }
  }

  provideCodeLenses(doc: vscode.TextDocument): vscode.CodeLens[] {
    const file = doc.uri.fsPath, k = this.known.get(file);
    const lenses: vscode.CodeLens[] = [];
    const add = (line: number, title: string, command = '', args: unknown[] = [], tooltip?: string) =>
      lenses.push(new vscode.CodeLens(new vscode.Range(line - 1, 0, line - 1, 0), { title, command, arguments: args, tooltip }));
    for (let i = 0; i < doc.lineCount; i++) {
      if (!/^fn\s+main\b/.test(doc.lineAt(i).text)) continue;
      add(i + 1, '$(play) Run', 'tuck.run');
      add(i + 1, '$(debug-alt) Debug', 'tuck.debug');
      add(i + 1, 'Run with mocks', 'tuck.runMocked');
      if (fs.existsSync(path.join(path.dirname(file), 'settings.gradle.kts'))) add(i + 1, '$(device-mobile) Run on a device', 'tuck.android.run');
    }
    if (wants('size')) {
      for (const s of (k?.check?.size ?? []).filter(s => s.line <= doc.lineCount)) {
        const l = k!.check!.limits;
        const over = [s.overComplexity && `complexity ${s.complexity} of ${l.complexity}`, s.overLines && `${s.lines} lines of ${l.lines}`].filter(Boolean);
        add(s.line, `$(warning) ${over.join(', ')}`, 'tuck.settings', [], 'Over the project\'s limit. Choose to change the limits.');
      }
    }
    for (const f of (k?.effects?.facts ?? []).filter(f => f.suggest.length && f.line <= doc.lineCount)) {
      add(f.line, `could be [${f.suggest.join(', ')}]`, 'tuck.addMarkers', [doc.uri, f.line, f.suggest], 'Add these markers to the signature.');
    }
    return lenses;
  }

  private async addMarkers(uri: vscode.Uri, line: number, names: string[]): Promise<void> {
    const doc = await vscode.workspace.openTextDocument(uri);
    const text = doc.lineAt(line - 1).text;
    const m = /^(\s*fn\b.*?)(\s*\[([^\]]*)\])?(\s*:\s*(?:#.*)?)$/.exec(text);
    // `Seq[int]` ends in a bracket too: markers are set off by a space.
    if (!m || (m[2] && !/^\s/.test(m[2]))) return void vscode.window.showInformationMessage('Write the markers after the return type: the signature is not on one line.');
    const all = [...(m[3]?.split(',').map(s => s.trim()).filter(Boolean) ?? []), ...names];
    const edit = new vscode.WorkspaceEdit();
    edit.replace(uri, doc.lineAt(line - 1).range, `${m[1]} [${all.join(', ')}]${m[4]}`);
    await vscode.workspace.applyEdit(edit);
    await doc.save();
  }
}
