# Tuck for VS Code

Errors as you type, hover, go to definition, an outline, and a view for each of Tuck's
own features. It never reads Tuck itself: `tuck-lsp` and the JSON reports of `tuck`
(`docs/json-reports.md`) say what a program means, and this draws it.

## Install

From the repository's root, with Nim and Node 20 or later:

```sh
nim c -d:release -o:tuck tuck.nim
nim c -d:release -o:tuck-lsp tools/lsp/tuck_lsp.nim
cd editors/vscode && npm ci && npm run package
code --install-extension tuck-0.1.0.vsix
```

If `tuck` is not on PATH, set `tuck.path`. `tuck-lsp` is looked for beside it.

## What is there

| Where | What |
|---|---|
| In the code | Errors with their explanation on hover; marks on `pending:` fns, casts the compiler could not prove, and pauses; `when TARGET` and `when STDLIB` blocks left out are dimmed |
| Above a fn | Run and Run with Mocks on `main`; a size over the limit; markers the fn could promise, added by choosing them |
| Status bar | The project's backend, standard library and target. The picker writes `tuck.toml`, so `tuck` in a terminal does the same |
| Tuck side bar | Pending work, mocks, events, interrupts and stack, the C interface, Android |
| Test Explorer | Each fn that `tuck test --properties` tests, and a run with the same seed |
| Pages | Protocols and decision tables, the `system`, the error codes, the backends compared |
| Commands | Simulate on a board, decode a crash, show the emitted code, generate bindings, import a C header or an SVD file |

Reports are of the saved file. Only errors, hover, definitions and the outline follow
unsaved text.

## Android

"Tuck Android" needs a project made by `tuck droid new` (or New Project).
Check This Computer lists what is missing, each with its fix. Run on a Device
builds the app, sends it with the SDK's `adb` to the phone or emulator you pick, and
follows its log. The SDK is found by `ANDROID_HOME`, its usual folder, or
`tuck.androidSdk`.

## Work on it

`npm run build`, `npm test` (no editor needed), `npm run test:editor` (downloads VS Code;
on a machine with no screen, `xvfb-run -a npm run test:editor`). `src/toml.ts`,
`src/nodes.ts` and `src/pages.ts` import no VS Code, so the first kind of test covers them.
