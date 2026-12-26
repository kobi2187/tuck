# `tuck.toml`: a project's settings

Some flags change what `tuck` accepts or builds. Write them once, at the root of
the project, and a terminal, CI and an editor give the same answer:

```toml
# tuck.toml
stdlib = "stdlib-project"
max-complexity = 10
max-fn-lines = 12
```

`tuck` reads the nearest `tuck.toml` at or above the folder of the file it is given.
Only that one: a file further up is not merged in. `-v` prints which one was read.

| Key | Value | The flag it stands for |
|---|---|---|
| `stdlib` | a folder, or a name `--stdlib:` knows | `--stdlib:` |
| `root` | a folder | `--root:` |
| `target` | a name | `--target:` |
| `backend` | `"nim"`, `"odin"`, `"d"`, `"c"` | `--nim`, `--odin`, `--dlang`, `--c` |
| `actors` | `"thread"`, `"single"`, `"batch"` | `--actors:` |
| `batch-count`, `batch-timeout` | a number | the same |
| `concurrency` | `"stackless"`, `"stackful"` | `--concurrency:` |
| `frames` | `"heap"`, `"static"` | `--frames:` |
| `max-complexity`, `max-fn-lines` | a number; 0 turns the limit off | the same |
| `isr-check` | `"warn"`, `"error"` | `--isr-check:` |

A folder is relative to `tuck.toml`, not to where you run `tuck`.

## What wins

Each of these overrides the ones below it:

1. A flag on the command line. `--nim` is there to pick Nim when the file names
   another backend; `--no-project` ignores the file altogether.
2. `tuck.toml`.
3. `TUCK_CONCURRENCY`, for `concurrency`.
4. The default.

A flag also takes what belongs to it: with `--actors:` the file's batch settings are
left out, and a bare-metal build (`--board:`, `--freestanding`) or a kernel module
picks its own `actors` and `concurrency`.

`tuck` prints one line, on stderr, whenever the command line turns part of the file
off: which settings, and by which flag. `--no-project` prints that the file is ignored.

## What does not go in it

What one run asks for: `--release`, `--mock`, `-o:`, `--board:`. Nor personal
choices, which are the editor's.

## The format

The part of TOML the keys above need: `key = value`, strings in `"` or `'`, whole
numbers, and `#` comments. Anything else (a table, an unknown key, a key set twice) is
an error that names its line, so a misspelled limit is never silently off.
