// What needs no editor: tuck.toml edits, reports as trees, reports as pages.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { byteOf, enumsIn, plainFrame, plainName, plainType, toC } from '../src/dap';
import { changesOf, flagOf, nameAt, ownerAt, stopText, watchNodes } from '../src/watches';
import { devicesIn, doctorNodes, eventNodes, leftOut, mockNodes } from '../src/nodes';
import { changesIn, codesPage, columns, hostRuns, comparePage, protocolPage, systemPage } from '../src/pages';
import { getKey, setKey } from '../src/toml';

test('a key is read, whatever quotes it is in', () => {
  assert.equal(getKey('# x\nstdlib = "a"  # why\nmax-complexity = 7\n', 'stdlib'), 'a');
  assert.equal(getKey("target = 'blue'\n", 'target'), 'blue');
  assert.equal(getKey('max-complexity = 7', 'max-complexity'), '7');
  assert.equal(getKey('# stdlib = "a"\n', 'stdlib'), undefined);
});

test('setting a key keeps every other line and its own comment', () => {
  const text = '# the team\nmax-complexity = 7  # strict\nbackend = "c"\n';
  assert.equal(setKey(text, 'max-complexity', 9), '# the team\nmax-complexity = 9  # strict\nbackend = "c"\n');
  assert.equal(setKey(text, 'backend', undefined), '# the team\nmax-complexity = 7  # strict\n');
  assert.equal(setKey('backend = "c"', 'target', 'blue'), 'backend = "c"\ntarget = "blue"\n');
  assert.equal(setKey('', 'stdlib', 'C:\\lib'), "stdlib = 'C:\\lib'\n");
  assert.equal(setKey('target = "a"\n', 'target', '$1$&'), 'target = "$1$&"\n');
});

test('adb\'s list: a phone, one that has not allowed debugging, none', () => {
  const d = devicesIn('List of devices attached\nR5CT   device usb:1 product:x model:SM_S911B device:dm1q\nabc unauthorized usb:2\n\n');
  assert.deepEqual(d.map(x => [x.serial, x.name, x.ready]), [['R5CT', 'SM S911B', true], ['abc', 'abc', false]]);
  assert.deepEqual(devicesIn('List of devices attached\n\n'), []);
});

test('the doctor\'s checks: a missing one offers its fix', () => {
  const [g] = doctorNodes({ scope: 'run', ready: false, checks: [
    { group: 'NDK', name: 'NDK', verdict: 'MISSING', found: 'none', fix: 'sdkmanager "ndk;27"' },
    { group: 'NDK', name: 'clang', verdict: 'OK', found: '18', fix: '' }] });
  assert.equal(g.note, '1 missing');
  assert.deepEqual(g.children!.map(c => [c.context, c.data]), [['fixable', 'sdkmanager "ndk;27"'], [undefined, '']]);
});

test('mocks say which are stubbed; events lead to both sides', () => {
  const m = mockNodes({ root: '', externs: [
    { module: 'app', name: 'read', signature: 'read() -> int', stubbed: true, path: '/a', line: 2 },
    { module: 'io', name: 'say', signature: 'say()', stubbed: false, path: '/b', line: 3 }] });
  assert.deepEqual(m.map(x => x.note), ['stubbed by --mock', 'stays real']);
  const site = { path: '/a/x.tuck', line: 4, what: 'ring' };
  const [r] = eventNodes({ registries: [{ name: 'R', module: 'x', site, events: [{ event: 'E', payload: '', raisers: [site], handlers: [] }] }] });
  assert.deepEqual(r.children![0].children!.map(c => [c.label, c.note]), [['Raised by', '1'], ['Handled by', 'none']]);
});

test('blocks a target leaves out', () => {
  const text = 'when TARGET == "a":\n  fn x() -> int:\n\n    return 1\n\nwhen TARGET == "b":\n  fn y() -> int:\n    return 1\nfn main():';
  assert.deepEqual(leftOut(text, 'TARGET', 'b'), [[0, 3]]);
  assert.deepEqual(leftOut(text, 'TARGET', ''), [[0, 3], [5, 7]]);
});

test('a state diagram puts each state after the one that reaches it, cycles included', () => {
  const box = (id: string) => ({ id, title: id });
  const c = columns(['A', 'B', 'C', 'D'].map(box), [{ from: 'A', to: 'B' }, { from: 'B', to: 'C' }, { from: 'C', to: 'A' }]);
  assert.deepEqual([...c], [['A', 0], ['B', 1], ['C', 2], ['D', 0]].sort((x, y) => [...c.keys()].indexOf(x[0] as string) - [...c.keys()].indexOf(y[0] as string)));
});

const entry = (e: object) => ({ path: '/p/a.tuck', line: 1, name: 'a.T', text: '', kind: 'state', ...e }) as never;

test('the protocol page: links, the catch-all marked, changes, nothing unescaped', () => {
  const r = { entries: [
    entry({ name: 'a.T.On', type: 'a.T', state: 'On', text: '{x: Seq<int>}' }),
    entry({ name: 'a.T.Off', type: 'a.T', state: 'Off', text: '{}' }),
    entry({ kind: 'edge', from: 'On', to: 'Off', by: ['stop'], text: 'On -> Off: stop' }),
    entry({ kind: 'fn', name: 'a.stop', line: 9, text: '({t: T.On})' }),
    entry({ kind: 'default', name: 'a.pick', inputs: ['hi', '<b>'], answer: 'Drop', row: 3 })] };
  const html = protocolPage(r, changesIn('protocol manifest changed\n  + edge    a.T  On -> Off: stop\n  - row a.x\n'));
  assert.match(html, /data-line="9">stop</);           // an edge opens the fn that makes it
  assert.match(html, /class="edge new"/);
  assert.match(html, /1 answered only by the catch-all/);
  assert.ok(!html.includes('<b>') && html.includes('Seq&lt;int&gt;'));
  assert.match(protocolPage({ entries: [] }), /No type here/);
});

test('the system page suggests only the edges that are not declared', () => {
  const edge = (from: string, to: string, items: string[]) => ({ from, to, items, lends: [], pending: false, line: 1 });
  const part = (name: string) => ({ name, device: 'D', phase: '', hardware: [], interrupts: [], priority: -1, line: 1 });
  const html = systemPage({ name: 'S', strict: false, path: '/s', line: 1, instances: [part('a'), part('b')],
    edges: [edge('a', 'b', ['go'])], nevers: [], chains: [], findings: [], needs: { 'a -> b': ['go'], 'b -> a': ['back'] } });
  assert.match(html, /data-copy="b -&gt; a: back"/);
  assert.ok(!html.includes('data-copy="a -&gt; b'));
});

test('the backends side by side: only a line that differs is marked', () => {
  const runs = hostRuns('=== nim: build ===\nbuilt x\n=== nim: run ===\nhi\n1\nnim exit: 0\nSKIP odin: compiler not found\n=== c: build ===\n=== c: run ===\nhi\n2\nc exit: 3\n');
  assert.deepEqual(runs, [{ backend: 'nim', status: 'exit 0', lines: ['hi', '1'] }, { backend: 'c', status: 'exit 3', lines: ['hi', '2'] }]);
  assert.match(comparePage(runs), /1 line differs/);
});

test('the codes page has an entry per code', () => {
  assert.equal(codesPage([{ code: 'TK-A1', category: 'Type', severity: 'Error', explanation: 'x' }]).split('<article').length, 2);
});

test('the debugger\'s names, types and bytes as Tuck has them', () => {
  assert.deepEqual(['tuckXCBX91vXCBX91total__1', 'tuckXCBX91vXCBX91my_var__12', 'n_p0', 'nimErr_', 'T9_', 'result'].map(plainName),
    ['total', 'my_var', 'n', undefined, undefined, undefined]);
  assert.deepEqual(['two::tuckXCBX91fnXCBX91twice_(int)', '_ZN4task25tuckXCBX91taskXCBX91tick_E3int'].map(plainFrame), ['twice', 'tick']);
  assert.deepEqual(['NI', 'NimStringDesc *', 'tyEnum_tuckXCBX91typeXCBX91Mode___WjvFW9c', 'tySequence__qw *'].map(plainType), ['int', 'str', 'Mode', 'Seq']);
  assert.deepEqual(["'\\x01'", "'\\0'", "'A'", "'\\t'", '300'].map(byteOf), [1, 0, 65, 9, 300]);
  const e = enumsIn('type tuck\u02D1type\u02D1Mode* = enum Off, On = 4, Last\n');
  assert.deepEqual([...e.get('Mode')!], [[0, 'Off'], [4, 'On'], [5, 'Last']]);
});

test('a Tuck expression for the debugger: only names of the frame change', () => {
  const v = (name: string, type: string) => [name, { name: `m_${name}`, value: '', type, variablesReference: 0 }] as const;
  const names = new Map([v('xs', 'tySequence__a *'), v('p', 'tyObject_P__b'), v('x', 'NI *'), v('n', 'NI')]);
  assert.equal(toC('xs[n] > p.n and x != 0 or "n" == s', names), 'm_xs->data[m_n] > m_p.n && (*m_x) != 0 || "n" == s');
  assert.equal(toC('xs.len', names), '(m_xs ? m_xs->Sup.len : 0)');
});

test('the code a line belongs to, and the variable at a column', () => {
  const lines = ['actor Door:', '  count: int = 0', '', '  on open({n: int}):', '    count += n', '', 'object Box:', '  fn grow({self: Self}):',
    '    let p = 1', 'fn main() -> int:', '', '  for i in 0 .. 3:', '    q.x = i', 'type T:', '  x: int'];
  assert.deepEqual([4, 1, 8, 12, 10, 9, 14].map(i => ownerAt(lines, i)), ['Door', 'Door', 'grow', 'main', 'main', 'main', undefined]);
  assert.deepEqual([4, 5, 6, 7].map(c => nameAt('    q.x = i', c)), ['q', 'q', 'q.x', 'q.x']);
  assert.equal(nameAt('  1 + ', 5), undefined);
});

test('tracked values: each change under its name, the last first; a stop in words', () => {
  const log = '{"kind":"change","n":1,"file":"/a.tuck","line":2,"name":"main.low","now":"0"}\n' +
    '{"kind":"change","n":2,"file":"/a.tuck","line":5,"name":"main.low","was":"0","now":"3"}\n{"kind":"stop","n":2,"file":"/a.tuck","line":5,"name":"low < 3"}\n{"kin';
  const cs = changesOf(log);
  assert.equal(cs.length, 3);
  assert.equal(stopText(cs), 'Not true: low < 3');
  const ws = [{ kind: 'pause-on', owner: 'main', what: 'low' }, { kind: 'assert', owner: 'main', what: 'low < 3' }] as const;
  assert.deepEqual(ws.map(flagOf), ['--pause-on:main.low', '--assert:main:low < 3']);
  const [low, cond] = watchNodes([...ws], cs);
  assert.deepEqual(low.children!.map(c => [c.label, c.at!.line]), [['3', 5], ['0', 2]]);
  assert.equal(cond.children![0].label, 'not true at line 5');
  assert.equal(watchNodes([], cs)[0].label, 'main.low');
});
