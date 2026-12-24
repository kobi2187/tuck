#!/usr/bin/env python3
"""Nim, Odin, D and C against each other: how fast a program runs, and how fast
it builds. The programs are benches/game's; SCORES.md is the ledger.

    benches/compare.py run   [PROGRAM...]   --release, against the C references
    benches/compare.py dev   [PROGRAM...]   the default (iteration) build
    benches/compare.py build [PROGRAM...]   build times, from scratch and after an edit

Builds for `run` and `dev` go in parallel. Everything timed runs alone, best of
three. A program whose output differs from its reference's is WRONG, not timed.
TUCK names the compiler to use (default ./tuck; build it with -d:release, since
its own time is part of what `build` measures).
"""
import math, os, re, shutil, subprocess, sys, tempfile, threading, time
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GAME = os.path.join(ROOT, "benches", "game")
TUCK = os.environ.get("TUCK", os.path.join(ROOT, "tuck"))
OUT = os.path.join(tempfile.gettempdir(), "tuck-compare")
LIMIT = 60                      # seconds one run may take

# column: flags, what the binary's name ends with, TUCK_CC
RELEASE = {"Nim": ([], "", None), "Odin": (["--odin"], "_odin", None),
           "D": (["--dlang"], "_d", None), "C": (["--c"], "_c", None)}
DEV = dict(RELEASE)
del DEV["C"]
DEV["C tcc"] = (["--c"], "_c", "tcc")
DEV["C clang -O0"] = (["--c"], "_c", "clang")


def build(src, out, spec, release):
    flags, suffix, cc = spec
    env = dict(os.environ)
    env.pop("TUCK_NIMCACHE", None)          # from scratch means from scratch
    if cc: env["TUCK_CC"] = cc
    cmd = [TUCK, "b", src, "--max-fn-lines:0", "--max-complexity:0",
           "--stdlib:stdlib-project", "--root:" + ROOT, "-o:" + out] + flags
    if release: cmd.append("--release")
    t = time.perf_counter()
    r = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True)
    took = time.perf_counter() - t
    exe = os.path.join(out, os.path.basename(src)[:-5] + suffix)
    ok = r.returncode == 0 and os.path.exists(exe)
    if not ok: sys.stderr.write(f"{src} {flags}: build failed\n{(r.stdout + r.stderr)[-600:]}\n")
    return (exe if ok else None), took


def output(exe, arg):
    try: r = subprocess.run([exe, arg], capture_output=True, timeout=LIMIT)
    except subprocess.TimeoutExpired: return None
    return (r.returncode, r.stdout)


def best(exe, arg, times=3):
    got = None
    for _ in range(times):
        # Not run(timeout=): that polls for the end, 50 ms apart.
        t = time.perf_counter()
        child = subprocess.Popen([exe, arg], stdout=subprocess.DEVNULL)
        late = threading.Timer(LIMIT, child.kill); late.start()
        code = child.wait()
        t = time.perf_counter() - t
        late.cancel()
        if code < 0: return got or math.inf
        got = t if got is None else min(got, t)
    return got


def geomean(xs):
    return math.exp(sum(map(math.log, xs)) / len(xs)) if xs else math.nan


def table(head, rows):
    print("| " + " | ".join(head) + " |")
    print("|" + "---|" * len(head))
    for r in rows: print("| " + " | ".join(r) + " |")


def speed(progs, columns, release):
    refs = {"gcc -O2": "gcc", "clang -O2": "clang"} if release else {"gcc -O2": "gcc"}
    def one(job):
        p, col = job
        d = os.path.join(OUT, "r" if release else "d", p, re.sub(r"\W", "", col))
        shutil.rmtree(d, ignore_errors=True); os.makedirs(d)
        if col in refs:
            exe = os.path.join(d, "ref")
            subprocess.run([refs[col], "-O2", "-o", exe, f"{GAME}/{p}/{p}.c", "-lm"], check=True)
            return job, exe
        return job, build(f"{GAME}/{p}/{p}.tuck", d, columns[col], release)[0]
    jobs = [(p, c) for p in progs for c in [*refs, *columns]]
    with ThreadPoolExecutor(os.cpu_count()) as pool: exes = dict(pool.map(one, jobs))
    ratios = {c: [] for c in [*refs, *columns]}
    rows, ref0 = [], next(iter(refs))
    for p in progs:
        big, small = open(f"{GAME}/{p}/size").read().split()[:2]
        want = output(exes[p, ref0], small)
        base = best(exes[p, ref0], big)
        row = [p]
        for c in [*refs, *columns]:
            exe = exes[p, c]
            if exe is None: row.append("build failed"); continue
            if output(exe, small) != want: row.append("WRONG"); continue
            t = base if c == ref0 else best(exe, big, 3 if release else 1)
            if t == math.inf: row.append(f"> {LIMIT} s"); continue
            ratios[c].append(t / base)
            row.append(f"{t:.3f}" if c == ref0 else f"{t:.3f} ({t / base:.2f}x)")
        rows.append(row)
        print(" ".join(row), file=sys.stderr, flush=True)
    rows.append(["**geometric mean**"] + [f"**{geomean(ratios[c]):.2f}x**" for c in ratios])
    table(["program", *ratios], rows)



def edited(src, n):
    """The program with one more statement in main: a real change to its code."""
    text = open(src).read()
    return re.sub(r"(?m)^(fn main\(.*:\s*)$", rf"\1\n  {n} echo", text, count=1)


def builds(progs):
    rows = []
    kinds = [("dev", c, DEV[c], False) for c in DEV] + [("--release", c, RELEASE[c], True) for c in RELEASE]
    for p in progs:
        lines = sum(1 for l in open(f"{GAME}/{p}/{p}.tuck") if l.strip())
        front = []
        small = open(f"{GAME}/{p}/size").read().split()[1]
        for _ in range(3):
            t = time.perf_counter()
            subprocess.run([TUCK, "ch", f"{GAME}/{p}/{p}.tuck", "--max-fn-lines:0", "--max-complexity:0",
                            "--stdlib:stdlib-project", "--root:" + ROOT], cwd=ROOT, capture_output=True)
            front.append(time.perf_counter() - t)
        for mode, col, spec, release in kinds:
            cold, warm = [], []
            for turn in range(3 if not release else 2):
                d = os.path.join(OUT, "b"); shutil.rmtree(d, ignore_errors=True); os.makedirs(d)
                src = os.path.join(d, p + ".tuck")
                for f in os.listdir(f"{GAME}/{p}"):
                    if f.endswith(".tuck"): shutil.copy(f"{GAME}/{p}/{f}", d)
                exe, t = build(src, os.path.join(d, "o"), spec, release)
                if exe is None: break
                cold.append(t)
                text = edited(src, 1000 + turn)
                with open(src, "w") as f: f.write(text)
                exe, t = build(src, os.path.join(d, "o"), spec, release)
                if exe and output(exe, small)[1].startswith(b"%d\n" % (1000 + turn)): warm.append(t)
            ms = lambda ts: f"{min(ts) * 1000:.0f}" if ts else "failed"
            rows.append([p, str(lines), f"{min(front) * 1000:.0f}", mode, col, ms(cold), ms(warm)])
            print(" ".join(rows[-1]), file=sys.stderr, flush=True)
    table(["program", "lines", "check, ms", "build", "backend", "from scratch, ms", "after an edit, ms"], rows)


def main():
    what, progs = sys.argv[1] if len(sys.argv) > 1 else "run", sys.argv[2:]
    if what == "build":
        builds(progs or ["fib", "richards", "jsonparse", "pidigits"])
    elif what in ("run", "dev"):
        every = sorted(d for d in os.listdir(GAME) if os.path.exists(f"{GAME}/{d}/size"))
        speed(progs or every, RELEASE if what == "run" else DEV, what == "run")
    else: sys.exit(__doc__)


main()
