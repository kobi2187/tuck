// `tuck test --properties` in the Test Explorer: one entry per fn whose result
// carries an invariant, found with --cases:0, run with a seed that is kept.
import * as os from 'node:os';
import * as path from 'node:path';
import * as vscode from 'vscode';
import type { TestReport } from './reports';
import { tuck } from './tuck';

export function tests(context: vscode.ExtensionContext): void {
  const ctl = vscode.tests.createTestController('tuck', 'Tuck Properties');
  context.subscriptions.push(ctl);
  const seeds = new Map<string, number>();

  async function ask(file: string, cases: number, seed: number, skip: string[] = []): Promise<TestReport | undefined> {
    const out = path.join(os.tmpdir(), `tuck-failures-${process.pid}.txt`);
    const r = await tuck(['test', file, '--properties', '--format:json', `--cases:${cases}`, `--seed:${seed}`,
      `--out:${out}`, ...(skip.length ? [`--except:${skip.join(',')}`] : [])], path.dirname(file));
    try { const j = JSON.parse(r.stdout); return j.targets ? j : undefined; } catch { return undefined; }
  }

  async function discover(doc: vscode.TextDocument): Promise<void> {
    if (doc.languageId !== 'tuck' || doc.uri.scheme !== 'file' || !/\binvariant\s*:/.test(doc.getText())) return;
    const r = await ask(doc.uri.fsPath, 0, 1);
    if (!r) return;     // it does not check: what was found stays
    const id = doc.uri.toString();
    if (!r.targets.length) { ctl.items.delete(id); return; }
    const item = ctl.createTestItem(id, path.basename(doc.uri.fsPath), doc.uri);
    for (const t of r.targets) {
      const fn = ctl.createTestItem(`${id}#${t.name}`, t.name, doc.uri);
      fn.description = `${t.returns} invariant`;
      fn.range = new vscode.Range(t.line - 1, 0, t.line - 1, 0);
      item.children.add(fn);
    }
    ctl.items.add(item);
  }

  const profile = (label: string, cases: number, sameSeed: boolean) =>
    ctl.createRunProfile(label, vscode.TestRunProfileKind.Run, async (request, stop) => {
      const run = ctl.createTestRun(request);
      const files = new Map<vscode.TestItem, vscode.TestItem[]>();
      const every: vscode.TestItem[] = [];
      ctl.items.forEach(i => every.push(i));
      for (const i of request.include ?? every) {
        const file = i.parent ?? i, fns: vscode.TestItem[] = i.parent ? [i] : [];
        if (!i.parent) i.children.forEach(c => fns.push(c));
        files.set(file, [...(files.get(file) ?? []), ...fns.filter(f => !request.exclude?.includes(f))]);
      }
      for (const [file, fns] of files) {
        if (stop.isCancellationRequested) break;
        fns.forEach(f => run.started(f));
        const others: string[] = [];
        file.children.forEach(c => { if (!fns.includes(c)) others.push(c.label); });
        const seed = sameSeed ? seeds.get(file.id) ?? 1 : 1 + Math.floor(Math.random() * 1e6);
        seeds.set(file.id, seed);
        const r = await ask(file.uri!.fsPath, cases, seed, others);
        for (const f of fns) {
          const t = r?.targets.find(x => x.name === f.label);
          if (!t) run.errored(f, new vscode.TestMessage('The file does not check: see its errors.'));
          else if (t.buildError) run.errored(f, new vscode.TestMessage(t.buildError));
          else if (!t.failures.length) run.passed(f);
          else {
            run.failed(f, t.failures.slice(0, 20).map(text => {
              const m = new vscode.TestMessage(`${text}\n\nseed ${seed}: "Run with the Same Seed" makes the same calls.`);
              m.location = new vscode.Location(f.uri!, f.range!);
              return m;
            }));
          }
        }
        run.appendOutput(`${file.label}: seed ${seed}, ${cases} cases\r\n`);
      }
      run.end();
    });
  profile('Run', 200, false).isDefault = true;
  profile('Run with the Same Seed', 200, true);
  profile('Run 2000 Cases', 2000, false);

  ctl.resolveHandler = async item => {
    if (item) return;
    for (const f of await vscode.workspace.findFiles('**/*.tuck', '**/{node_modules,.tuck-cache}/**', 500)) {
      await discover(await vscode.workspace.openTextDocument(f));
    }
  };
  vscode.workspace.textDocuments.forEach(d => void discover(d));
  context.subscriptions.push(vscode.workspace.onDidOpenTextDocument(d => void discover(d)),
    vscode.workspace.onDidSaveTextDocument(d => void discover(d)));
}
