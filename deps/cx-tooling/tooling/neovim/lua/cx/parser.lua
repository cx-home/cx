-- cx.parser — the plugin keeps its tree-sitter parser current by itself.
--
-- The plugin root (tooling/neovim) sits beside the grammar
-- (tooling/tree-sitter-cx) in a cx-tooling checkout. On setup and on every
-- cx buffer, the grammar's stamp — sha256 of src/parser.c (+ src/scanner.c
-- when the grammar has one) — is compared with
-- <stdpath('data')>/site/parser/cx.so.stamp. When they differ, or cx.so is
-- missing, the parser is rebuilt in the background:
--
--   1. compile src/parser.c with cc into a temp file in site/parser/ — the
--      same command as tooling/tree-sitter-cx/Makefile's `build` target:
--      `cc -shared -fPIC [-arch arm64 -arch x86_64] -I src`. NOT
--      `tree-sitter build`: CLI >= 0.26 silently re-generates at ABI 15,
--      which Neovim's runtime cannot load; the committed parser.c is ABI 14.
--   2. macOS: ad-hoc sign it (`codesign -f -s -`) — cc's linker signature
--      does not survive universal output (#883).
--   3. load-proof it in a SEPARATE `nvim --headless --clean` process: add
--      the language from the temp path and parse a cx line without error.
--   4. only then rename it over cx.so — a fresh inode, so macOS's per-vnode
--      code-signature cache never sees a library overwritten in place (an
--      in-place overwrite is SIGKILLed on its next dlopen even though
--      `codesign --verify` passes) — write the stamp, and register it.
--
-- Nothing here dlopens a freshly built parser in the running editor before
-- step 3 has passed, nothing blocks startup, and a failed build leaves the
-- previous parser where it was and says why, once.

local M = {}

local uv = vim.uv or vim.loop
local is_darwin = uv.os_uname().sysname == 'Darwin'

-- The proof line: any well-formed cx; a parse error fails the proof.
local PROOF_SOURCE = '[doc [$upper hello]]'

-- Runs in the proof process. One line (spaces, no line comments) so it fits
-- a single -c argument; errors are caught so a failure exits 1, never hangs.
local PROOF_LUA = table.concat({
  'local ok, err = pcall(function()',
  '  local added, why = vim.treesitter.language.add("cx", { path = vim.env.CX_PARSER_PROOF })',
  '  assert(added, why)',
  '  local tree = vim.treesitter.get_string_parser(vim.env.CX_PARSER_PROOF_SOURCE, "cx"):parse()[1]',
  '  assert(tree and not tree:root():has_error(), "the proof line parsed with errors")',
  'end)',
  'if ok then vim.cmd("qa!") else io.stderr:write(tostring(err)) vim.cmd("cq!") end',
}, ' ')

local state = {
  building = false,   -- a build is in flight in this process
  tmp = nil,          -- its temp file, removed if the editor quits mid-build
  checked = nil,      -- the grammar's stat signature last checked
  failed = nil,       -- the stamp whose build failed this session (no retry loop)
  notified = false,   -- a failure is reported once per session
}

local function read(path)
  local f = io.open(path, 'rb')
  if not f then return nil end
  local s = f:read('*a')
  f:close()
  return s
end

local function write_atomic(path, content)
  local tmp = path .. '.tmp-' .. uv.os_getpid()
  local f, err = io.open(tmp, 'wb')
  if not f then return nil, err end
  f:write(content)
  f:close()
  return os.rename(tmp, path)
end

--- Where everything lives. `grammar` is nil when the plugin root has no
--- grammar beside it (the plugin was copied out of its checkout).
function M.paths()
  local src = debug.getinfo(1, 'S').source:sub(2)           -- …/lua/cx/parser.lua
  local real = uv.fs_realpath(src) or src                    -- through a pack/ symlink
  local root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(real)))
  local parser_dir = vim.fn.stdpath('data') .. '/site/parser'
  return {
    root = root,
    grammar = uv.fs_realpath(root .. '/../tree-sitter-cx'),
    parser_dir = parser_dir,
    so = parser_dir .. '/cx.so',
    stamp = parser_dir .. '/cx.so.stamp',
  }
end

local function sources(grammar)
  local list = { grammar .. '/src/parser.c' }
  if uv.fs_stat(grammar .. '/src/scanner.c') then
    list[#list + 1] = grammar .. '/src/scanner.c'
  end
  return list
end

--- The stamp of the grammar the plugin ships: sha256 of src/parser.c, plus
--- src/scanner.c when present. nil when the grammar has no parser.c.
function M.grammar_stamp(grammar)
  local lines = {}
  for _, path in ipairs(sources(grammar)) do
    local body = read(path)
    if not body then return nil end
    lines[#lines + 1] = vim.fs.basename(path) .. ' ' .. vim.fn.sha256(body)
  end
  return table.concat(lines, '\n') .. '\n'
end

-- A cheap signature (size + mtime) so a FileType event rehashes only when
-- the grammar sources changed since the last check.
local function stat_signature(grammar)
  local parts = {}
  for _, path in ipairs(sources(grammar)) do
    local st = uv.fs_stat(path)
    if not st then return nil end
    parts[#parts + 1] = ('%s:%d:%d.%d'):format(path, st.size, st.mtime.sec, st.mtime.nsec)
  end
  return table.concat(parts, '|')
end

local function finish(ok, reason, on_done)
  state.building = false
  state.tmp = nil
  if on_done then on_done(ok, reason) end
end

local function fail(want, reason, tmp, opts)
  if tmp then os.remove(tmp) end
  state.failed = want
  if not opts.quiet and not state.notified then
    state.notified = true
    vim.notify('CX: the tree-sitter parser was not rebuilt — ' .. reason ..
      '. The previous parser (if any) is still in place.', vim.log.levels.WARN)
  end
  finish(false, reason, opts.on_done)
end

-- Spawn one step; on success continue on the main loop, else fail.
local function step(cmd, sys_opts, what, want, tmp, opts, next)
  local ok, err = pcall(vim.system, cmd, sys_opts, function(r)
    vim.schedule(function()
      if r.code == 0 and r.signal == 0 then
        next()
      else
        local how = r.signal ~= 0 and ('killed by signal ' .. r.signal) or
          (r.code == 124 and 'timed out' or ('exit ' .. r.code))
        local msg = vim.trim(((r.stderr or '') .. '\n' .. (r.stdout or '')):match('%s*([^\n]*)') or ''):sub(1, 300)
        fail(want, ('%s failed (%s)%s'):format(what, how, msg ~= '' and (': ' .. msg) or ''), tmp, opts)
      end
    end)
  end)
  if not ok then
    fail(want, what .. ' could not start: ' .. tostring(err), tmp, opts)
  end
end

local function register(p)
  if vim._ts_has_language and vim._ts_has_language('cx') then
    -- The old parser is mapped in this process; a library is never swapped
    -- under a running editor. The new one loads on the next start.
    vim.notify('CX: tree-sitter parser rebuilt for the current grammar — restart Neovim to use it.',
      vim.log.levels.INFO)
    return
  end
  if vim.treesitter.language.add('cx', { path = p.so }) then
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == 'cx' then
        pcall(vim.treesitter.start, buf, 'cx')
      end
    end
  end
end

local function build(p, want, opts)
  state.building = true
  vim.fn.mkdir(p.parser_dir, 'p')
  -- Hidden name: Neovim finds parsers by `parser/cx.*`, so the unproven
  -- build must never match that glob.
  local tmp = ('%s/.cx-build-%d-%d.so'):format(p.parser_dir, uv.os_getpid(), uv.hrtime())
  state.tmp = tmp

  if vim.fn.executable('cc') ~= 1 then
    return fail(want, 'no C compiler (`cc`) on PATH', nil, opts)
  end
  local cc = { 'cc', '-shared', '-fPIC' }
  if is_darwin then vim.list_extend(cc, { '-arch', 'arm64', '-arch', 'x86_64' }) end
  vim.list_extend(cc, { '-I', 'src', '-o', tmp })
  for _, s in ipairs(sources(p.grammar)) do cc[#cc + 1] = s end

  local proof = { vim.v.progpath, '--headless', '--clean', '-n', '-i', 'NONE', '-c', 'lua ' .. PROOF_LUA }
  local proof_env = { CX_PARSER_PROOF = tmp, CX_PARSER_PROOF_SOURCE = PROOF_SOURCE }

  local function install()
    local ok, err = os.rename(tmp, p.so)   -- rename(2): cx.so becomes the proven fresh inode
    if not ok then return fail(want, 'could not move the parser into place: ' .. tostring(err), tmp, opts) end
    local sok, serr = write_atomic(p.stamp, want)
    if not sok then return fail(want, 'could not write ' .. p.stamp .. ': ' .. tostring(serr), nil, opts) end
    if opts.register ~= false then register(p) end
    finish(true, 'parser built, signed, load-proofed and installed at ' .. p.so, opts.on_done)
  end

  local function prove()
    step(proof, { env = proof_env, text = true, timeout = 60000 }, 'the headless load-proof', want, tmp, opts, install)
  end

  local function sign()
    if not is_darwin then return prove() end
    step({ 'codesign', '-f', '-s', '-', tmp }, { text = true, timeout = 60000 }, 'codesign', want, tmp, opts, prove)
  end

  step(cc, { cwd = p.grammar, text = true, timeout = 300000 }, 'cc', want, tmp, opts, sign)
end

--- Rebuild the parser when the grammar's stamp differs from the installed
--- one (or cx.so is missing). Asynchronous; returns at once.
---@param opts { force: boolean|nil, quiet: boolean|nil, register: boolean|nil, on_done: fun(ok: boolean, reason: string)|nil }|nil
function M.ensure(opts)
  opts = opts or {}
  local function done(ok, reason)
    if opts.on_done then opts.on_done(ok, reason) end
  end
  if state.building then return done(false, 'a build is already in flight') end
  local p = M.paths()
  if not p.grammar then return done(true, 'no grammar beside the plugin root — nothing to keep current') end
  local sig = stat_signature(p.grammar)
  if not opts.force and sig and sig == state.checked then return done(true, 'grammar unchanged since the last check') end
  state.checked = sig
  local want = M.grammar_stamp(p.grammar)
  if not want then return done(true, 'the grammar has no src/parser.c') end
  if uv.fs_stat(p.so) and read(p.stamp) == want then return done(true, 'parser current') end
  if want == state.failed and not opts.force then return done(false, 'the build for this grammar already failed this session') end
  build(p, want, opts)
end

--- Synchronous form for the installer and the Makefile: build if needed,
--- wait, and return ok, reason. Does not load the parser in this process.
function M.build_now(timeout_ms)
  local result
  M.ensure({ quiet = true, register = false, on_done = function(ok, reason) result = { ok, reason } end })
  vim.wait(timeout_ms or 300000, function() return result ~= nil end, 100)
  if not result then return false, 'timed out waiting for the build' end
  return result[1], result[2]
end

vim.api.nvim_create_autocmd('VimLeavePre', {
  group = vim.api.nvim_create_augroup('cx_parser_build', { clear = true }),
  callback = function()
    if state.tmp then os.remove(state.tmp) end
  end,
})

return M
