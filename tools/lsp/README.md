# tuck-lsp

A language server for Tuck, over stdin and stdout. It is not part of the compiler: it
imports the compiler's front end and changes none of it, and it runs `tuck ch` for its
diagnostics, so an editor and a terminal say the same thing.

```sh
nim c -d:release -o:tuck-lsp tools/lsp/tuck_lsp.nim   # beside `tuck`, whose std/ it reads
```

| File | What it does |
|---|---|
| `tuck_lsp.nim` | the messages: what the editor asks, and what it is told |
| `front.nim` | a program checked in memory from the editor's text: types, definitions, outline |
| `shadow.nim` | `tuck ch --format:json` over unsaved text, through a folder of links |
| `positions.nim` | Tuck's byte columns and the protocol's UTF-16 ones |

It answers hover, go to definition and the outline, and sends diagnostics. The checker
stops at the first error, so the server turns the fn that failed into a `pending:` stub
in its copy and checks again: each fn's first error shows.
