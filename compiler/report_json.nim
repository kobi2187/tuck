# compiler/report_json.nim
#
# The JSON of the reports that were text only: `--format:json` on `effects`,
# `protocol`, `mock`, `system`, `frames` and `audit --events`. Each says what
# the text says, with the file and line of every entry. `report_format` holds
# the finding reports (JSON and SARIF) and `check_report` holds `tuck ch`'s.
import std/[json, sequtils, tables]
import ast, ast_ops, ast_query
import effect_manifest, protocol_manifest, mock_surface, event_audit, frames
import semantics, system_check, system_types, diagnostics

proc text(j: JsonNode): string = pretty(j) & "\n"

proc effectNames(ms: seq[EffectMarker]): seq[string] = ms.mapIt(effectName(it))

proc effectsJson*(rows: seq[EffectRow], facts: seq[Facts], path: string): string =
  ## Every callable's declared effects, then what each fn of `path` could promise.
  var derived = newJArray()
  for f in facts:
    derived.add %*{"name": f.name, "path": path, "line": f.line,
      "handler": f.handler, "declared": effectNames(f.declared),
      "needs": effectNames(f.needs), "pure": f.pure, "noAlloc": f.noAlloc,
      "irqSafe": f.irqSafe, "boundedDepth": f.bounded, "isolated": f.isolated,
      "suggest": effectNames(f.suggest)}
  text(%*{"callables": rows, "facts": derived})

proc protocolJson*(rows: seq[ProtocolRow]): string =
  ## One object per manifest line, with the parts of that kind of line apart.
  var entries = newJArray()
  for r in rows:
    var e = %*{"kind": r.kind, "name": r.name, "text": r.rest,
               "path": r.path, "line": r.line}
    for (k, v) in r.parts: e[k] = v
    entries.add e
  text(%*{"entries": entries})

proc mockJson*(entries: seq[MockEntry], root: string): string =
  var externs = newJArray()
  for e in entries:
    externs.add %*{"module": e.module, "name": writtenName(e.decl),
      "signature": signature(e.decl), "stubbed": e.own,
      "path": e.path, "line": e.decl.span.line}
  text(%*{"root": root, "externs": externs})

proc eventsJson*(rows: seq[RegistryRow]): string = text(%*{"registries": rows})

proc framesJson*(plan: FramePlan): string =
  var fs = newJArray()
  for f in plan.frames:
    var pauses = newJArray()
    for p in f.pauses:
      pauses.add %*{"line": p.line, "col": p.col, "what": describe(p)}
    fs.add %*{"role": $f.role, "name": f.label, "module": f.module,
              "path": f.path, "line": f.line, "pauses": pauses}
  text(%*{"frames": fs, "helpers": plan.helpers, "nativeHandlers": plan.nativeRoots,
          "nativeIo": plan.nativeIo, "frameActors": plan.frameActors,
          "staticRefusals": plan.heapReasons})

proc edgeJson(e: SysEdge): JsonNode =
  %*{"from": e.frm, "to": e.to, "items": e.items, "lends": e.lends,
     "pending": e.pending, "line": e.line}

proc systemJson*(md: SysModel): string =
  ## The declared system and every disagreement with the code.
  var parts, findings, chains = newJArray()
  for i in md.sys.instances:
    parts.add %*{"name": i.name, "device": i.device, "phase": i.phase,
      "hardware": i.hw, "interrupts": i.bindLines, "priority": i.bindPriority,
      "line": i.line}
  for f in md.found:
    findings.add %*{"code": $f.code, "side": f.side, "message": f.msg,
                    "path": f.file, "line": f.line}
  for c in md.sys.chains:
    chains.add %*{"path": c.path, "budgetUs": c.budgetUs, "line": c.line}
  text(%*{"name": md.sys.name, "strict": md.sys.strict, "path": md.sysFile,
          "line": md.sys.line, "instances": parts,
          "edges": md.sys.edges.map(edgeJson), "nevers": md.sys.nevers.map(edgeJson),
          "chains": chains, "needs": md.inferred, "findings": findings})
