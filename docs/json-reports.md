# Reports as JSON

`--format:json` makes a report one JSON document on stdout. The reports a build prints
beside it (PENDING, SIZE, warnings) go to stderr. `path` and `line` say where each entry
is written; lines and columns count from 1.

| Command | The document |
|---|---|
| `tuck ch FILE` | `ok`, `diagnostics`, `pending`, `shortcuts`, `policy`, `narrowing`, `size`, `limits` |
| `tuck test FILE --properties` | `seed`, `targets`: each fn with its `cases`, `failures` and `buildError`. `--cases:0` lists the targets and builds nothing. For a folder: `files`, `failed` |
| `tuck effects FILE` | `callables` (what each declares), `facts` (what each fn of FILE could promise, and `suggest`) |
| `tuck protocol FILE` | `entries`: `kind` is `state`, `edge`, `holds`, `fn`, `row`, `default` or `unsafe`. An edge has `from`, `to`, `by`; a row has `inputs`, `answer`, `row` |
| `tuck mock FILE [--from:FN]` | `root`, `externs`: `stubbed` says whether `--mock` replaces it |
| `tuck system FILE` | `instances`, `edges`, `nevers`, `chains`, `needs`, `findings` |
| `tuck frames FILE` | `frames` with their `pauses`, and what stays native |
| `tuck audit FILE --events` | `registries`, each event with its `raisers` and `handlers` |
| `tuck audit FILE --isr`, `tuck timing FILE` | as before; these have `--format:sarif` too |
| `tuck explain all` | every code with its `category`, `severity` and `explanation` |
| `tuck iface FILE --json`, `tuck droid doctor --json` | as before |

A diagnostic is `severity` (`error`, `warning`), `code` (`TK-TY05`, or empty),
`message`, `path`, `line` and `col`. When the error names no place, `line` is 0.

When FILE does not check, every `--format:json` command prints the `tuck ch` document
with `"ok": false`, and exits 1.

A format a command does not have is an error.
