// Reports as trees. No VS Code here, so each is tested on its own.
import * as path from 'node:path';
import type { DoctorReport, EventSite, EventsReport, IsrReport, MockReport, CheckReport, TimingReport } from './reports';

export interface Node {
  label: string;
  note?: string;       // beside the label, dimmer
  tip?: string;
  icon?: string;       // a codicon's name
  colour?: string;     // a theme colour's name
  at?: { path: string; line: number; col?: number };
  children?: Node[];
  context?: string;    // `viewItem`, for its menu
  data?: string;
}

const where = (s: { path: string; line: number }) => `${path.basename(s.path)}:${s.line}`;

function grouped<T>(xs: T[], key: (x: T) => string): [string, T[]][] {
  const by = new Map<string, T[]>();
  for (const x of xs) by.set(key(x), [...(by.get(key(x)) ?? []), x]);
  return [...by];
}

export function pendingNodes(r: CheckReport): Node[] {
  return grouped(r.pending, p => p.module).map(([module, fns]) => ({
    label: module, note: `${fns.length} to write`, icon: 'file-code',
    children: fns.map(f => ({ label: f.signature, icon: 'circle-large-outline', at: f, note: `line ${f.line}` })),
  }));
}

export function mockNodes(r: MockReport): Node[] {
  return grouped(r.externs, e => e.module).map(([module, externs]) => ({
    label: module, icon: 'library',
    note: externs.some(e => e.stubbed) ? 'stubbed by --mock' : 'stays real',
    children: externs.map(e => ({
      label: e.name, note: e.signature.slice(e.name.length), at: e,
      icon: e.stubbed ? 'beaker' : 'plug',
      tip: e.stubbed ? 'Run with Mocks replaces it with a stub.' : 'The standard library\'s: Run with Mocks keeps it real.',
    })),
  }));
}

export function eventNodes(r: EventsReport): Node[] {
  const sites = (label: string, icon: string, xs: EventSite[]): Node => ({
    label, icon, note: xs.length ? String(xs.length) : 'none',
    children: xs.map(s => ({ label: s.what || where(s), note: where(s), at: s, icon: 'go-to-file' })),
  });
  return r.registries.map(reg => ({
    label: reg.name, note: where(reg.site), icon: 'symbol-event', at: reg.site,
    children: reg.events.map(e => ({
      label: e.event, note: e.payload, icon: 'zap',
      children: [sites('Raised by', 'arrow-up', e.raisers), sites('Handled by', 'arrow-down', e.handlers)],
    })),
  }));
}

export function interruptNodes(isr: IsrReport, timing: TimingReport): Node[] {
  const shared: Node[] = isr.findings.map(f => ({ label: f.message, icon: 'warning', at: f, tip: f.message }));
  const stack: Node[] = [...timing.stack].sort((a, b) => b.bytesApprox - a.bytesApprox).map(s => ({
    label: s.fn, note: `about ${s.bytesApprox} bytes`, icon: 'layers', at: s,
    children: s.callPath.length > 1 ? s.callPath.map(c => ({ label: c, icon: 'arrow-small-right' })) : undefined,
  }));
  return [
    { label: 'Shared with an interrupt, unprotected', note: String(shared.length || 'none'), icon: 'pulse', children: shared },
    { label: 'Deepest stack per fn', note: String(stack.length), icon: 'layers', children: stack },
  ];
}

export interface IfaceReport {
  exports: { name: string; symbol: string }[];
  skipped: { name: string; reason: string }[];
}
export function interfaceNodes(r: IfaceReport, file: string, text: string): Node[] {
  const lines = text.split('\n');
  const at = (name: string) => {
    const i = lines.findIndex(l => new RegExp(`^\\s*fn\\s+${name}\\b`).test(l));
    return i < 0 ? undefined : { path: file, line: i + 1 };
  };
  return [
    { label: 'Exported', note: String(r.exports.length), icon: 'export',
      children: r.exports.map(e => ({ label: e.name, note: e.symbol, icon: 'symbol-function', at: at(e.name) })) },
    { label: 'Left out', note: String(r.skipped.length), icon: 'circle-slash',
      children: r.skipped.map(e => ({ label: e.name, note: e.reason, tip: e.reason, icon: 'circle-slash', at: at(e.name) })) },
  ];
}

export function doctorNodes(r: DoctorReport): Node[] {
  const look = {
    OK: { icon: 'pass-filled', colour: 'testing.iconPassed' },
    WARN: { icon: 'warning', colour: 'list.warningForeground' },
    MISSING: { icon: 'error', colour: 'testing.iconFailed' },
  } as const;
  return grouped(r.checks, c => c.group).map(([group, checks]) => {
    const missing = checks.filter(c => c.verdict === 'MISSING').length;
    return {
      label: group, note: missing ? `${missing} missing` : 'ready', icon: missing ? 'circle-large-outline' : 'check',
      children: checks.map(c => ({
        label: c.name, note: c.verdict === 'OK' ? c.found : c.fix || c.found, ...look[c.verdict],
        tip: [c.found, c.fix && `Fix: ${c.fix}`].filter(Boolean).join('\n\n'),
        context: c.verdict !== 'OK' && c.fix ? 'fixable' : undefined, data: c.fix,
      })),
    };
  });
}

/** `adb devices -l`: each device's serial and what to call it. */
export function devicesIn(output: string): { serial: string; name: string; ready: boolean; state: string }[] {
  return output.split('\n').slice(1).flatMap(l => {
    const m = /^(\S+)\s+(device|offline|unauthorized|no permissions)\b(.*)$/.exec(l.trim());
    if (!m) return [];
    const model = /\bmodel:(\S+)/.exec(m[3])?.[1].replace(/_/g, ' ');
    return [{ serial: m[1], name: model ?? m[1], ready: m[2] === 'device', state: m[2] }];
  });
}

/** The lines of each `when NAME == "x":` block that `chosen` leaves out, from 0. */
export function leftOut(text: string, name: string, chosen: string): [number, number][] {
  const lines = text.split('\n');
  const out: [number, number][] = [];
  lines.forEach((l, i) => {
    const m = new RegExp(`^(\\s*)when\\s+${name}\\s*==\\s*"([^"]*)"\\s*:`).exec(l);
    if (!m || m[2] === chosen) return;
    let last = i;
    for (let j = i + 1; j < lines.length; j++) {
      if (lines[j].trim() === '') continue;
      if (lines[j].length - lines[j].trimStart().length <= m[1].length) break;
      last = j;
    }
    out.push([i, last]);
  });
  return out;
}
