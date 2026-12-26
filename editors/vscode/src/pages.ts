// The pages: a state diagram, a decision table, the system, the error codes.
// Each is a report turned into HTML, with no VS Code here. A `data-path` and
// `data-line` make an element a link to that place.
import type { CodeEntry, ProtocolEntry, ProtocolReport, SystemReport } from './reports';

export const esc = (s: string) =>
  s.replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]!);

const link = (at?: { path: string; line: number }) =>
  at ? ` class="go" tabindex="0" role="link" data-path="${esc(at.path)}" data-line="${at.line}"` : '';

// --- a graph --------------------------------------------------------------

export interface Box { id: string; title: string; sub?: string; tone?: string; at?: { path: string; line: number } }
export interface Arrow { from: string; to: string; label?: string; tone?: string; at?: { path: string; line: number } }

const CHAR = 7.4, ROW = 92, GAP = 120;

/** The column of each box: one past the first box that reaches it. */
export function columns(boxes: Box[], arrows: Arrow[]): Map<string, number> {
  const col = new Map<string, number>();
  const into = new Set(arrows.filter(a => a.from !== a.to).map(a => a.to));
  const starts = boxes.filter(b => !into.has(b.id));
  const visit = (first: Box) => {
    if (col.has(first.id)) return;
    col.set(first.id, 0);
    const queue = [first.id];
    while (queue.length) {
      const at = queue.shift()!;
      for (const a of arrows) {
        if (a.from !== at || col.has(a.to)) continue;
        col.set(a.to, col.get(at)! + 1);
        queue.push(a.to);
      }
    }
  };
  [...starts, ...boxes].forEach(visit);   // then those only a cycle reaches
  return col;
}

export function graph(boxes: Box[], arrows: Arrow[]): string {
  const col = columns(boxes, arrows);
  const byCol: Box[][] = [];
  for (const b of boxes) (byCol[col.get(b.id) ?? 0] ??= []).push(b);
  // One arrow per pair: its labels share a line each.
  const pairs = new Map<string, Arrow[]>();
  for (const a of arrows) pairs.set(`${a.from}\n${a.to}`, [...(pairs.get(`${a.from}\n${a.to}`) ?? []), a]);
  const widthOf = (b: Box) => Math.max(90, Math.max(b.title.length, (b.sub ?? '').length) * CHAR + 24);
  const labelRoom = Math.max(0, ...arrows.map(a => (a.label ?? '').length * 6.2)) + 40;
  const pos = new Map<string, { x: number; y: number; w: number }>();
  let x = 20;
  const tallest = Math.max(...byCol.map(c => c?.length ?? 0));
  for (const c of byCol) {
    const w = Math.max(...c.map(widthOf));
    c.forEach((b, i) => pos.set(b.id, { x, w, y: 50 + (i + (tallest - c.length) / 2) * ROW }));
    x += w + Math.max(GAP, labelRoom);
  }
  let low = 0;
  const lines = [...pairs.values()].map((as, i) => {
    const a = as[0], p = pos.get(a.from), q = pos.get(a.to);
    if (!p || !q) return '';
    let d: string, lx: number, ly: number;
    const forward = q.x > p.x;
    const adjacent = (col.get(a.to) ?? 0) - (col.get(a.from) ?? 0) === 1;
    if (a.from === a.to) {
      d = `M${p.x + p.w * 0.35},${p.y} c-10,-34 ${p.w * 0.3 + 20},-34 ${p.w * 0.3},0`;
      lx = p.x + p.w / 2; ly = p.y - 30;
    } else if (forward && adjacent) {
      const x1 = p.x + p.w, x2 = q.x, y1 = p.y + 20, y2 = q.y + 20, mid = (x1 + x2) / 2;
      d = `M${x1},${y1} C${mid},${y1} ${mid},${y2} ${x2},${y2}`;
      lx = mid; ly = (y1 + y2) / 2 - 6;
    } else {
      // Back, sideways or over a column: a bow under both boxes.
      const x1 = p.x + p.w * 0.6, x2 = q.x + q.w * 0.4, y1 = p.y + 40, y2 = q.y + 40;
      const drop = Math.max(y1, y2) + 34 + (i % 3) * 16;
      d = `M${x1},${y1} C${x1},${drop} ${x2},${drop} ${x2},${y2}`;
      lx = (x1 + x2) / 2; ly = drop - 8;
    }
    low = Math.max(low, ly + 12 * as.length);
    const labels = as.flatMap(e => (e.label ? [{ text: e.label, at: e.at }] : []));
    return `<g class="edge ${a.tone ?? ''}"><path d="${d}" marker-end="url(#tip)"/>` +
      labels.map((l, n) => `<text x="${lx}" y="${ly + n * 13}" text-anchor="middle"${link(l.at)}>${esc(l.text)}</text>`).join('') + '</g>';
  }).join('');
  const nodes = boxes.map(b => {
    const p = pos.get(b.id)!;
    return `<g${link(b.at)}><g class="box ${b.tone ?? ''}"><rect x="${p.x}" y="${p.y}" width="${p.w}" height="40" rx="6"/>` +
      `<text x="${p.x + p.w / 2}" y="${p.y + (b.sub ? 17 : 25)}" text-anchor="middle">${esc(b.title)}</text>` +
      (b.sub ? `<text class="sub" x="${p.x + p.w / 2}" y="${p.y + 32}" text-anchor="middle">${esc(b.sub)}</text>` : '') + '</g></g>';
  }).join('');
  const h = Math.max(low + 20, 50 + tallest * ROW);
  return `<div class="scroll"><svg width="${x - GAP + 40}" height="${h}" role="img">` +
    '<defs><marker id="tip" viewBox="0 0 8 8" refX="7" refY="4" markerWidth="7" markerHeight="7" orient="auto-start-reverse"><path d="M0,0L8,4L0,8z"/></marker></defs>' +
    lines + nodes + '</svg></div>';
}

// --- protocols and decision tables ------------------------------------------

const short = (name: string) => name.slice(name.indexOf('.') + 1);

/** `- line` and `+ line` of a manifest check, by what they start with. */
export interface Changes { added: string[]; removed: string[] }
export function changesIn(output: string): Changes {
  const pick = (sign: string) => output.split('\n').map(l => l.trim())
    .filter(l => l.startsWith(sign + ' ')).map(l => l.slice(2).replace(/\s+/g, ' '));
  return { added: pick('+'), removed: pick('-') };
}

export function protocolPage(r: ProtocolReport, changes?: Changes): string {
  const states = r.entries.filter(e => e.kind === 'state');
  const edges = r.entries.filter(e => e.kind === 'edge');
  const fnAt = new Map(r.entries.filter(e => e.kind === 'fn').map(e => [e.name.split('.').pop()!, e]));
  const isNew = (e: ProtocolEntry) => changes?.added.some(l => l.startsWith(`${e.kind} ${e.name} ${e.text}`.replace(/\s+/g, ' ')));
  let html = '';
  if (changes && (changes.added.length || changes.removed.length)) {
    html += '<section><h2>Changed since the saved manifest</h2><ul class="changes">' +
      changes.removed.map(l => `<li class="gone">− ${esc(l)}</li>`).join('') +
      changes.added.map(l => `<li class="new">+ ${esc(l)}</li>`).join('') + '</ul></section>';
  }
  for (const type of [...new Set(states.map(s => s.type!))]) {
    const boxes = states.filter(s => s.type === type).map(s =>
      ({ id: s.state!, title: s.state!, sub: s.text === '{}' ? '' : s.text, at: s, tone: isNew(s) ? 'new' : '' }));
    const arrows = edges.filter(e => e.name === type).flatMap((e): Arrow[] => {
      const tone = isNew(e) ? 'new' : '';
      const by = e.by?.length ? e.by : [''];
      return by.map(fn => ({ from: e.from!, to: e.to!, label: fn, tone, at: fn ? fnAt.get(fn) ?? e : e }));
    });
    html += `<section><h2>${esc(short(type))}</h2>${graph(boxes, arrows)}</section>`;
  }
  const rows = r.entries.filter(e => e.kind === 'row' || e.kind === 'default');
  for (const name of [...new Set(rows.map(e => e.name))]) html += tableSection(name, rows.filter(e => e.name === name));
  const unsafe = r.entries.filter(e => e.kind === 'unsafe');
  if (unsafe.length) {
    html += '<section><h2>States built outside the rules</h2><ul>' +
      unsafe.map(e => `<li${link(e)}>${esc(short(e.name))}: ${esc(e.text)}</li>`).join('') + '</ul></section>';
  }
  return html || '<p class="empty">No type here declares <code>transitions:</code>, and no fn is a <code>decision</code>.</p>';
}

function tableSection(name: string, rows: ProtocolEntry[]): string {
  const inputs = Math.max(...rows.map(r => r.inputs!.length));
  const left = rows.filter(r => r.kind === 'default').length;
  const body = rows.map(r =>
    `<tr${link(r).replace('class="go"', `class="go${r.kind === 'default' ? ' default' : ''}"`)}>` +
    r.inputs!.map(i => `<td>${esc(i)}</td>`).join('') + `<td class="answer">${esc(r.answer!)}</td><td class="from">` +
    (r.kind === 'default' ? 'catch-all' : `row ${r.row}`) + '</td></tr>').join('');
  return `<section><h2>${esc(short(name))}</h2><p>${rows.length} combinations` +
    (left ? `, <strong>${left} answered only by the catch-all</strong>` : '') + '.</p>' +
    `<div class="scroll"><table><thead><tr>${'<th>Input</th>'.repeat(inputs)}<th>Answer</th><th>From</th></tr></thead><tbody>${body}</tbody></table></div></section>`;
}

// --- the system ---------------------------------------------------------------

export function systemPage(r: SystemReport): string {
  const at = (line: number) => ({ path: r.path, line });
  const hit = (name: string) => r.findings.some(f => new RegExp(`\\b${name}\\b`).test(f.message));
  const boxes = r.instances.map(i => ({
    id: i.name, title: i.name, at: at(i.line), tone: hit(i.name) ? 'warn' : '',
    sub: [i.device, ...i.interrupts].join(' · '),
  }));
  const arrows: Arrow[] = [
    ...r.edges.map(e => ({
      from: e.from, to: e.to, at: at(e.line), tone: e.pending ? 'pending' : '',
      label: e.lends.length ? `lends ${e.lends.join(', ')}` : e.items.join(', '),
    })),
    ...r.nevers.map(e => ({ from: e.from, to: e.to, label: 'never', tone: 'never', at: at(e.line) })),
  ];
  let html = `<section><h2>${esc(r.name)}</h2><p>${r.strict ? 'Strict: a disagreement is an error.' : 'A disagreement is a warning.'}</p>${graph(boxes, arrows)}</section>`;
  if (r.chains.length) {
    const most = Math.max(...r.chains.map(c => c.budgetUs));
    html += '<section><h2>Time budgets</h2>' + r.chains.map(c =>
      `<div${link(at(c.line))}><span>${esc(c.path.join(' → '))}</span><svg class="bar" width="480" height="8"><rect width="${(480 * c.budgetUs / most).toFixed(1)}" height="8"/></svg><span>${c.budgetUs} µs</span></div>`).join('') + '</section>';
  }
  const sides: [string, string][] = [
    ['code', 'The code does more than declared'], ['declaration', 'Declared, but the code does not do it'], ['budget', 'Budgets']];
  for (const [side, title] of sides) {
    const fs = r.findings.filter(f => f.side === side);
    if (!fs.length) continue;
    html += `<section><h2>${title}</h2><ul>` +
      fs.map(f => `<li${link(f)}><code>${esc(f.code)}</code> ${esc(f.message)}</li>`).join('') + '</ul></section>';
  }
  const lacking = Object.entries(r.needs).filter(([k, items]) => {
    const [from, to] = k.split(' -> ');
    const have = r.edges.filter(e => e.from === from && e.to === to).flatMap(e => e.items);
    return items.some(i => !have.includes(i));
  });
  if (lacking.length) {
    html += '<section><h2>Edges the code needs</h2><p>Choose one to copy it.</p><ul>' + lacking.map(([k, items]) => {
      const text = `${k}: ${items.join(', ')}`;
      return `<li class="go" tabindex="0" role="button" data-copy="${esc(text)}"><code>${esc(text)}</code></li>`;
    }).join('') + '</ul></section>';
  }
  return html;
}

// --- error codes ----------------------------------------------------------------

export function codesPage(codes: CodeEntry[]): string {
  return '<input id="find" type="search" placeholder="Find a code or a word" aria-label="Find a code or a word" autofocus>' +
    '<p id="count" aria-live="polite"></p>' +
    codes.map(c => `<article class="code" id="${esc(c.code)}"><h3>${esc(c.code)} <small>${esc(c.category)} ${esc(c.severity)}</small></h3><p>${esc(c.explanation)}</p></article>`).join('');
}

/** The backends' output side by side: a line they do not all print is marked. */
export function comparePage(runs: { backend: string; status: string; lines: string[] }[]): string {
  const rows = Math.max(0, ...runs.map(r => r.lines.length));
  let body = '', differ = 0;
  for (let i = 0; i < rows; i++) {
    const same = runs.every(r => r.lines[i] === runs[0].lines[i]);
    if (!same) differ++;
    body += `<tr class="${same ? '' : 'default'}">` + runs.map(r => `<td>${esc(r.lines[i] ?? '')}</td>`).join('') + '</tr>';
  }
  return `<section><h2>${differ ? `${differ} ${differ === 1 ? 'line differs' : 'lines differ'}` : 'All the same'}</h2><div class="scroll"><table><thead><tr>` +
    runs.map(r => `<th>${esc(r.backend)} <small>${esc(r.status)}</small></th>`).join('') + `</tr></thead><tbody>${body}</tbody></table></div></section>`;
}

/** `tuck sim --host`'s text, one part per backend. */
export function hostRuns(output: string): { backend: string; status: string; lines: string[] }[] {
  const runs: { backend: string; status: string; lines: string[] }[] = [];
  let running = false;
  for (const l of output.split('\n')) {
    const step = /^=== (\w+): (build|run) ===$/.exec(l);
    const end = /^(\w+) exit: (\d+)$/.exec(l);
    const skip = /^SKIP (\w+): (.*)$/.exec(l);
    if (step?.[2] === 'build') { runs.push({ backend: step[1], status: 'did not build', lines: [] }); running = false; }
    else if (step) running = true;
    else if (end) { if (runs.length) runs[runs.length - 1].status = `exit ${end[2]}`; running = false; }
    else if (skip) running = false;
    else if (running) runs[runs.length - 1].lines.push(l);
  }
  return runs;
}

export function page(title: string, body: string, nonce: string): string {
  return `<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>${esc(title)}</title>
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'nonce-${nonce}'; script-src 'nonce-${nonce}'">
<style nonce="${nonce}">${STYLE}</style></head><body>${body}<script nonce="${nonce}">${SCRIPT}</script></body></html>`;
}

const STYLE = `
body { padding: 16px 24px 40px; color: var(--vscode-foreground); font: var(--vscode-font-size)/1.5 var(--vscode-font-family); }
h2 { font-size: 1.2em; font-weight: 600; margin: 24px 0 8px; } h3 { font-size: 1em; margin: 0; }
small, .from, .sub { color: var(--vscode-descriptionForeground); font-weight: normal; }
section > p { margin: 0 0 8px; } .empty { margin-top: 32px; }
.scroll { overflow-x: auto; } code, svg, td { font-family: var(--vscode-editor-font-family); }
svg { font-size: 12px; display: block; }
.box rect { fill: var(--vscode-editorWidget-background); stroke: var(--vscode-foreground); stroke-opacity: .45; }
.box text { fill: var(--vscode-foreground); } .box .sub { fill: var(--vscode-descriptionForeground); font-size: 10px; }
.edge path, marker path { fill: none; stroke: var(--vscode-descriptionForeground); stroke-width: 1.3; } marker path { fill: var(--vscode-descriptionForeground); stroke: none; }
.edge text { fill: var(--vscode-foreground); font-size: 11px; paint-order: stroke; stroke: var(--vscode-editor-background); stroke-width: 4px; }
.edge.pending path { stroke-dasharray: 5 4; } .edge.never path { stroke: var(--vscode-editorError-foreground); stroke-dasharray: 2 4; }
.edge.new path, .box.new rect { stroke: var(--vscode-gitDecoration-addedResourceForeground); stroke-width: 2; stroke-opacity: 1; }
.box.warn rect { stroke: var(--vscode-editorWarning-foreground); stroke-width: 2; stroke-opacity: 1; }
.go { cursor: pointer; } text.go { fill: var(--vscode-textLink-foreground); } .go:hover { text-decoration: underline; } tr.go:hover { text-decoration: none; background: var(--vscode-list-hoverBackground); }
.go:focus-visible { outline: 1px solid var(--vscode-focusBorder); }
table { border-collapse: collapse; } th { text-align: left; font-weight: 600; } th, td { padding: 3px 14px 3px 8px; border-bottom: 1px solid var(--vscode-widget-border, rgba(128,128,128,.25)); white-space: pre; }
tr.default td { background: var(--vscode-diffEditor-insertedTextBackground); background: color-mix(in srgb, var(--vscode-editorWarning-foreground) 14%, transparent); }
.changes { list-style: none; padding: 0; } .changes li { font-family: var(--vscode-editor-font-family); }
.new { color: var(--vscode-gitDecoration-addedResourceForeground); } .gone { color: var(--vscode-gitDecoration-deletedResourceForeground); }
.bar { background: var(--vscode-editorWidget-background); margin: 3px 0; } .bar rect { fill: var(--vscode-progressBar-background); }
#find { width: 100%; max-width: 480px; box-sizing: border-box; padding: 6px 8px; font: inherit; color: var(--vscode-input-foreground); background: var(--vscode-input-background); border: 1px solid var(--vscode-input-border, transparent); }
.code { margin: 0 0 16px; max-width: 75ch; } .code p { margin: 2px 0; }`;

const SCRIPT = `
const vscode = acquireVsCodeApi();
const act = t => { const g = t.closest('.go'); if (!g) return;
  if (g.dataset.copy) vscode.postMessage({ copy: g.dataset.copy });
  else vscode.postMessage({ path: g.dataset.path, line: Number(g.dataset.line) }); };
document.addEventListener('click', e => act(e.target));
document.addEventListener('keydown', e => { if (e.key === 'Enter') act(e.target); });
const find = document.getElementById('find');
if (find) {
  const all = [...document.querySelectorAll('.code')];
  const show = () => { const words = find.value.toLowerCase().split(/\\s+/); let n = 0;
    for (const a of all) { const hit = words.every(w => a.textContent.toLowerCase().includes(w)); a.hidden = !hit; if (hit) n++; }
    document.getElementById('count').textContent = n + ' of ' + all.length; };
  find.addEventListener('input', show); show();
}`;
