// The JSON that `tuck` prints, as docs/json-reports.md describes it.

export interface Place { path: string; line: number; col?: number }

export interface CheckReport {
  ok: boolean;
  diagnostics: (Place & { severity: string; code: string; message: string })[];
  pending: (Place & { signature: string; module: string })[];
  narrowing: (Place & { frm: string; to: string; value: string; proven: boolean; col: number })[];
  size: (Place & { name: string; complexity: number; lines: number; overComplexity: boolean; overLines: boolean })[];
  limits: { complexity: number; lines: number };
}

export interface TestReport {
  seed: number;
  targets: (Place & { name: string; returns: string; cases: number; buildError: string; failures: string[] })[];
}

export interface EffectsReport {
  callables: (Place & { name: string; kind: string; effects: string[]; resources: string[] })[];
  facts: (Place & { name: string; handler: boolean; declared: string[]; suggest: string[] })[];
}

export interface ProtocolEntry extends Place {
  kind: 'state' | 'edge' | 'holds' | 'fn' | 'row' | 'default' | 'unsafe';
  name: string; text: string;
  type?: string; state?: string;
  from?: string; to?: string; by?: string[];
  inputs?: string[]; answer?: string; row?: number;
}
export interface ProtocolReport { entries: ProtocolEntry[] }

export interface MockReport {
  root: string;
  externs: (Place & { module: string; name: string; signature: string; stubbed: boolean })[];
}

export interface EventSite { path: string; line: number; what: string }
export interface EventsReport {
  registries: {
    name: string; module: string; site: EventSite;
    events: { event: string; payload: string; raisers: EventSite[]; handlers: EventSite[] }[];
  }[];
}

export interface TimingReport {
  stack: (Place & { fn: string; bytesApprox: number; callPath: string[] })[];
}
export interface IsrReport { findings: (Place & { code: string; message: string })[] }

export interface FramesReport {
  frames: (Place & { role: string; name: string; pauses: { line: number; col: number; what: string }[] })[];
}

export interface SystemEdge { from: string; to: string; items: string[]; lends: string[]; pending: boolean; line: number }
export interface SystemReport {
  name: string; strict: boolean; path: string; line: number;
  instances: { name: string; device: string; phase: string; hardware: string[]; interrupts: string[]; priority: number; line: number }[];
  edges: SystemEdge[]; nevers: SystemEdge[];
  chains: { path: string[]; budgetUs: number; line: number }[];
  needs: Record<string, string[]>;
  findings: (Place & { code: string; side: string; message: string })[];
}

export interface DoctorReport {
  scope: string; ready: boolean;
  checks: { group: string; name: string; verdict: 'OK' | 'WARN' | 'MISSING'; found: string; fix: string }[];
}

export interface CodeEntry { code: string; category: string; severity: string; explanation: string }
