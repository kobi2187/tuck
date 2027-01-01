module _44_recursive_tree;

import rt = tuck_rt;

enum tuckˑtypeˑExprKind { Num, Neg, Add }

struct tuckˑtypeˑExpr_Num {
    long value;
}

struct tuckˑtypeˑExpr_Neg {
    rt.TuckEdge!(tuckˑtypeˑExpr) operand;
    enum tuckEdges = " operand ";
}

struct tuckˑtypeˑExpr_Add {
    rt.TuckEdge!(tuckˑtypeˑExpr) left;
    rt.TuckEdge!(tuckˑtypeˑExpr) right;
    enum tuckEdges = " left right ";
}

struct tuckˑtypeˑExpr {
    tuckˑtypeˑExprKind kind;
    union {
        tuckˑtypeˑExpr_Num tuckˑvariantˑnum;
        tuckˑtypeˑExpr_Neg tuckˑvariantˑneg;
        tuckˑtypeˑExpr_Add tuckˑvariantˑadd;
    }
    void tuckFree() {
        final switch (kind) {
        case tuckˑtypeˑExprKind.Num: rt.tuckDrop(tuckˑvariantˑnum); break;
        case tuckˑtypeˑExprKind.Neg: rt.tuckDrop(tuckˑvariantˑneg); break;
        case tuckˑtypeˑExprKind.Add: rt.tuckDrop(tuckˑvariantˑadd); break;
        }
    }
    tuckˑtypeˑExpr tuckDup() {
        tuckˑtypeˑExpr r = this;
        final switch (kind) {
        case tuckˑtypeˑExprKind.Num: r.tuckˑvariantˑnum = rt.tuckCopy(tuckˑvariantˑnum); break;
        case tuckˑtypeˑExprKind.Neg: r.tuckˑvariantˑneg = rt.tuckCopy(tuckˑvariantˑneg); break;
        case tuckˑtypeˑExprKind.Add: r.tuckˑvariantˑadd = rt.tuckCopy(tuckˑvariantˑadd); break;
        }
        return r;
    }
    bool opEquals(const tuckˑtypeˑExpr o) const {
        if (kind != o.kind) return false;
        final switch (kind) {
        case tuckˑtypeˑExprKind.Num: return tuckˑvariantˑnum == o.tuckˑvariantˑnum;
        case tuckˑtypeˑExprKind.Neg: return tuckˑvariantˑneg == o.tuckˑvariantˑneg;
        case tuckˑtypeˑExprKind.Add: return tuckˑvariantˑadd == o.tuckˑvariantˑadd;
        }
    }
}

long tuckˑfnˑeval(tuckˑtypeˑExpr e) {
    final switch (e.kind) {
    case tuckˑtypeˑExprKind.Num:
        return e.tuckˑvariantˑnum.value;
    case tuckˑtypeˑExprKind.Neg:
        return rt.tuckArith!(long, rt.OvOp.Sub, rt.OvPolicy.Trap)(0L, tuckˑfnˑeval(rt.tuckAt(e.tuckˑvariantˑneg.operand, 0L)), "int");
    case tuckˑtypeˑExprKind.Add:
        return rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(tuckˑfnˑeval(rt.tuckAt(e.tuckˑvariantˑadd.left, 0L)), tuckˑfnˑeval(rt.tuckAt(e.tuckˑvariantˑadd.right, 0L)), "int");
    }
    return typeof(return).init;
}

long tuckˑfnˑdepth(tuckˑtypeˑExpr e) {
    final switch (e.kind) {
    case tuckˑtypeˑExprKind.Num:
        return 1L;
    case tuckˑtypeˑExprKind.Neg:
        return rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(1L, tuckˑfnˑdepth(rt.tuckAt(e.tuckˑvariantˑneg.operand, 0L)), "int");
    case tuckˑtypeˑExprKind.Add:
        long tuckˑvˑl = tuckˑfnˑdepth(rt.tuckAt(e.tuckˑvariantˑadd.left, 0L));
        long tuckˑvˑr = tuckˑfnˑdepth(rt.tuckAt(e.tuckˑvariantˑadd.right, 0L));
        if ((tuckˑvˑl > tuckˑvˑr)) {
            return rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(1L, tuckˑvˑl, "int");
        }
        return rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(1L, tuckˑvˑr, "int");
    }
    return typeof(return).init;
}

long tuckˑfnˑmain() {
    tuckˑtypeˑExpr tuckˑvˑthree = tuckˑtypeˑExpr(kind: tuckˑtypeˑExprKind.Num, tuckˑvariantˑnum: tuckˑtypeˑExpr_Num(value: 3L));
    tuckˑtypeˑExpr tuckˑvˑfour = tuckˑtypeˑExpr(kind: tuckˑtypeˑExprKind.Num, tuckˑvariantˑnum: tuckˑtypeˑExpr_Num(value: 4L));
    tuckˑtypeˑExpr tuckˑvˑsum = tuckˑtypeˑExpr(kind: tuckˑtypeˑExprKind.Add, tuckˑvariantˑadd: tuckˑtypeˑExpr_Add(left: rt.tuckEdge!(tuckˑtypeˑExpr)(tuckˑvˑthree), right: rt.tuckEdge!(tuckˑtypeˑExpr)(tuckˑvˑfour)));
    tuckˑtypeˑExpr tuckˑvˑneg = tuckˑtypeˑExpr(kind: tuckˑtypeˑExprKind.Neg, tuckˑvariantˑneg: tuckˑtypeˑExpr_Neg(operand: rt.tuckEdge!(tuckˑtypeˑExpr)(rt.tuckCopy(tuckˑvˑsum))));
    tuckˑtypeˑExpr tuckˑvˑwhole = tuckˑtypeˑExpr(kind: tuckˑtypeˑExprKind.Add, tuckˑvariantˑadd: tuckˑtypeˑExpr_Add(left: rt.tuckEdge!(tuckˑtypeˑExpr)(tuckˑvˑsum), right: rt.tuckEdge!(tuckˑtypeˑExpr)(tuckˑvˑneg)));
    scope(exit) rt.tuckDrop(tuckˑvˑwhole);
    return rt.tuckArith!(long, rt.OvOp.Sub, rt.OvPolicy.Trap)(rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(tuckˑfnˑeval(tuckˑvˑwhole), tuckˑfnˑdepth(tuckˑvˑwhole), "int"), 4L, "int");
}

int main(string[] args) {
    rt.tuckSetArgs(args);
    rt.tuckLeakMark();
    auto mainRc = tuckˑfnˑmain();
    return rt.tuckLeakCheck(cast(int) mainRc);
}
