// Android: `tuck droid` with its checks as a list, a device to pick, and the
// SDK's own tools (adb, the emulator) for the rest.
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import * as vscode from 'vscode';
import { devicesIn, doctorNodes, type Node } from './nodes';
import type { DoctorReport } from './reports';
import { currentFile, failed, onPath, run, terminal, tuck, tuckExe } from './tuck';
import type { Tree } from './ui';

function sdk(): string | undefined {
  const set = vscode.workspace.getConfiguration('tuck').get<string>('androidSdk');
  const usual = process.platform === 'darwin' ? path.join(os.homedir(), 'Library/Android/sdk')
    : process.platform === 'win32' ? path.join(process.env.LOCALAPPDATA ?? '', 'Android/Sdk') : path.join(os.homedir(), 'Android/Sdk');
  return [set, process.env.ANDROID_HOME, process.env.ANDROID_SDK_ROOT, usual].find(d => d && fs.existsSync(d));
}
const sdkEnv = (): Record<string, string> => { const s = sdk(); return s ? { ANDROID_HOME: s } : {}; };

/** `adb` or `emulator`: the SDK's, else the one on PATH. */
function sdkTool(name: 'adb' | 'emulator'): string | undefined {
  const exe = process.platform === 'win32' ? `${name}.exe` : name;
  const own = path.join(sdk() ?? '', name === 'adb' ? 'platform-tools' : 'emulator', exe);
  return sdk() && fs.existsSync(own) ? own : onPath(name);
}

async function needTool(name: 'adb' | 'emulator'): Promise<string | undefined> {
  const exe = sdkTool(name);
  if (exe) return exe;
  const go = await vscode.window.showErrorMessage(`Android's \`${name}\` was not found.`, 'Check This Computer');
  if (go) await vscode.commands.executeCommand('tuck.android.doctor');
  return undefined;
}

async function devices(): Promise<ReturnType<typeof devicesIn>> {
  const adb = sdkTool('adb');
  return adb ? devicesIn((await run(adb, ['devices', '-l'])).stdout) : [];
}

/** The device to use: the only one, or a pick; an emulator can be started. */
async function pickDevice(): Promise<string | undefined> {
  if (!(await needTool('adb'))) return undefined;
  const found = await devices();
  if (found.length === 1 && found[0].ready) return found[0].serial;
  const items = found.map(d => ({
    label: `$(device-mobile) ${d.name}`, serial: d.serial, ready: d.ready,
    description: d.ready ? d.serial : d.state === 'unauthorized' ? 'allow USB debugging on its screen' : d.state,
  }));
  items.push({ label: '$(vm) Start an emulator', serial: '', ready: false, description: '' });
  const got = await vscode.window.showQuickPick(items, { title: found.length ? 'Run on' : 'No device is connected' });
  if (!got) return undefined;
  if (got.serial && got.ready) return got.serial;
  if (got.serial) return void vscode.window.showWarningMessage(`${got.label.replace(/^\S+ /, '')} is not ready: ${got.description}.`);
  return startEmulator();
}

async function startEmulator(): Promise<string | undefined> {
  const exe = await needTool('emulator');
  if (!exe) return undefined;
  const names = (await run(exe, ['-list-avds'])).stdout.split('\n').map(s => s.trim()).filter(s => /^[\w.-]+$/.test(s));
  if (!names.length) return void vscode.window.showInformationMessage('No emulator is set up. Android Studio\'s Device Manager makes one.');
  const avd = names.length === 1 ? names[0] : await vscode.window.showQuickPick(names, { title: 'Emulator' });
  if (!avd) return undefined;
  const before = new Set((await devices()).map(d => d.serial));
  terminal(`Emulator ${avd}`, exe, ['-avd', avd]);
  return vscode.window.withProgress({ location: vscode.ProgressLocation.Notification, title: `Starting ${avd}`, cancellable: true }, async (_, stop) => {
    const adb = sdkTool('adb');
    for (let i = 0; i < 90 && adb && !stop.isCancellationRequested; i++) {
      await new Promise(r => setTimeout(r, 2000));
      const up = (await devices()).find(d => d.ready && !before.has(d.serial));
      if (up && (await run(adb, ['-s', up.serial, 'shell', 'getprop', 'sys.boot_completed'])).stdout.trim() === '1') return up.serial;
    }
    if (!stop.isCancellationRequested) vscode.window.showWarningMessage(`${avd} did not finish starting in three minutes.`);
    return undefined;
  });
}

const isProject = (dir: string) => fs.existsSync(path.join(dir, 'settings.gradle.kts')) && fs.existsSync(path.join(dir, 'app'));

/** The app's `.tuck`, at the root of an Android project: the open one, or found. */
async function appFile(): Promise<string | undefined> {
  const doc = vscode.window.activeTextEditor?.document;
  if (doc?.languageId === 'tuck' && isProject(path.dirname(doc.uri.fsPath))) return currentFile();
  const roots = (await vscode.workspace.findFiles('**/settings.gradle.kts', '**/{node_modules,build}/**', 50)).map(u => path.dirname(u.fsPath)).filter(isProject);
  const apps = roots.flatMap(r => fs.readdirSync(r).filter(f => f.endsWith('.tuck')).map(f => path.join(r, f)));
  if (apps.length === 0) {
    const go = await vscode.window.showInformationMessage('No Android project is open: one has an app folder and settings.gradle.kts beside its .tuck file.', 'New Project');
    if (go) await vscode.commands.executeCommand('tuck.android.new');
    return undefined;
  }
  await vscode.workspace.saveAll(false);
  if (apps.length === 1) return apps[0];
  return (await vscode.window.showQuickPick(apps.map(a => ({ label: path.basename(a), description: path.dirname(a), at: a })), { title: 'Which app' }))?.at;
}

function applicationId(root: string): string | undefined {
  const gradle = path.join(root, 'app', 'build.gradle.kts');
  return fs.existsSync(gradle) ? /applicationId\s*=\s*"([^"]+)"/.exec(fs.readFileSync(gradle, 'utf8'))?.[1] : undefined;
}

async function newProject(): Promise<void> {
  const parent = await vscode.window.showOpenDialog({ canSelectFolders: true, canSelectFiles: false, openLabel: 'Make It Here', title: 'Folder to make the project in' });
  if (!parent) return;
  const name = await vscode.window.showInputBox({ title: 'New Android project (1 of 2)', prompt: 'Its name: a folder and a Tuck module.', value: 'myapp',
    validateInput: v => (/^[a-z_][a-z0-9_]*$/.test(v) ? undefined : 'Lowercase letters, digits and _, starting with a letter.') });
  if (!name) return;
  const id = await vscode.window.showInputBox({ title: 'New Android project (2 of 2)', prompt: 'Its application id.', value: `com.example.${name}`,
    validateInput: v => (/^[A-Za-z_]\w*(\.[A-Za-z_]\w*)+$/.test(v) ? undefined : 'Two or more names with dots between them.') });
  if (!id) return;
  const dir = path.join(parent[0].fsPath, name);
  const r = await tuck(['droid', 'new', dir, `--module:${name}`, `--package:${id}`]);
  if (r.code !== 0) return failed('The project was not made.', r);
  const go = await vscode.window.showInformationMessage(`Made ${dir}.`, 'Open It', 'Open in a New Window');
  if (go) await vscode.commands.executeCommand('vscode.openFolder', vscode.Uri.file(dir), go !== 'Open It');
}

export function android(context: vscode.ExtensionContext, tree: Tree): void {
  const doctor = async () => {
    const r = await run(tuckExe(), ['droid', 'doctor', '--for:run', '--json'], undefined, sdkEnv());
    try {
      const j = JSON.parse(r.stdout) as DoctorReport;
      tree.show(doctorNodes(j), j.ready ? 'ready' : `${j.checks.filter(c => c.verdict === 'MISSING').length} missing`);
    } catch { await failed('The check did not run.', r); }
  };
  const build = async (serial?: string) => {
    const app = await appFile();
    if (!app) return;
    terminal(serial ? 'Tuck: run on device' : 'Tuck: build app', tuckExe(), ['droid', app, ...(serial ? ['--run'] : [])],
      path.dirname(app), { ...sdkEnv(), ...(serial ? { ANDROID_SERIAL: serial } : {}) });
  };
  const command = (id: string, f: (...a: never[]) => unknown) => context.subscriptions.push(vscode.commands.registerCommand(id, f));
  command('tuck.android.doctor', async () => { await vscode.commands.executeCommand('tuck.android.focus'); await doctor(); });
  command('tuck.android.new', newProject);
  command('tuck.android.build', () => build());
  command('tuck.android.run', async () => { const s = await pickDevice(); if (s) await build(s); });
  command('tuck.android.emulator', startEmulator);
  command('tuck.android.logcat', async () => {
    const app = await appFile(), id = app && applicationId(path.dirname(app));
    const serial = id && await pickDevice(), adb = sdkTool('adb');
    if (!serial || !adb) return;
    const pid = (await run(adb, ['-s', serial, 'shell', 'pidof', id])).stdout.trim();
    if (!/^\d+$/.test(pid)) return void vscode.window.showInformationMessage(`${id} is not running on that device.`);
    terminal(`Log of ${id}`, adb, ['-s', serial, 'logcat', `--pid=${pid}`]);
  });
  command('tuck.android.fix', async (n: Node) => {
    if (!n.data) return;
    const manager = /^sdkmanager\s+"([\w;.-]+)"/.exec(n.data);
    const exe = manager && (onPath('sdkmanager') ?? [path.join(sdk() ?? '', 'cmdline-tools/latest/bin/sdkmanager')].find(p => fs.existsSync(p)));
    if (manager && exe) { terminal('sdkmanager', exe, [manager[1]], undefined, sdkEnv()); return; }
    await vscode.env.clipboard.writeText(n.data);
    vscode.window.showInformationMessage(`Copied: ${n.data}`);
  });
  const mark = () => {
    const doc = vscode.window.activeTextEditor?.document;
    void vscode.commands.executeCommand('setContext', 'tuck.isAndroid', doc?.languageId === 'tuck' && isProject(path.dirname(doc.uri.fsPath)));
  };
  context.subscriptions.push(vscode.window.onDidChangeActiveTextEditor(mark));
  mark();
}
