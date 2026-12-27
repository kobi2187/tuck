// What to track and what was recorded. No VS Code here.
import type { Node } from './nodes';

/** A `tuck` flag: track a value, pause as it changes, or pause where a condition fails. */
export interface Watch { kind: 'track' | 'pause-on' | 'assert'; owner: string; what: string }
export interface Change { kind: 'change' | 'stop'; n: number; file: string; line: number; name: string; was?: string; now?: string; unseen?: boolean }

export const flagOf = (w: Watch) => `--${w.kind}:${w.owner}${w.kind === 'assert' ? ':' : '.'}${w.what}`;
export const labelOf = (w: Watch) => w.kind === 'assert' ? `${w.owner}: ${w.what}` : `${w.owner}.${w.what}`;

const depth = (s: string) => s.length - s.trimStart().length;

/** Whose code line `at` (from 0) is: its fn or task, or the actor of a handler. */
export function ownerAt(lines: string[], at: number): string | undefined {
  let limit = lines[at]?.trim() ? depth(lines[at]) + 1 : Infinity;
  for (let i = at; i >= 0; i--) {
    const l = lines[i];
    if (!l.trim() || depth(l) >= limit) continue;
    const m = /^\s*(fn|task|on|actor)\s+(?:inline\s+|memo(?:\(\d+\))?\s+)?(\w+)/.exec(l);
    if (m && m[1] !== 'on') return m[2];
    limit = depth(l);
    if (limit === 0) return undefined;
  }
  return undefined;
}

/** The variable at a column, with the fields before it: `p.x` on `x`, `p` on `p`. */
export function nameAt(line: string, col: number): string | undefined {
  for (const m of line.matchAll(/[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*/g)) {
    if (col < m.index || col > m.index + m[0].length) continue;
    const rest = /^\w*/.exec(line.slice(col))![0].length;
    return line.slice(m.index, col + rest);
  }
  return undefined;
}

export function changesOf(log: string): Change[] {
  return log.split('\n').flatMap(l => { try { return l ? [JSON.parse(l) as Change] : []; } catch { return []; } });
}

/** Said of a stop, from the records up to it. */
export function stopText(changes: Change[]): string | undefined {
  const s = changes.filter(c => c.kind === 'stop').pop();
  if (!s) return undefined;
  return s.now === undefined ? `Not true: ${s.name}` : `${s.name} changed: ${s.was === undefined ? '' : `${s.was} \u2192 `}${s.now}`;
}

const ICONS = { track: 'eye', 'pause-on': 'debug-breakpoint-data', assert: 'debug-breakpoint-conditional' } as const;
const SHOWN = 500;

/** Each watch with its changes under it, the last first. */
export function watchNodes(watches: Watch[], changes: Change[]): Node[] {
  const rows = (name: string): Node[] => {
    const own = changes.filter(c => c.kind === 'change' && c.name === name);
    return own.slice(-SHOWN).reverse().map(c => ({
      label: c.now ?? '', note: `${c.was === undefined ? 'first value' : `was ${c.was}`}, line ${c.line}${c.unseen ? ', changed past what is shown' : ''}`,
      icon: 'history', at: { path: c.file, line: c.line }, tip: `${c.name}\n${c.was ?? ''} \u2192 ${c.now}\nchange ${c.n}, line ${c.line}`,
    }));
  };
  const listed = new Set(watches.map(labelOf));
  const nodes = watches.map((w): Node => {
    const label = labelOf(w), failed = changes.filter(c => c.kind === 'stop' && c.now === undefined && c.name === w.what);
    const children = w.kind === 'assert'
      ? failed.map(c => ({ label: `not true at line ${c.line}`, icon: 'error', colour: 'testing.iconFailed', at: { path: c.file, line: c.line } }))
      : rows(label);
    const note = { track: '', 'pause-on': 'pauses when it changes', assert: 'pauses where it fails' }[w.kind];
    return { label, note: [children.length ? w.kind === 'assert' ? '' : `${children[0].label}` : 'nothing yet', note].filter(Boolean).join(' \u00b7 '),
      icon: ICONS[w.kind], children, context: 'watch', data: flagOf(w) };
  });
  // The names of a condition are recorded too.
  const others = [...new Set(changes.filter(c => c.kind === 'change').map(c => c.name))].filter(n => !listed.has(n));
  return [...nodes, ...others.map((n): Node => ({ label: n, icon: 'eye', note: rows(n)[0]?.label, children: rows(n) }))];
}
