# Debugging a Tuck program

Three things, each usable without the others:

- **Track a variable**: every change it goes through, with the line that made it.
- **Pause** when a variable changes, or where a condition stops being true.
- **Step** through the Tuck source in a debugger.

Finding where a value went wrong is then reading a list, not moving a breakpoint
back and forth until it sits on the bug.

## Track

```sh
tuck b search.tuck --track:find.low --track:find.high && out/search
```

```
search.tuck:2: find.low = 0
search.tuck:3: find.high = 6
search.tuck:10: find.high 6 -> 1
search.tuck:8: find.low 0 -> 1
```

`FN.NAME` is a variable of a fn, a task or an actor; `mod::fn.NAME` one of an imported
module. A field works too: `--track:main.p.x`. A line is printed only when the value is
different. The changes go to stderr, or as JSON lines to the file `TUCK_TRACK_LOG` names.

## Pause

| Flag | Stops |
|---|---|
| `--pause-on:FN.NAME` | each time the variable changes. Its first value is not a change |
| `--assert:FN:CONDITION` | where the condition stops being true. It is a Tuck condition over the fn's variables: `'--assert:find:low <= high'` |

A condition is asked after each statement that writes one of its variables, so in a loop
it stops in the very turn that broke it. Its variables are tracked too.

Under a debugger the program pauses there and can go on. Without one it ends with exit
code 1, after printing the changes that led to it:

```sh
tuck b search.tuck '--assert:find:high - low > 1' && out/search
```

## Step

`--debug` builds for a debugger: breakpoints and steps are on `.tuck` lines, nothing is
optimised, and a failed run-time check pauses at its line. The three flags above imply it.

```sh
tuck b search.tuck --debug && gdb out/search     # or lldb: break search.tuck:8
```

In a terminal the names are the compiler's (`tuckXCBX91vXCBX91low__1` is `low`). The VS
Code extension shows Tuck's names and values: `editors/vscode/README.md`.

## Other tools

A `--debug` build names Tuck lines in its symbols, so tools that know nothing of Tuck
report them. Tried on Linux with the Nim backend:

| Question | Command |
|---|---|
| A bad read or write | `valgrind out/app` |
| Which lines cost most, counted in instructions | `valgrind --tool=callgrind out/app`, then `callgrind_annotate callgrind.out.*` |
| Where the time goes | `perf record -g out/app`, then `perf report` |
| How long it takes, over many runs | `hyperfine -N out/app` |
| Its system calls | `strace -c out/app` |

- `--debug` turns optimisation off. For times that matter, build with `--release`.
- `valgrind --tool=helgrind` does not know locks made of atomics, which mailboxes use, so
  it reports races in `tuck_rt::acquire`, `enqueue` and `tuckNotifySend` that are none.
- `rr` needs the processor's hardware counters, which many virtual machines hide. Where
  `perf stat -e cycles` says "not supported", `rr record` will not start.

## Limits

- `--debug` is for the Nim and C backends, and the other three for Nim only. None goes
  with `--release`, a board or a kernel target.
- A tracked list shows its first 16 items and a value its first 240 characters. A change
  past them is still found, and marked "changed past what is shown".
- Tracking follows the statements that write the variable: an assignment, a call that
  takes it as `[writes: ...]` or as its `self`. A write by foreign code is not seen.
- `--debug` runs tasks as coroutines (`--concurrency:stackful`), so that a stopped task
  has a stack to show.
