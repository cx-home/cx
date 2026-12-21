#!/usr/bin/env python3
# tooling/test_v_batch.py — batches of the main batch's test files (cx-platform-store#178).
#
#   python3 -I tooling/test_v_batch.py <store-dir> <out-dir> <max-files-a-batch> <file>...
#
# Every _test.v file is its own program, and each compiles the whole engine (21-33 s of one core;
# 474 files = 315 programs = ~8,800 job-seconds of compile on box-p 12-13, 68 % of test-v). A batch
# is ONE COMPILE, NOT ONE PROCESS (DESIGN-178, https://github.com/cx-home/cx-platform-store/issues/178#issuecomment-7670791799):
# test_v_pool.sh builds it once and starts it once a member with STORE_TV_MEMBER=<file>, and each
# member's `test_` functions return at once unless the variable names that member (its
# `testsuite_begin` / `testsuite_end` are renamed and called by the batch's own hooks the same
# way). A member so has its own heap, globals, clock, environment and exit, as it has alone; what
# keeps a file out is only what one program cannot hold: a `// vtest` line, a name clash, an
# import against a local, a test function whose line the guard cannot read. This writes, under <out-dir>/vcx/<dir>/, a
# shadow of each module directory (a symlink for every entry that is not a _test.v file) and
# batch_<n>_test.v files, each the members' bodies under one `module` line and the union of their
# imports; a member whose top-level names (fn, method, const, type, global, test fn) or import
# alias clash with the batch's opens the next batch. It prints one line a batch:
#   <batch file> <member> <member> ...
# and one line `<file>` for each file it leaves alone. test_v_pool.sh runs a batch as one item; a
# batch that fails to build or fails a test runs its members one by one, and THOSE answers stand,
# so a batch can only save time, never change which file passes.
import os, re, sys

# a `// vtest` line sets the file's own flags or build constraint: it stays its own program
BATCH_RX = re.compile(r'^// vtest', re.M)
# the member guard: one line `fn test_x() {` (or `!` / `?` before the brace) a test function
TEST_FN_RX = re.compile(r'^fn\s+(test_\w+)\s*\(\s*\)\s*([!?]\s*)?\{\s*$', re.M)
TEST_ANY_RX = re.compile(r'^\s*(?:pub\s+)?fn\s+test_\w+', re.M)
SUITE_RX = re.compile(r'^fn\s+(testsuite_begin|testsuite_end)\s*\(\s*\)\s*\{\s*$', re.M)
SUITE_ANY_RX = re.compile(r'^\s*(?:pub\s+)?fn\s+testsuite_', re.M)
TV_VAR = 'STORE_TV_MEMBER'
PID_RX = re.compile(r"""['"]([^'"$]*)\$\{\s*os\.getpid\(\)""")
IMPORT_RX = re.compile(r'^import\s+([\w.]+)(?:\s+as\s+(\w+))?\s*(?:\{([^}]*)\})?\s*$', re.S)
NAME_RXS = [
    re.compile(r'^(?:pub\s+)?fn\s+\(\s*(?:mut\s+)?\w+\s+&?([\w.\[\]]+)\s*\)\s*(\w+)', re.M),  # method: (type, name)
    re.compile(r'^(?:pub\s+)?fn\s+([\w.]+)\s*[\[(]', re.M),
    re.compile(r'^(?:pub\s+)?(?:struct|enum|interface|union|type)\s+(\w+)', re.M),
    re.compile(r'^(?:pub\s+)?const\s+(\w+)\s*=', re.M),
]
CONST_BLOCK_RX = re.compile(r'^(?:pub\s+)?const\s*\(\s*\n(.*?)^\)', re.M | re.S)
# A member's local names: `x :=`, `mut x, y :=`, `for k, v in`, a fn's parameters. V refuses a local
# named as an import of the program ("duplicate of an import symbol `net`": store_group_slow_apply's
# `mut net := &SaNet{}` beside a member's `import net`, batch_08 on box-p 12-11), so a member whose
# locals hold a batch's import short name, or whose imports name a batch member's local, opens the next batch.
DECL_RX = re.compile(r'(?:^|[;{(]|\s)((?:mut\s+)?\w+(?:\s*,\s*(?:mut\s+)?\w+)*)\s*:=')
FOR_RX = re.compile(r'\bfor\s+(?:mut\s+)?(\w+)(?:\s*,\s*(?:mut\s+)?(\w+))?\s+in\b')
FN_PARAMS_RX = re.compile(r'^(?:pub\s+)?fn\s+(?:\([^)]*\)\s*)?[\w.]+\s*(?:\[[^\]]*\])?\s*\(([^)]*)\)', re.M)
# The module's process-wide state: every `__global` name of the directory's own (non-test) files.
# A member that names one stays alone — a member that sets one (g_jrn_run_lane, g_2037_leanapp) or
# counts one (g_lap_nh's pooled scratches, the ONETAKE takes) reads another member's leftovers
# (batch_03 / 09 / 13 red on box-p 12-11, every member green alone).
GLOBAL_ONE_RX = re.compile(r'^\s*__global\s+(?!\()(\w+)', re.M)
GLOBAL_BLOCK_RX = re.compile(r'^\s*__global\s*\((.*?)^\s*\)', re.M | re.S)
# a pid held in a local (`tag := os.getpid()`) names paths the same way `${os.getpid()}` does
PID_VAR_RX = re.compile(r'\b(\w+)\s*:=\s*(?:int\()?os\.getpid\(\)')

def module_globals(d):
    out = set()
    for e in sorted(os.listdir(d)):
        if not e.endswith('.v') or e.endswith('_test.v'):
            continue
        t = open(os.path.join(d, e), encoding='utf-8', errors='replace').read()
        if '__global' not in t:
            continue
        out.update(GLOBAL_ONE_RX.findall(t))
        for blk in GLOBAL_BLOCK_RX.findall(t):
            for ln in blk.split('\n'):
                m = re.match(r'\s*(\w+)\b', ln)
                if m and not ln.strip().startswith('//'):
                    out.add(m.group(1))
    return out

def locals_of(body):
    out = set()
    for grp in DECL_RX.findall(body):
        for x in grp.split(','):
            out.add(x.replace('mut', ' ').strip())
    for a, b in FOR_RX.findall(body):
        out.update(x for x in (a, b) if x)
    for ps in FN_PARAMS_RX.findall(body):
        for p in ps.split(','):
            w = p.replace('mut ', ' ').split()
            if len(w) >= 2:
                out.add(w[0])
    out.discard('')
    return out

def pid_paths(body):
    out = set(PID_RX.findall(body))
    for v in set(PID_VAR_RX.findall(body)):
        out.update(re.findall(r"""['"]([^'"$]*)\$\{\s*""" + re.escape(v) + r"""\s*\}""", body))
    return out

def split(text):
    """(module, [import statements], body) — imports are the top-level `import` lines before the body."""
    lines = text.split('\n'); mod = None; imps = []; i = 0; n = len(lines)
    while i < n:
        s = lines[i].strip()
        if s == '' or s.startswith('//'):
            i += 1; continue
        if s.startswith('module ') and mod is None:
            mod = s.split()[1]; i += 1; continue
        if s.startswith('import '):
            # a `//` comment inside a multi-line selective import is dropped, not glued into the line
            st = re.sub(r'\s*//.*$', '', lines[i]); i += 1
            while '{' in st and '}' not in st and i < n:
                st += ' ' + re.sub(r'\s*//.*$', '', lines[i]).strip(); i += 1
            imps.append(st.strip()); continue
        break
    return mod, imps, '\n'.join(lines[i:])

def names(body):
    out = set()
    m = NAME_RXS[0]
    for t, f in m.findall(body):
        out.add('method:' + t + '.' + f)
    for rx in NAME_RXS[1:]:
        for x in rx.findall(body):
            out.add('name:' + x)
    for blk in CONST_BLOCK_RX.findall(body):
        for x in re.findall(r'^\s+(\w+)\s*=', blk, re.M):
            out.add('name:' + x)
    for x in GLOBAL_ONE_RX.findall(body):
        out.add('name:' + x)
    for blk in GLOBAL_BLOCK_RX.findall(body):
        for ln in blk.split('\n'):
            m = re.match(r'\s*(\w+)\b', ln)
            if m and not ln.strip().startswith('//'):
                out.add('name:' + m.group(1))
    return out

def guarded(f, body, k):
    """the member's body with each test function returning unless STORE_TV_MEMBER names it, and its
    testsuite hooks renamed for the batch's own (k: the member's index in its batch)"""
    g = "\tif os.getenv('%s') != '%s' {\n\t\treturn\n\t}" % (TV_VAR, f)
    body = TEST_FN_RX.sub(lambda m: m.group(0) + '\n' + g, body)
    return SUITE_RX.sub(lambda m: 'fn tvm%d_%s() {' % (k, m.group(1)), body)

def suites(body):
    return SUITE_RX.findall(body)

def nm_bare(nm):
    """the plain identifiers of names(): fns, types, consts (methods and pid paths are not)"""
    return set(x[5:] for x in nm if x.startswith('name:') and '.' not in x)

def parse_imports(imps):
    """{module: (alias, set(symbols) or None)}; None when an import cannot be read."""
    out = {}
    for st in imps:
        m = IMPORT_RX.match(st)
        if not m:
            return None
        mod, alias, syms = m.group(1), m.group(2) or '', m.group(3)
        ss = set(x.strip() for x in syms.split(',') if x.strip()) if syms is not None else set()
        if mod in out:
            if out[mod][0] != alias:
                return None
            out[mod][1].update(ss)
        else:
            out[mod] = (alias, ss)
    return out

def main():
    sd, od, cap = sys.argv[1], sys.argv[2], int(sys.argv[3])
    files = sys.argv[4:]
    batches = {}   # dir -> list of open batches: {members, names, locals, imports, mod}
    globs = {}     # dir -> its __global names
    alone = []
    for f in files:
        d = os.path.dirname(f)
        if d not in ('cxstore', 'store', 'tests'):
            alone.append(f); continue
        text = open(os.path.join(sd, 'vcx', f), encoding='utf-8', errors='replace').read()
        if BATCH_RX.search(text) or "'" in f:
            alone.append(f); continue
        mod, imps, body = split(text)
        im = parse_imports(imps)
        # every test function's line takes the guard, and a hook is one the batch can rename
        if len(TEST_FN_RX.findall(body)) != len(TEST_ANY_RX.findall(body)) or \
                len(SUITE_RX.findall(body)) != len(SUITE_ANY_RX.findall(body)):
            alone.append(f); continue
        nm = names(body) - {'name:testsuite_begin', 'name:testsuite_end'}   # the batch's own hooks call them
        if mod is None or im is None:
            alone.append(f); continue
        # the guard reads os.getenv: the batch imports os as os
        if 'os' in im and im['os'][0] not in ('', 'os'):
            alone.append(f); continue
        im.setdefault('os', ('', set()))
        short = lambda m, a: a or m.split('.')[-1]
        loc = locals_of(body)
        mine = set(short(k, v[0]) for k, v in im.items())
        placed = False
        for b in batches.setdefault(d, []):
            if len(b['members']) >= cap or b['mod'] != mod or (b['names'] & nm):
                continue
            if any(k in b['imports'] and b['imports'][k][0] != v[0] for k, v in im.items()):
                continue
            have = {short(k, v[0]): k for k, v in b['imports'].items()}
            if any(short(k, v[0]) in have and have[short(k, v[0])] != k for k, v in im.items()):
                continue
            # a local or top-level name of one member that is an import of another
            if (loc | nm_bare(nm)) & set(have) or (b['locals'] | nm_bare(b['names'])) & mine:
                continue
            b['members'].append((f, body)); b['names'] |= nm; b['locals'] |= loc
            for k, v in im.items():
                if k in b['imports']:
                    b['imports'][k][1].update(v[1])
                else:
                    b['imports'][k] = (v[0], set(v[1]))
            placed = True; break
        if not placed:
            batches[d].append({'members': [(f, body)], 'names': set(nm), 'mod': mod, 'locals': set(loc),
                               'imports': {k: (v[0], set(v[1])) for k, v in im.items()}})
    k = 0
    def mirror(src, dst):   # a symlink in dst for every entry of src that dst does not hold yet
        os.makedirs(dst, exist_ok=True)
        for e in sorted(os.listdir(src)):
            if not os.path.lexists(os.path.join(dst, e)):
                os.symlink(os.path.join(src, e), os.path.join(dst, e))
    for d, bs in sorted(batches.items()):
        sh = os.path.join(od, 'vcx', d)
        os.makedirs(sh, exist_ok=True)
        src = os.path.join(sd, 'vcx', d)
        for e in sorted(os.listdir(src)):
            if not e.endswith('_test.v') and not os.path.exists(os.path.join(sh, e)):
                os.symlink(os.path.join(src, e), os.path.join(sh, e))
        for b in bs:
            if len(b['members']) < 2:
                alone.append(b['members'][0][0]); continue
            k += 1
            out = ['module ' + b['mod'], '']
            for m, (alias, syms) in sorted(b['imports'].items()):
                line = 'import ' + m + (' as ' + alias if alias else '')
                if syms:
                    line += ' { ' + ', '.join(sorted(syms)) + ' }'
                out.append(line)
            hooks = {'testsuite_begin': [], 'testsuite_end': []}
            for i, (f, body) in enumerate(b['members']):
                for h in suites(body):
                    hooks[h].append((i, f))
                out += ['', '// ---- ' + f + ' ----', guarded(f, body, i)]
            for h, ms in sorted(hooks.items()):
                if ms:
                    out += ['', 'fn %s() {' % h, "\tm := os.getenv('%s')" % TV_VAR]
                    out += ["\tif m == '%s' {\n\t\ttvm%d_%s()\n\t}" % (f, i, h) for i, f in ms]
                    out += ['}']
            bf = os.path.join(sh, 'batch_%02d_test.v' % k)
            open(bf, 'w', encoding='utf-8').write('\n'.join(out) + '\n')
            print(bf + ' ' + ' '.join(f for f, _ in b['members']))
    if k:
        os.makedirs(os.path.join(od, 'vcx'), exist_ok=True)
        mirror(os.path.join(sd, 'vcx'), os.path.join(od, 'vcx'))
        mirror(sd, od)
    for f in alone:
        print(f)

main()
