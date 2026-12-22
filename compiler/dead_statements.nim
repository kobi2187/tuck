# compiler/dead_statements.nim
#
# A STATEMENT AFTER `return`, `break` OR `continue` IS REFUSED (#238, ruled
# 2026-12-22: it is the author's mistake). It never runs. Odin refuses it, Nim
# and D built it, and one that read a parameter stopped the compiler on the
# SSA mirror's invariant.
#
# Only statements of the same block: an `if` whose branches all return may
# still be followed by one, which every backend builds.
import ast, ast_ops
import diagnostics
import typecheck_util

proc checkDeadStatements*(m: Module) =
  ## Every block of every body `m` declares.
  for body in m.bodies:
    for n in body.nodes:
      if n.kind != exkBlock: continue
      for i in 0 ..< n.stmts.high:
        let word = case n.stmts[i].kind
                   of exkReturn: "return"
                   of exkBreak: "break"
                   of exkContinue: "continue"
                   else: ""
        if word != "":
          fail(dcStAfterLeave, "this statement never runs: the `" & word &
               "` above it leaves the block. Fix: delete it, or move it above " &
               "the `" & word & "`", n.stmts[i + 1].span)
