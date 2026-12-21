// scripts/test_playground_primer.mjs — the playground PRIMER gate (PLAY-1).
//
// WHAT IT ASSERTS, in headless Chrome against a served docroot — the staged
// preview (dist/playground-preview/, `make build-playground`), or with
// CX_PLAYGROUND_ROOT=site the assembled site `make site` builds, which is
// what the Site workflow uploads to cxhome.org:
//
//   (1) the ENGINE LOADS: the page's cxlib becomes ready on the JSPI bundle
//       (browser_harness.mjs asserts which bundle) — cxhome.org answered 404
//       for wasm/cxlib.js before PLAY-1, and the page loaded with no engine;
//   (2) the page PRINTS ON LOAD: with no link, the first code example is
//       loaded and run, and its answer is the fixture's recorded answer;
//   (3) the picker is the PRIMER: the page's examples are the file the tree
//       generates (scripts/gen_guide/playground/playground.primer.js, byte
//       for byte), each picker option names its fixture id, and the fixture
//       strip names the id and the suite;
//   (4) every primer example, loaded THROUGH THE PAGE'S OWN CONTROLS (its
//       reading tab, then the picker's `change`), answers what its fixture
//       records — exact, or by the fixture's CXER code for a recorded
//       refusal — unless the fixture itself says the browser cannot run it
//       (`runnable: false`: program arguments, an XML input), which is
//       counted and named, never graded as a pass;
//   (5) the READINGS are the page's own reading tabs (PLAY-3: data and
//       code — read from the page, never a list of this file's), every
//       primer example's reading is one of them and every tab holds a
//       primer example: Data shows the document editor alone; Code shows
//       the program editor, and the document editor beside it exactly when
//       the example reads a real document (PLAY-3's former query);
//   (6) an ERROR IS A VALUE: a program the engine refuses prints an
//       `[err …]` value in the CX pane, projected to JSON too — never an
//       empty pane or a crash banner alone;
//   (8) the DATASET BOX (cx-private#2026): a cx pivots query over each sample
//       table and a pasted CSV answers its recorded table on the Table tab;
//       an unbound $data is an error value; a bad CSV names its row; a sample
//       travels in the share link, a pasted CSV does not;
//   (7) SHARE-BY-URL round-trips: edited text shared from the Data
//       reading, from the Code reading, and from a Code example that reads
//       a document reopens, from the link alone, as the same reading and
//       the same text in every editor that reading shows.
//
// Exit 0 iff all hold; 1 on any failure; 2 on a setup problem (no staged
// docroot, no Chromium-family browser) — never a silent skip.
//
// Usage: node scripts/test_playground_primer.mjs [--verbose]
//   CX_PLAYGROUND_ROOT=<dir>  the docroot to serve (default dist/playground-preview)
//   CX_CHROME=<browser>       CX_BIN=<cx that runs scripts/serve_static.cx>
//   PRIMER_GATE_DEADLINE=<s>  whole-run bound (default 600)

import { readFileSync, existsSync } from 'node:fs';
import { resolve, join } from 'node:path';
import { createHarness, PREVIEW, PLAYGROUND, ROOT } from './playground-gate/browser_harness.mjs';

const VERBOSE = process.argv.includes('--verbose');
const DOCROOT = PREVIEW;   // CX_PLAYGROUND_ROOT, read by the harness
const DEADLINE = 1000 * Number(process.env.PRIMER_GATE_DEADLINE || 600);
const H = createHarness({ label: 'playground-primer', deadlineMs: DEADLINE });

const failures = [];
const fail = (m) => { failures.push(m); console.log(`  FAIL ${m}`); };

// (3, first half) the served examples file IS the tree's generated file.
const served = join(DOCROOT, 'playground/playground.primer.js');
if (!existsSync(served)) H.setupFail(`${served} is not staged.`, 'make build-playground, or make site');
const treeFile = readFileSync(resolve(PLAYGROUND, 'playground.primer.js'), 'utf8');
for (const f of ['playground.primer.js', 'playground.js', 'playground.css']) {
  const s = join(DOCROOT, 'playground', f);
  if (!existsSync(s) || readFileSync(s, 'utf8') !== readFileSync(resolve(PLAYGROUND, f), 'utf8')) {
    H.setupFail(`the served ${s.replace(ROOT + '/', '')} is not scripts/gen_guide/playground/${f} — the docroot is stale`,
                'rebuild it (make guide / make build-playground / make site)');
  }
}
const fakeWindow = {};
new Function('window', treeFile)(fakeWindow);
const EXAMPLES = ((fakeWindow.cxPlaygroundPrimer || {}).examples) || [];
if (EXAMPLES.length === 0) H.setupFail('playground.primer.js yields no examples.', 'make docs');

const { evalJs, close } = await H.bootPage({
  portBase: 9990, cdpBase: 10300, needNative: false, verbose: VERBOSE, root: DOCROOT,
});
console.log(`[playground-primer] docroot:  ${DOCROOT.replace(ROOT + '/', '')}`);
console.log(`[playground-primer] examples: ${EXAMPLES.length}\n`);

// The page's visible state, read through the DOM a reader sees. A read
// that lands mid-reload (the page restarts its engine by reloading itself)
// is retried rather than failed.
const state = () => evalJs(`JSON.stringify({
  reading: document.body.dataset.reading,
  pick: document.getElementById('cxp-pick').value,
  cx: document.getElementById('cxp-out-cx').querySelector('code').dataset.raw || '',
  json: document.getElementById('cxp-out-json').querySelector('code').dataset.raw || '',
  match: document.getElementById('cxp-verdict').dataset.match || '',
  fixture: document.getElementById('cxp-fixture').textContent,
  doc: document.getElementById('cxp-doc').value,
  prog: document.getElementById('cxp-input').value,
  docHidden: document.getElementById('cxp-doc-block').hidden,
  progHidden: document.getElementById('cxp-prog-block').hidden,
  running: document.getElementById('cxp-run').classList.contains('is-running'),
  ready: !!(globalThis.cxlib && document.body.dataset.ran),
  restarts: Number(sessionStorage.getItem('cxp.restarts') || 0),
  hash: location.hash,
})`, 20000).then(JSON.parse);
async function waitFor(pred, what) {
  let last = null;
  for (let i = 0; i < 1200; i++) {
    H.checkDeadline(what);
    try {
      last = await state();
      if (last.ready && !last.running && pred(last)) return last;
    } catch (_) { /* the page is reloading */ }
    await new Promise(r => setTimeout(r, 100));
  }
  throw new Error(`the page never reached: ${what} (last: ${JSON.stringify(last).slice(0, 300)})`);
}
// A primer example "reads a document" by the page's own rule
// (playground.js updateDocVisibility): a code example whose document is
// real text, not blank, keeps the document editor shown beside the program.
const readsDoc = (e) => Boolean(e.doc && e.doc.trim() !== '');
// Open one example through the page's own controls: its reading tab, then
// the picker's `change` — the two things a reader does. An example whose
// reading has no tab on the page is a FAIL by name (never a TypeError).
async function open(e) {
  const tabbed = await evalJs(`(() => {
    const tab = document.querySelector(${JSON.stringify(`.cxp-reading-tab[data-reading="${e.reading}"]`)});
    if (!tab) return 'no-tab';
    tab.click();
    const pick = document.getElementById('cxp-pick');
    pick.value = ${JSON.stringify(`primer:${e.id}`)};
    pick.dispatchEvent(new Event('change', { bubbles: true }));
    return 'ok';
  })()`, 20000);
  if (tabbed === 'no-tab') { fail(`${e.id}: the page has no ${e.reading} reading tab to open it through`); return null; }
  return waitFor(s => s.pick === `primer:${e.id}` && s.match !== '', `the answer for ${e.id}`);
}

// (2) prints on load — an ANSWER, not a refusal: the page opens on the first
// code example a reader should write and the engine runs (not the wrong
// half of an anti-pattern pair, not terminal-only, not marked wasm-unsupported,
// and not a fixture whose recorded answer is itself an [err …] value).
{
  const opening = (e) => e.reading === 'code' && e.role !== 'wrong' && e.runnable !== false
    && !(typeof e.wasmUnsupported === 'string' && e.wasmUnsupported.trim())
    && !/^\s*\[err\b/.test(e.expected || '');
  const first = EXAMPLES.find(opening) || { id: '(none)', n: 0, expected: '' };
  if (first.id === '(none)') fail('no primer code example qualifies to open the page (every one is a wrong half, terminal-only, unsupported or an [err] answer)');
  const s = await waitFor(s => s.match !== '', 'the first run');
  const before = failures.length;
  if (s.pick !== `primer:${first.id}`) fail(`on load the picker holds ${s.pick}, expected the first code example a reader should write, primer:${first.id}`);
  if (!s.cx.trim()) fail('on load the CX pane is empty — the page did not print an answer');
  if (/^\s*\[err\b/.test(s.cx)) fail(`on load the page printed a refusal, not an answer: ${s.cx.split('\n')[0]}`);
  if (s.match !== 'yes') fail(`on load ${first.id} answered ${JSON.stringify(s.cx)}; the fixture records ${JSON.stringify(first.expected)}`);
  else if (failures.length === before) console.log(`  ok   prints on load: [${first.n}] ${first.id} → ${s.cx.split('\n')[0]}`);
}

// (5, first half) the readings are the page's own tabs (PLAY-3: data and
// code), read from the page; every primer example's reading is one of
// them and every tab holds at least one primer example.
const READINGS = JSON.parse(await evalJs(`JSON.stringify(
  [...document.querySelectorAll('.cxp-reading-tab')].map(t => t.dataset.reading || ''))`, 20000));
{
  const before = failures.length;
  if (READINGS.length === 0) fail('the page has no reading tabs');
  if (new Set(READINGS).size !== READINGS.length) fail(`the page's reading tabs repeat a reading: ${JSON.stringify(READINGS)}`);
  const exampleReadings = [...new Set(EXAMPLES.map(e => e.reading))];
  for (const r of exampleReadings) {
    if (!READINGS.includes(r)) fail(`primer examples are filed under the ${JSON.stringify(r)} reading, which has no tab on the page (tabs: ${READINGS.join(', ')})`);
  }
  for (const r of READINGS) {
    if (!exampleReadings.includes(r)) fail(`the page's ${JSON.stringify(r)} reading tab holds no primer example`);
  }
  // The page's "reads a document" rule (readsDoc, the document shown beside
  // the program and bound as $doc) must agree with the fixture's OWN
  // invocation: a code fixture graded as `cx --data=input.cx prog.cx` reads
  // its document, one graded as `cx prog.cx` does not (#1758's reader).
  for (const e of EXAMPLES.filter(x => x.reading !== 'data')) {
    const invoked = /(^|\s)--data=/.test(e.cmd || '');
    if (readsDoc(e) !== invoked) {
      fail(`${e.id}: the page ${readsDoc(e) ? 'binds' : 'does not bind'} a document, but the fixture's invocation is ${JSON.stringify(e.cmd || '(none)')}`);
    }
  }
  if (failures.length === before) {
    const n = (r) => EXAMPLES.filter(e => e.reading === r).length;
    const nd = EXAMPLES.filter(e => e.reading !== 'data' && readsDoc(e)).length;
    console.log(`  ok   readings from the page: ${READINGS.map(r => `${r} (${n(r)})`).join(', ')}; ${nd} code fixture(s) read a document, each invoked with --data=`);
  }
}

// (3, second half) every primer option names its fixture id. The picker
// also offers the playground corpus beside the primer (PLAY-3, #1743:
// `legacy:<key>` options, graded by test-playground-nav); the count here is
// the primer's options, one per fixture across the readings.
{
  const opts = JSON.parse(await evalJs(`(() => {
    const out = {};
    for (const r of ${JSON.stringify(READINGS)}) {
      document.querySelector('.cxp-reading-tab[data-reading="' + r + '"]').click();
      out[r] = [...document.getElementById('cxp-pick').options].map(o => [o.value, o.textContent]);
    }
    return JSON.stringify(out);
  })()`, 30000));
  for (const e of EXAMPLES) {
    const row = (opts[e.reading] || []).find(([v]) => v === `primer:${e.id}`);
    if (!row) fail(`the ${e.reading} picker has no option for ${e.id}`);
    else if (!row[1].includes(e.id)) fail(`the option for ${e.id} does not name its fixture id: ${JSON.stringify(row[1])}`);
  }
  const primerOpts = Object.values(opts).flat().filter(([v]) => v.startsWith('primer:'));
  const total = primerOpts.length;
  const ids = new Set(EXAMPLES.map(e => `primer:${e.id}`));
  for (const [v] of primerOpts) if (!ids.has(v)) fail(`the picker offers ${v}, which is not a primer fixture of playground.primer.js`);
  if (total !== EXAMPLES.length) fail(`the ${READINGS.length} pickers hold ${total} primer options for ${EXAMPLES.length} primer examples`);
  else console.log(`  ok   ${total} primer picker options across ${READINGS.length} readings, one per primer fixture, each naming its id`);
}

// (4) + (5) every example through the page's own controls
const counts = { match: 0, terminal: 0, marked: 0 };
const terminalOnly = [], marked = [];
const shownBy = {};   // "<reading> document=<b> program=<b>" → examples opened so
for (const e of EXAMPLES) {
  const s = await open(e);
  if (!s) continue;
  // The editors a reading shows (PLAY-3): data the document alone; code the
  // program, with the document beside it exactly when the example reads one.
  const wantDoc = e.reading === 'data' || readsDoc(e);
  const wantProg = e.reading !== 'data';
  if (s.reading !== e.reading) fail(`${e.id}: the page is in the ${s.reading} reading, the fixture's is ${e.reading}`);
  if (s.docHidden !== !wantDoc || s.progHidden !== !wantProg) {
    fail(`${e.id}: the ${e.reading} reading shows document=${!s.docHidden} program=${!s.progHidden}, expected document=${wantDoc} program=${wantProg}`);
  } else {
    const k = `${e.reading} document=${wantDoc} program=${wantProg}`;
    shownBy[k] = (shownBy[k] || 0) + 1;
  }
  if (!s.fixture.includes(e.id) || !s.fixture.includes(e.suite)) fail(`${e.id}: the fixture strip does not name the id and the suite: ${JSON.stringify(s.fixture)}`);
  if (s.doc !== e.doc || s.prog !== e.src) fail(`${e.id}: the editors do not hold the fixture's text`);
  if (e.runnable === false) {
    counts.terminal++;
    terminalOnly.push(`${e.id} (${e.why})`);
    if (VERBOSE) console.log(`  term ${e.id} — ${e.why}`);
    continue;
  }
  if (e.wasmUnsupported) {
    // A declared difference (primer_wasm.cxd) is graded too: a marker the
    // engine no longer needs is a false sentence on the page.
    if (s.match === 'yes') fail(`${e.id} is listed in primer_wasm.cxd as one the engine cannot reproduce, but it answers as its fixture records — drop the row`);
    else { counts.marked++; marked.push(e.id); if (VERBOSE) console.log(`  mark ${e.id} — ${e.wasmUnsupported}`); }
    continue;
  }
  if (s.match === 'yes') {
    counts.match++;
    if (VERBOSE) console.log(`  ok   [${e.n}] ${e.id}`);
  } else {
    fail(`${e.id} (${e.reading}): this engine answers ${JSON.stringify(s.cx.slice(0, 240))}; the fixture records (${e.match}) ${JSON.stringify(e.expected.slice(0, 240))}`);
  }
}
console.log(`  ok   readings: every example opened in its own reading with the editors that reading needs — `
  + Object.entries(shownBy).map(([k, n]) => `${n} × ${k}`).join('; '));

// (6) an error is a value
{
  const refusal = EXAMPLES.find(e => e.runnable !== false && !e.wasmUnsupported && e.match === 'contains' && e.reading === 'code');
  if (!refusal) fail('no primer example records a refusal — (6) has nothing to grade');
  else {
    const s = await open(refusal);
    if (!s) { /* named by open() */ }
    else if (!/^\s*\[err\b/.test(s.cx)) fail(`${refusal.id}: a refusal printed ${JSON.stringify(s.cx.slice(0, 160))}, not an [err …] value`);
    else if (!s.json.trim() || /projection failed/.test(s.json)) fail(`${refusal.id}: the [err] value has no JSON projection (${JSON.stringify(s.json.slice(0, 120))})`);
    else console.log(`  ok   an error is a value: ${refusal.id} → ${s.cx.split('\n')[0].slice(0, 90)}`);
  }
}

// (7) share-by-URL, from the link alone — from each reading the page has,
// and from a code example that reads a document (both editors shown, both
// texts in the link). Every shared text is MULTI-LINE and replaces what the
// example held; the edited text is run BEFORE it is shared, and the link must
// reopen the same reading, the same text in every editor that reading shows,
// and the same ANSWER — a link that loses a line, an editor's edit or the
// $doc binding answers differently (#1758's adversarial reader). `what`
// names the case; `pickBy` chooses the example; `texts` holds the new
// program and/or document.
async function shareRoundTrip(what, r, pickBy, texts) {
  const first = EXAMPLES.find(e => e.reading === r && e.runnable !== false && !e.wasmUnsupported && pickBy(e));
  if (!first) { fail(`share (${what}): no runnable primer example to share from`); return; }
  if (!(await open(first))) return;
  const before = failures.length;
  // Edit, then run the edited text through the page's Run button: the
  // answer the reader saw before sharing.
  const edited = await evalJs(`(() => {
    const p = document.getElementById('cxp-input'), d = document.getElementById('cxp-doc');
    const t = ${JSON.stringify(texts)};
    if (typeof t.prog === 'string') p.value = t.prog;
    if (typeof t.doc === 'string') d.value = t.doc;
    p.dispatchEvent(new Event('input', { bubbles: true }));
    d.dispatchEvent(new Event('input', { bubbles: true }));
    for (const k of ['cx', 'json', 'xml']) document.getElementById('cxp-out-' + k).querySelector('code').dataset.raw = '';
    document.getElementById('cxp-run').click();
    return JSON.stringify({ prog: p.value, doc: d.value });
  })()`, 20000).then(JSON.parse);
  const ran = await waitFor(s => s.cx !== '', `the edited text's answer (${what})`);
  if (ran.cx === String(first.expected || '')) fail(`share (${what}): the edited text answers what the fixture records — the edits are not graded`);
  await evalJs(`document.getElementById('cxp-share').click()`, 20000);
  const link = (await waitFor(s => /^#r=/.test(s.hash), `the share link (${what})`)).hash;
  // Reopen from the link alone: clear the panes, then hand the page the link.
  await evalJs(`(() => {
    for (const k of ['cx', 'json', 'xml']) document.getElementById('cxp-out-' + k).querySelector('code').dataset.raw = '';
    history.replaceState(null, '', '#');
    location.hash = ${JSON.stringify(link)};
  })()`, 20000);
  const s = await waitFor(s => s.hash === link && s.cx !== '', `the reopened link (${what})`);
  const showsDoc = r === 'data' || readsDoc(first);
  const showsProg = r !== 'data';
  if (s.reading !== r) fail(`share (${what}): the link reopened the ${s.reading} reading`);
  if (s.docHidden !== !showsDoc || s.progHidden !== !showsProg) fail(`share (${what}): the reopened link shows document=${!s.docHidden} program=${!s.progHidden}`);
  if (showsProg && s.prog !== edited.prog) fail(`share (${what}): the program came back ${JSON.stringify(s.prog.slice(0, 80))}`);
  if (showsDoc && s.doc !== edited.doc) fail(`share (${what}): the document came back ${JSON.stringify(s.doc.slice(0, 80))}`);
  if (s.cx !== ran.cx) fail(`share (${what}): the reopened link answers ${JSON.stringify(s.cx.slice(0, 120))}, the shared text answered ${JSON.stringify(ran.cx.slice(0, 120))}`);
  if (failures.length === before) console.log(`  ok   share (${what}): a ${link.length}-char link reopens the same reading, text and answer → ${s.cx.split('\n')[0].slice(0, 60)}`);
}
// Two users across three lines: a link that keeps only the first line, or
// drops the document, answers differently.
const SHARED_DOC = '[users\n  [user [name Ada] [email ada@x.org]]\n  [user [name Grace] [email grace@x.org]]]';
for (const r of READINGS) {
  if (r === 'data') {
    await shareRoundTrip('data', r, () => true, { doc: SHARED_DOC });
  } else {
    await shareRoundTrip(r, r, e => !readsDoc(e),
      { prog: '[?let [= $x "é — ünïcode"]\n  [shared text=$x\n          n=[+ 40 2]]]' });
    if (EXAMPLES.some(e => e.reading === r && readsDoc(e))) {
      // BOTH editors edited: the program is not the fixture's, so a link
      // that kept the fixture's program over the shared document answers
      // differently too.
      await shareRoundTrip(`${r} with its document`, r, readsDoc,
        { prog: '[?for [user [name $n] [email $e]]\n  [yield [mail to=$e name=$n]]]', doc: SHARED_DOC });
    }
  }
}

// (8) the DATASET BOX (cx pivots, cx-private#2026): a cx pivots query over each sample table and
// over a pasted CSV, chosen through the box's own controls and run through the Run button, answers
// the recorded table on the Table tab ([$table:render]; tests/datasets.expect.json, recorded from
// the native cx over the same prelude); with no dataset $data is the engine's unbound-name error,
// shown as a value; a bad pasted CSV is the reader's error, shown in the box with its row; a
// sample travels in a share link by name and a pasted CSV does not; and every primer example over
// $data carries the page's own prelude for one sample.
{
  const DSX = JSON.parse(readFileSync(resolve(PLAYGROUND, 'tests/datasets.expect.json'), 'utf8')).cases;
  const before = failures.length;
  const code = EXAMPLES.find(e => e.reading === 'code' && e.runnable !== false && !e.wasmUnsupported && !readsDoc(e));
  if (!code || !(await open(code))) fail('dataset box: no code example to start from');
  const runWith = (ds, csv, prog) => evalJs(`(() => {
    const sel = document.getElementById('cxp-ds-select'), paste = document.getElementById('cxp-ds-paste');
    const p = document.getElementById('cxp-input');
    if (!sel || !paste) return 'no-box';
    p.value = ${JSON.stringify(prog)};
    p.dispatchEvent(new Event('input', { bubbles: true }));
    if (${JSON.stringify(csv)} !== null) paste.value = ${JSON.stringify(csv)};
    sel.value = ${JSON.stringify(ds)};
    sel.dispatchEvent(new Event('change', { bubbles: true }));
    for (const k of ['cx', 'json', 'xml']) document.getElementById('cxp-out-' + k).querySelector('code').dataset.raw = '';
    document.getElementById('cxp-table-text').textContent = '';
    document.getElementById('cxp-run').click();
    return 'ok';
  })()`, 20000);
  const box = () => evalJs(`JSON.stringify({
    table: document.getElementById('cxp-table-text').textContent,
    tableTab: document.getElementById('cxp-out-table').classList.contains('is-active'),
    info: document.getElementById('cxp-ds-info').textContent,
    infoErr: document.getElementById('cxp-ds-info').classList.contains('is-error'),
    sel: document.getElementById('cxp-ds-select').value,
  })`, 20000).then(JSON.parse);
  for (const c of DSX) {
    if (await runWith(c.name, c.name === 'paste' ? c.csv : null, c.prog) === 'no-box') { fail('dataset box: the page has no dataset box'); break; }
    const s = await waitFor(s => s.cx !== '', `the ${c.name} dataset's answer`);
    let b = await box();
    for (let i = 0; i < 50 && b.table === ''; i++) { await new Promise(r => setTimeout(r, 100)); b = await box(); }
    if (/^\s*\[err\b/.test(s.cx)) fail(`dataset ${c.name}: the query answered ${JSON.stringify(s.cx.slice(0, 200))}`);
    else if (b.table !== c.table) fail(`dataset ${c.name}: the Table tab shows ${JSON.stringify(b.table.slice(0, 200))}, recorded ${JSON.stringify(c.table.slice(0, 200))}`);
    else if (!b.tableTab) fail(`dataset ${c.name}: a run over $data did not open on the Table tab`);
    else console.log(`  ok   dataset ${c.name}: ${c.table.split('\n').length - 1} rows on the Table tab, as recorded`);
  }
  // with no dataset, $data is unbound — the engine's own error, as a value
  await runWith('', null, '[?for [in $r $data] [yield $r]]');
  {
    const s = await waitFor(s => s.cx !== '', 'the unbound $data answer');
    if (!/^\s*\[err\b/.test(s.cx) || !/unbound/i.test(s.cx)) fail(`dataset none: a program naming $data answered ${JSON.stringify(s.cx.slice(0, 160))}, not the unbound-name error value`);
    else console.log(`  ok   dataset none: $data is unbound → ${s.cx.split('\n')[0].slice(0, 80)}`);
  }
  // a bad pasted CSV: the reader's error, in the box, naming its row
  await runWith('paste', 'a,b\n1,"x\n', '[?for [in $r $data] [yield $r]]');
  {
    await waitFor(s => s.cx !== '', 'the bad CSV answer');
    const b = await box();
    if (!b.infoErr || !/row/i.test(b.info)) fail(`dataset paste (bad CSV): the box says ${JSON.stringify(b.info)}, not the reader's error with its row`);
    else console.log(`  ok   dataset paste (bad CSV): the box shows ${JSON.stringify(b.info.slice(0, 90))}`);
  }
  // share: a sample by name; a pasted CSV never
  for (const [ds, csv, want] of [['people', null, true], ['paste', DSX.find(c => c.name === 'paste').csv, false]]) {
    await runWith(ds, csv, '[?for [in $p $data] [yield $p]]');
    await waitFor(s => s.cx !== '', `the ${ds} answer before sharing`);
    await evalJs(`document.getElementById('cxp-share').click()`, 20000);
    const link = (await waitFor(s => /^#r=/.test(s.hash), `the share link (${ds})`)).hash;
    const has = new RegExp('(^|&)ds=' + ds + '(&|$)').test(link.slice(1));
    if (has !== want) fail(`dataset ${ds}: the share link ${want ? 'lacks' : 'carries'} the dataset (${link.slice(0, 80)}…)`);
    else console.log(`  ok   dataset ${ds}: the share link ${want ? 'names the sample' : 'leaves the pasted CSV out'}`);
  }
  // every primer example over $data: its recorded prelude is the page's for one sample
  const withData = EXAMPLES.filter(e => e.prelude);
  if (withData.length < 2) fail(`dataset box: ${withData.length} primer example(s) use $data — the primer carries at least two`);
  for (const e of withData) {
    const hit = await evalJs(`(() => {
      const d = window.cxPlaygroundDatasets || { samples: [] };
      const sel = document.getElementById('cxp-ds-select');
      return JSON.stringify(Array.from(sel.options).map(o => o.value));
    })()`, 20000).then(JSON.parse);
    const s = await open(e);
    if (!s) continue;
    const b = await box();
    if (!b.sel || !hit.includes(b.sel) || b.sel === 'paste') fail(`${e.id}: the page found no sample whose prelude the fixture carries (box: ${JSON.stringify(b.sel)})`);
    else if (s.match !== 'yes') fail(`${e.id}: over the ${b.sel} sample this engine answers differently from its fixture`);
    else console.log(`  ok   ${e.id}: the box selects ${b.sel}, and the answer is the fixture's`);
  }
  if (failures.length === before) console.log('  ok   the dataset box: samples, a pasted CSV, an unbound $data, a bad CSV and the share link');
}

const restarts = (await state()).restarts;
close();
console.log(`\n[playground-primer] ${EXAMPLES.length} primer examples: ${counts.match} answer as their fixture records, `
  + `${counts.marked} declared engine differences (primer_wasm.cxd), ${counts.terminal} terminal-only by the fixture's own invocation; `
  + `${restarts} engine restart(s) in one page session; ${failures.length} failure(s)`);
if (marked.length) console.log(`  declared differences: ${marked.join(', ')}`);
if (terminalOnly.length) console.log(`  terminal-only: ${terminalOnly.join('; ')}`);
if (failures.length) {
  console.log('FAIL — see the FAIL lines above.');
  process.exit(1);
}
console.log('OK — the engine loads, the page prints on load, and every primer example answers as its fixture records or says why it cannot.');
process.exit(0);
