// The extension in a real VS Code, over a copy of the sample project.
// TUCK_VSCODE_SHOTS=DIR also keeps the pages it drew, as HTML.
import { runTests } from '@vscode/test-electron';
import { cpSync, mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
const here = path.dirname(import.meta.dirname);
const work = path.join(mkdtempSync(path.join(tmpdir(), 'tuck-editor-')), 'sample');
cpSync(path.join(here, 'test/sample'), work, { recursive: true });
await runTests({
  extensionDevelopmentPath: here,
  extensionTestsPath: path.join(here, 'dist/editor.js'),
  launchArgs: [work, '--disable-extensions', '--disable-workspace-trust', ...(process.getuid?.() === 0 ? ['--no-sandbox', `--user-data-dir=${path.dirname(work)}/user`] : [])],
  extensionTestsEnv: { TUCK: path.resolve(here, '../../tuck') },
});
