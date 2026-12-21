// program_eval.test.ts — smoke tests for the v0.7.6 cxlib
// evalCode / evalCodeStreaming / programDiagram surface.
// Mirrors what Phase 5.1 (lang/python/test_code_eval.py) +
// 5.2 (lang/go/cxlib/code_eval_test.go) verify for the Tier 1
// bindings, scaled down to the Tier 2 TypeScript surface.
//
// Plain assert + a tiny test-runner (no jest / vitest dependency
// to keep the install footprint small). Run via `npm test`.

import * as assert from 'node:assert/strict';
import { evalCode, evalCodeStreaming, programDiagram, version } from '../src/index';

type Test = { name: string; fn: () => void | Promise<void> };
const tests: Test[] = [];
function test(name: string, fn: () => void | Promise<void>) {
  tests.push({ name, fn });
}

test('version returns a non-empty string', () => {
  const v = version();
  assert.ok(v.length > 0, `version() should be non-empty: ${v}`);
});

test('evalCode simple find', () => {
  const input = '[doc [user [name Alice]] [user [name Bob]]]';
  const program = '[?find [user [name $n]] :yield $n]';
  const out = evalCode(input, program, 'cx');
  assert.ok(out.includes('Alice'), `out should contain Alice: ${out}`);
  assert.ok(out.includes('Bob'), `out should contain Bob: ${out}`);
});

test('evalCode default target equals text target', () => {
  const input = '[doc [user [name Alice]]]';
  const program = '[?find [user [name $n]] :yield $n]';
  const out1 = evalCode(input, program, '');
  const out2 = evalCode(input, program, 'text');
  assert.equal(out1, out2);
});

test('evalCode unknown target throws', () => {
  const input = '[doc [user [name Alice]]]';
  const program = '[?find [user [name $n]] :yield $n]';
  assert.throws(() => evalCode(input, program, 'definitely-not-a-target'));
});

test('evalCode parse error throws', () => {
  assert.throws(() => evalCode('', '[?this-directive-does-not-exist]', 'cx'));
});

test('evalCodeStreaming concat equals oneshot', () => {
  const input = '[doc [user [name Alice]] [user [name Bob]] [user [name Carol]]]';
  const program = '[?find [user [name $n]] :yield $n]';
  const oneshot = evalCode(input, program, 'cx');
  let streamed = '';
  evalCodeStreaming(input, program, (chunk) => { streamed += chunk; }, 'cx');
  assert.equal(oneshot, streamed);
});

test('evalCodeStreaming callback throw aborts', () => {
  const input = '[doc [user [name Alice]] [user [name Bob]]]';
  const program = '[?find [user [name $n]] :yield $n]';
  assert.throws(() => evalCodeStreaming(input, program, () => {
    throw new Error('user aborted');
  }, 'cx'));
});

test('programDiagram mermaid smoke', () => {
  const source = '[?find [user [name $n]] :yield $n]';
  const out = programDiagram(source, 'mermaid');
  assert.ok(out.includes('flowchart'), `output should contain 'flowchart': ${out}`);
  assert.ok(out.includes('%%cx:'), `diagram should embed source per gate-9: ${out}`);
});

test('programDiagram unsupported format throws', () => {
  const source = '[?find [user [name $n]] :yield $n]';
  assert.throws(() => programDiagram(source, 'definitely-not-a-format'));
});

(async () => {
  let passed = 0;
  let failed = 0;
  for (const t of tests) {
    try {
      await t.fn();
      passed++;
      console.log(`  ok  ${t.name}`);
    } catch (e) {
      failed++;
      console.error(`  FAIL ${t.name}`);
      console.error(`       ${e instanceof Error ? e.message : String(e)}`);
    }
  }
  console.log(`\n${passed} passed, ${failed} failed`);
  process.exit(failed > 0 ? 1 : 0);
})();
