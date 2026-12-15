--- Jupyter notebooks as plain `# %%` scripts, in pure Lua.
---
--- Reading shows every cell as a percent-format cell: code as is, markdown
--- and raw cells as `# ` comments under `# %% [markdown]` / `# %% [raw]`.
--- Writing matches the edited cells back to the notebook that was read, so
--- outputs, ids and metadata stay with their cells, and writes the JSON the
--- way Jupyter does (sorted keys, one-space indent): saving an unedited
--- notebook gives back the same bytes, and an edit shows up in `git diff` as
--- only the cells that changed.

local config = require("replstudio.config")

local api = vim.api
local M = {}

local ns = api.nvim_create_namespace("replstudio.ipynb")
--- One mark per cell that was run, on its `# %%` line: names the cell for
--- outputs recorded by the REPL, wherever edits move it.
local cells_ns = api.nvim_create_namespace("replstudio.ipynb.cells")
local group = api.nvim_create_augroup("replstudio.ipynb", { clear = true })

---@class replstudio.Notebook
---@field nb table the notebook as last read or written
---@field ft string
---@field stat? {sec:integer, nsec:integer} file mtime when read or written
---@field outputs boolean show cell outputs as virtual lines

---@type table<integer, replstudio.Notebook>
local state = {}

---@class replstudio.Run outputs of a cell's last run in the REPL
---@field outputs table[]
---@field keys table<string, integer> output index by key (a redrawn figure)
---@field count? integer

--- Runs not yet saved: buffer -> cell mark id -> run.
---@type table<integer, table<integer, replstudio.Run>>
local live = {}

-- ── JSON, as Jupyter writes it ──────────────────────────────────────────────
-- Python's json.dumps(nb, sort_keys=True, indent=1, ensure_ascii=False) plus
-- a final newline: what nbformat.write produces.

local EMPTY_DICT = getmetatable(vim.empty_dict())
local ESC = {
  ['"'] = '\\"',
  ["\\"] = "\\\\",
  ["\b"] = "\\b",
  ["\f"] = "\\f",
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
}

---@param s string
local function quote(s)
  return '"' .. s:gsub('[%z\1-\31"\\]', function(c)
    return ESC[c] or ("\\u%04x"):format(c:byte())
  end) .. '"'
end

---@param n number
local function number(n)
  if n ~= n then
    return "NaN"
  elseif n == math.huge or n == -math.huge then
    return n > 0 and "Infinity" or "-Infinity"
  elseif n == math.floor(n) and math.abs(n) < 2 ^ 53 then
    return ("%d"):format(n)
  end
  -- Shortest form that reads back as the same double, like Python's repr.
  for digits = 15, 16 do
    local s = ("%." .. digits .. "g"):format(n)
    if tonumber(s) == n then
      return s
    end
  end
  return ("%.17g"):format(n)
end

---@param v any
---@param indent integer
---@param out string[]
local function encode(v, indent, out)
  local t = type(v)
  if v == vim.NIL or v == nil then
    out[#out + 1] = "null"
  elseif t == "string" then
    out[#out + 1] = quote(v)
  elseif t == "boolean" then
    out[#out + 1] = v and "true" or "false"
  elseif t == "number" then
    out[#out + 1] = number(v)
  elseif t == "table" then
    if next(v) == nil then
      out[#out + 1] = getmetatable(v) == EMPTY_DICT and "{}" or "[]"
      return
    end
    local pad = "\n" .. (" "):rep(indent + 1)
    if vim.islist(v) then
      out[#out + 1] = "["
      for i, x in ipairs(v) do
        out[#out + 1] = (i > 1 and "," or "") .. pad
        encode(x, indent + 1, out)
      end
      out[#out + 1] = "\n" .. (" "):rep(indent) .. "]"
    else
      local keys = vim.tbl_keys(v)
      table.sort(keys)
      out[#out + 1] = "{"
      for i, k in ipairs(keys) do
        out[#out + 1] = (i > 1 and "," or "") .. pad .. quote(k) .. ": "
        encode(v[k], indent + 1, out)
      end
      out[#out + 1] = "\n" .. (" "):rep(indent) .. "}"
    end
  else
    error("cannot write a " .. t .. " to a notebook")
  end
end

--- The notebook file's text.
---@param nb table
---@return string
function M.encode(nb)
  local out = {}
  encode(nb, 0, out)
  out[#out + 1] = "\n"
  return table.concat(out)
end

-- ── cells ⇄ lines ───────────────────────────────────────────────────────────

local HEADER = { code = "# %%", markdown = "# %% [markdown]", raw = "# %% [raw]" }
local KIND = { markdown = "markdown", md = "markdown", raw = "raw" }

--- A source field, as text: Jupyter stores it as a string or a list of lines.
---@param v any
---@return string
local function text(v)
  if type(v) == "table" then
    return table.concat(v)
  end
  return type(v) == "string" and v or ""
end

--- nbformat's layout for a source: lines that keep their "\n".
---@param s string
---@return string[]
local function split_source(s)
  local out = {}
  for line in s:gmatch("[^\n]*\n?") do
    if line ~= "" then
      out[#out + 1] = line
    end
  end
  return out
end

--- Source lines without the trailing blank ones: cells are shown one blank
--- line apart, and a formatter may add more, so trailing blanks never count.
---@param s string
---@return string[]
local function body(s)
  local lines = vim.split(s, "\n", { plain = true })
  while #lines > 0 and not lines[#lines]:find("%S") do
    lines[#lines] = nil
  end
  return lines
end

---@param s string
local function norm(s)
  return table.concat(body(s), "\n")
end

--- A line inside a cell that would read as a cell marker (`# %%`, or an
--- already escaped `# # %%`) gets one more "# " in the buffer.
---@param l string
local function escape(l)
  if l:find("^%s*#[%s#]*%%%%") then
    return (l:gsub("^(%s*)", "%1# ", 1))
  end
  return l
end

---@param l string
local function unescape(l)
  local ws, rest = l:match("^(%s*)# (#[%s#]*%%%%.*)$")
  return ws and ws .. rest or l
end

---@param cell table
---@return "code"|"markdown"|"raw"
local function kind_of(cell)
  return HEADER[cell.cell_type] and cell.cell_type or "raw"
end

--- Buffer lines for a notebook, and each cell's header row (0-based).
---@param nb table
---@return string[] lines, integer[] rows
function M.render(nb)
  local lines, rows = {}, {}
  for i, cell in ipairs(nb.cells) do
    if i > 1 then
      lines[#lines + 1] = ""
    end
    local kind = kind_of(cell)
    rows[i] = #lines
    lines[#lines + 1] = HEADER[kind]
    for _, l in ipairs(body(text(cell.source))) do
      lines[#lines + 1] = escape(kind == "code" and l or (l == "" and "#" or "# " .. l))
    end
  end
  return lines, rows
end

---@class replstudio.Cell
---@field kind "code"|"markdown"|"raw"
---@field source string
---@field row integer 0-based first row (the `# %%` line, if any)
---@field last integer 0-based last non-blank row

--- Cells of a percent-format buffer. Text above the first `# %%` is a code
--- cell of its own.
---@param lines string[]
---@return replstudio.Cell[]
function M.parse(lines)
  local cells, cur = {}, nil
  for i, l in ipairs(lines) do
    if l:find("^%s*#%s*%%%%") then
      local tag = l:match("^%s*#%s*%%%%%s*%[(%w+)%]")
      cur = { kind = KIND[tag and tag:lower()] or "code", lines = {}, row = i - 1, last = i - 1 }
      cells[#cells + 1] = cur
    else
      if not cur and l:find("%S") then
        cur = { kind = "code", lines = {}, row = i - 1, last = i - 1 }
        cells[#cells + 1] = cur
      end
      if cur then
        cur.lines[#cur.lines + 1] = l
        if l:find("%S") then
          cur.last = i - 1
        end
      end
    end
  end
  for _, c in ipairs(cells) do
    for j, l in ipairs(c.lines) do
      l = unescape(l)
      c.lines[j] = c.kind == "code" and l or (l:match("^#%s?(.*)$") or l)
    end
    c.source = norm(table.concat(c.lines, "\n"))
    c.lines = nil
  end
  return cells
end

-- ── matching edited cells to the notebook ───────────────────────────────────

--- Share of lines two sources have in common (0..1), ignoring indentation.
---@param a string
---@param b string
local function similarity(a, b)
  local seen, n, shared = {}, 0, 0
  for l in a:gmatch("[^\n]+") do
    l = vim.trim(l)
    if l ~= "" then
      seen[l] = (seen[l] or 0) + 1
      n = n + 1
    end
  end
  local m = 0
  for l in b:gmatch("[^\n]+") do
    l = vim.trim(l)
    if l ~= "" then
      m = m + 1
      if (seen[l] or 0) > 0 then
        seen[l] = seen[l] - 1
        shared = shared + 1
      end
    end
  end
  return shared / math.max(n, m, 1)
end

--- Best order-keeping pairing of `old[i1..i2]` with `new[j1..j2]`: same kind
--- only, most similar first. When both sides have as many cells, cells pair
--- up in order even with nothing in common (each was edited in place).
---@return table<integer, integer> pair new index -> old index
local function pair_gap(old, new, i1, i2, j1, j2, pair)
  local n, m = i2 - i1 + 1, j2 - j1 + 1
  if n <= 0 or m <= 0 then
    return pair
  end
  local function score(i, j)
    local o, c = old[i1 + i - 1], new[j1 + j - 1]
    if o.kind ~= c.kind then
      return nil
    end
    local s = similarity(o.source, c.source)
    if s > 0 then
      return 1 + s
    end
    return n == m and 0.5 or nil
  end
  local best = {} -- best[i][j]: best total for old[1..i], new[1..j]
  for i = 0, n do
    best[i] = { [0] = 0 }
  end
  for j = 1, m do
    best[0][j] = 0
  end
  local take = {}
  for i = 1, n do
    take[i] = {}
    for j = 1, m do
      local v, how = best[i - 1][j], "up"
      if best[i][j - 1] > v then
        v, how = best[i][j - 1], "left"
      end
      local s = score(i, j)
      if s and best[i - 1][j - 1] + s > v then
        v, how = best[i - 1][j - 1] + s, "pair"
      end
      best[i][j], take[i][j] = v, how
    end
  end
  local i, j = n, m
  while i > 0 and j > 0 do
    local how = take[i][j]
    if how == "pair" then
      pair[j1 + j - 1] = i1 + i - 1
      i, j = i - 1, j - 1
    elseif how == "up" then
      i = i - 1
    else
      j = j - 1
    end
  end
  return pair
end

--- Which old cell each new cell continues: unchanged cells first (longest
--- common subsequence), then the edited ones between them.
---@param old {kind:string, source:string}[]
---@param new {kind:string, source:string}[]
---@return table<integer, integer> pair new index -> old index
function M.align(old, new)
  local n, m = #old, #new
  local ka, kb = {}, {}
  for i, c in ipairs(old) do
    ka[i] = c.kind .. "\0" .. c.source
  end
  for j, c in ipairs(new) do
    kb[j] = c.kind .. "\0" .. c.source
  end
  -- lcs[i][j]: common length of old[i..n] and new[j..m].
  local lcs = {}
  for i = n + 1, 1, -1 do
    local row, below = {}, lcs[i + 1]
    for j = m + 1, 1, -1 do
      if i > n or j > m then
        row[j] = 0
      elseif ka[i] == kb[j] then
        row[j] = below[j + 1] + 1
      else
        row[j] = math.max(below[j], row[j + 1])
      end
    end
    lcs[i] = row
  end
  local pair = {}
  local i, j, gi, gj = 1, 1, 1, 1
  while i <= n and j <= m do
    if ka[i] == kb[j] then
      pair_gap(old, new, gi, i - 1, gj, j - 1, pair)
      pair[j] = i
      i, j = i + 1, j + 1
      gi, gj = i, j
    elseif lcs[i + 1][j] >= lcs[i][j + 1] then
      i = i + 1
    else
      j = j + 1
    end
  end
  pair_gap(old, new, gi, n, gj, m, pair)
  -- Cells moved elsewhere: an unmatched cell with the same text as an
  -- unmatched old one is that cell.
  local free = {}
  local taken = {}
  for _, i2 in pairs(pair) do
    taken[i2] = true
  end
  for i2 = n, 1, -1 do
    if not taken[i2] then
      free[ka[i2]] = free[ka[i2]] or {}
      table.insert(free[ka[i2]], i2)
    end
  end
  for j2 = 1, m do
    local list = not pair[j2] and free[kb[j2]]
    if list and #list > 0 then
      pair[j2] = table.remove(list)
    end
  end
  return pair
end

---@param used table<string, boolean>
local function new_id(used)
  while true do
    local id = (vim.uv.random(4) --[[@as string]]):gsub(".", function(c)
      return ("%02x"):format(c:byte())
    end)
    if not used[id] then
      used[id] = true
      return id
    end
  end
end

--- The notebook after the buffer's edits: matched cells keep their outputs,
--- id and metadata (and their exact source when only trailing blank lines
--- differ); new cells start empty, as in Jupyter.
---@param nb table
---@param cells replstudio.Cell[]
---@return table
function M.merge(nb, cells)
  local old = {}
  local used = {}
  for i, cell in ipairs(nb.cells) do
    old[i] = { kind = kind_of(cell), source = norm(text(cell.source)) }
    if type(cell.id) == "string" then
      used[cell.id] = true
    end
  end
  local pair = M.align(old, cells)
  local with_ids = (tonumber(nb.nbformat) or 4) > 4 or (tonumber(nb.nbformat_minor) or 0) >= 5
  local out = {}
  for j, c in ipairs(cells) do
    local prev = pair[j] and nb.cells[pair[j]]
    local cell
    if prev then
      cell = {}
      for k, v in pairs(prev) do
        cell[k] = v
      end
      if old[pair[j]].source ~= c.source then
        cell.source = split_source(c.source)
      end
    else
      cell = { cell_type = c.kind, metadata = vim.empty_dict(), source = split_source(c.source) }
      if c.kind == "code" then
        cell.execution_count = vim.NIL
        cell.outputs = {}
      end
      if with_ids then
        cell.id = new_id(used)
      end
    end
    out[j] = cell
  end
  local copy = {}
  for k, v in pairs(nb) do
    copy[k] = v
  end
  copy.cells = out
  return copy
end

-- ── outputs as virtual lines ────────────────────────────────────────────────

local IMAGES = { "image/png", "image/jpeg", "image/svg+xml", "image/gif" }

--- Display lines for a code cell's outputs: {text, highlight} pairs.
---@param cell table
---@param max integer
---@return {[1]:string, [2]:string}[]
function M.output_lines(cell, max)
  local out = {}
  local function add(s, hl)
    s = s:gsub("\27%[[%d;]*[A-Za-z]", ""):gsub("\r", ""):gsub("\n$", "")
    for _, l in ipairs(vim.split(s, "\n", { plain = true })) do
      out[#out + 1] = { l, hl }
    end
  end
  for _, o in ipairs(type(cell.outputs) == "table" and cell.outputs or {}) do
    local t = o.output_type
    if t == "stream" then
      add(text(o.text), o.name == "stderr" and "DiagnosticWarn" or "Comment")
    elseif t == "error" then
      add(("%s: %s"):format(text(o.ename), text(o.evalue)), "DiagnosticError")
    elseif t == "execute_result" or t == "display_data" then
      local data = type(o.data) == "table" and o.data or {}
      local image
      for _, mime in ipairs(IMAGES) do
        image = image or (data[mime] and mime)
      end
      if image then
        add("[" .. image .. "]", "Special")
      elseif data["text/plain"] then
        add(text(data["text/plain"]), "Comment")
      elseif next(data) then
        add("[" .. (data["text/html"] and "text/html" or next(data)) .. "]", "Special")
      end
    end
  end
  if #out > max then
    local more = #out - max + 1
    out = vim.list_slice(out, 1, max - 1)
    out[#out + 1] = { ("… %d more lines"):format(more), "NonText" }
  end
  return out
end

local read_file

--- Cell marks still on their line: row -> mark id.
---@param buf integer
---@return table<integer, integer>
local function anchors(buf)
  local out = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, cells_ns, 0, -1, { details = true })) do
    if not m[4].invalid then
      out[m[2]] = m[1]
    end
  end
  return out
end

--- The buffer's cells, and what each code cell shows: its last run here,
--- else its outputs in the notebook as saved.
---@param buf integer
---@return replstudio.Cell[] cells, table<integer, {outputs:table[]}> outs by cell index
local function buffer_outputs(buf)
  local st = state[buf]
  local cells = M.parse(api.nvim_buf_get_lines(buf, 0, -1, false))
  local saved = {}
  for i, cell in ipairs(st.nb.cells) do
    saved[i] = { kind = kind_of(cell), source = norm(text(cell.source)) }
  end
  local pair = M.align(saved, cells)
  local marks, runs, outs = anchors(buf), live[buf] or {}, {}
  for j, c in ipairs(cells) do
    if c.kind == "code" then
      local run = marks[c.row] and runs[marks[c.row]]
      local cell = pair[j] and st.nb.cells[pair[j]]
      outs[j] = run or (cell and cell.cell_type == "code" and cell) or nil
    end
  end
  return cells, outs
end

--- Draw each code cell's outputs under it.
---@param buf integer
local function show_outputs(buf)
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local st = state[buf]
  if not st or not st.outputs then
    return
  end
  local cells, outs = buffer_outputs(buf)
  local nlines = api.nvim_buf_line_count(buf)
  for j, c in ipairs(cells) do
    local lines = outs[j] and M.output_lines(outs[j], config.ipynb.output_lines) or {}
    if #lines > 0 then
      local virt = {}
      for _, l in ipairs(lines) do
        virt[#virt + 1] = { { "│ ", "NonText" }, { l[1], l[2] } }
      end
      -- Above the next cell (above the blank line before it): stays under
      -- the code while lines are added to the cell.
      local nxt, row, above = cells[j + 1], c.last, false
      if nxt then
        row, above = nxt.row, true
        if row - 1 > c.last then
          row = row - 1
        end
      end
      api.nvim_buf_set_extmark(buf, ns, math.min(row, nlines - 1), 0, {
        virt_lines = virt,
        virt_lines_above = above,
      })
    end
  end
end

local redraws = {}

---@param buf integer
local function redraw_soon(buf)
  if redraws[buf] then
    return
  end
  redraws[buf] = true
  vim.defer_fn(function()
    redraws[buf] = nil
    if state[buf] and api.nvim_buf_is_valid(buf) then
      show_outputs(buf)
    end
  end, 30)
end

-- ── outputs from the REPL ───────────────────────────────────────────────────

---@param buf integer
function M.is_notebook(buf)
  return state[buf] ~= nil
end

--- The cell around `row`, named for the REPL ("<buf>:<mark id>"), and the
--- cell's first row of code.
---@param buf integer
---@param row integer 0-based
---@return string|nil token, integer first
function M.token(buf, row)
  if not state[buf] then
    return nil, 0
  end
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local cell
  for _, c in ipairs(M.parse(lines)) do
    if c.row > row then
      break
    end
    cell = c
  end
  if not cell then
    return nil, 0
  end
  local first = cell.row
  if lines[first + 1]:find("^%s*#%s*%%%%") then
    first = first + 1
  end
  while first < cell.last and not lines[first + 1]:find("%S") do
    first = first + 1
  end
  local id = anchors(buf)[cell.row] or api.nvim_buf_set_extmark(buf, cells_ns, cell.row, 0, { invalidate = true })
  return buf .. ":" .. id, first
end

--- Data a hook left in a file (R's plots): inlined as base64.
---@param out table
local function inline_files(out)
  if type(out.data) ~= "table" then
    return
  end
  for mime, v in pairs(out.data) do
    if type(v) == "table" and type(v.file) == "string" then
      local data = read_file(v.file)
      out.data[mime] = data and vim.base64.encode(data) or nil
    end
  end
end

--- Records from the interpreter hooks (see runtime/python/replstudio_nb.py):
--- outputs of cells run in the REPL. The notebook counts as modified.
---@param recs table[]
function M.on_records(recs)
  local touched = {}
  for _, rec in ipairs(recs) do
    local b, id = tostring(rec.cell or ""):match("^(%d+):(%d+)$")
    b, id = tonumber(b), tonumber(id)
    if b and id and state[b] then
      live[b] = live[b] or {}
      local run = live[b][id]
      if rec.reset or not run then
        run = { outputs = {}, keys = {} }
        live[b][id] = run
      end
      if type(rec.count) == "number" then
        run.count = rec.count
      end
      local out = type(rec.output) == "table" and rec.output or nil
      if out then
        inline_files(out)
        local last = run.outputs[#run.outputs]
        if rec.key and run.keys[rec.key] then
          run.outputs[run.keys[rec.key]] = out
        elseif out.output_type == "stream" and last and last.output_type == "stream" and last.name == out.name then
          last.text = text(last.text) .. text(out.text)
        else
          run.outputs[#run.outputs + 1] = out
          if rec.key then
            run.keys[rec.key] = #run.outputs
          end
        end
      end
      touched[b] = true
    end
  end
  for b in pairs(touched) do
    if api.nvim_buf_is_valid(b) then
      vim.bo[b].modified = true
      redraw_soon(b)
    end
  end
end

--- Python's str.splitlines(True), as nbformat stores multi-line text.
---@param s string
---@return string[]
local function splitlines(s)
  local out, i = {}, 1
  while i <= #s do
    local j = s:find("[\r\n\v\f\28\29\30]", i)
    if not j then
      out[#out + 1] = s:sub(i)
      break
    end
    if s:sub(j, j + 1) == "\r\n" then
      j = j + 1
    end
    out[#out + 1] = s:sub(i, j)
    i = j + 1
  end
  return out
end

local SPLIT_MIME = { ["application/javascript"] = true, ["image/svg+xml"] = true }

--- An output as nbformat writes it.
---@param o table
---@return table
local function saved_output(o)
  local c = {}
  for k, v in pairs(o) do
    c[k] = v
  end
  if c.output_type == "stream" then
    c.text = splitlines(text(c.text))
  elseif c.output_type == "execute_result" or c.output_type == "display_data" then
    local data = vim.empty_dict()
    for mime, v in pairs(type(c.data) == "table" and c.data or {}) do
      if type(v) == "string" and (mime:find("^text/") or SPLIT_MIME[mime]) then
        v = splitlines(v)
      end
      data[mime] = v
    end
    c.data = data
    if type(c.metadata) ~= "table" then
      c.metadata = vim.empty_dict()
    end
    if c.output_type == "execute_result" and c.execution_count == nil then
      c.execution_count = vim.NIL
    end
  end
  return c
end

-- ── reading and writing ─────────────────────────────────────────────────────

local LANG = { python = "python", r = "r", julia = "julia" }

--- Filetype for a notebook's language.
---@param nb table
---@return string
function M.lang(nb)
  local meta = type(nb.metadata) == "table" and nb.metadata or {}
  local ks = type(meta.kernelspec) == "table" and meta.kernelspec or {}
  local li = type(meta.language_info) == "table" and meta.language_info or {}
  local lang = ks.language or li.name
  lang = type(lang) == "string" and lang:lower() or "python"
  return LANG[lang] or lang
end

--- For vim.filetype: the notebook's language for an open notebook, else json.
---@param buf integer|nil
---@return string
function M.filetype(buf)
  local st = buf and state[buf]
  return st and st.ft or "json"
end

local function new_notebook()
  return {
    cells = {
      { cell_type = "code", execution_count = vim.NIL, metadata = vim.empty_dict(), outputs = {}, source = {} },
    },
    metadata = {
      kernelspec = { display_name = "Python 3 (ipykernel)", language = "python", name = "python3" },
      language_info = { name = "python" },
    },
    nbformat = 4,
    nbformat_minor = 5,
  }
end

---@param path string
local function mtime(path)
  local st = vim.uv.fs_stat(path)
  return st and { sec = st.mtime.sec, nsec = st.mtime.nsec } or nil
end

---@param path string
---@return string|nil data, string|nil err
function read_file(path)
  local f, err = io.open(path, "rb")
  if not f then
    return nil, err
  end
  local data = f:read("*a")
  f:close()
  return data
end

--- Write through a temporary file, so a failed write never leaves half a
--- notebook behind. Keeps the file's permissions; follows symlinks.
---@param path string
---@param data string
---@return boolean ok, string|nil err
local function write_file(path, data)
  path = vim.uv.fs_realpath(path) or path
  local tmp = path .. ".replstudio~"
  local f, err = io.open(tmp, "wb")
  if not f then
    return false, err
  end
  local ok, werr = f:write(data)
  f:close()
  if not ok then
    os.remove(tmp)
    return false, werr
  end
  local old = vim.uv.fs_stat(path)
  if old then
    vim.uv.fs_chmod(tmp, bit.band(old.mode, 511))
  end
  local renamed, rerr = vim.uv.fs_rename(tmp, path)
  if not renamed then
    os.remove(tmp)
    return false, rerr
  end
  return true
end

---@param buf integer
---@param lines string[]
local function set_lines(buf, lines)
  local undolevels = vim.bo[buf].undolevels
  vim.bo[buf].undolevels = -1
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].undolevels = undolevels
  vim.bo[buf].modified = false
end

--- Run `event`'s autocommands for `buf` as a real read or write would:
--- matched by file name, so global handlers (filetype detection, a plugin
--- manager's lazy loading, format on save) run too.
---@param buf integer
---@param event string
---@param path string
local function doautocmd(buf, event, path)
  api.nvim_buf_call(buf, function()
    api.nvim_exec_autocmds(event, { pattern = path, modeline = false })
  end)
end

---@param msg string
---@param level? integer
local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "replstudio" })
end

--- BufReadCmd: show the notebook as `# %%` cells. A file that is not a
--- notebook this can read opens as its JSON and is written back as is.
---@param buf integer
function M.open(buf)
  local path = vim.fn.fnamemodify(api.nvim_buf_get_name(buf), ":p")
  doautocmd(buf, "BufReadPre", path)
  local nb, raw, err
  if vim.uv.fs_stat(path) then
    raw, err = read_file(path)
    if raw then
      local ok, res = pcall(vim.json.decode, raw)
      if not ok then
        err = "not valid JSON"
      elseif type(res) ~= "table" or type(res.cells) ~= "table" or res.nbformat ~= 4 then
        err = "not an nbformat 4 notebook"
      else
        nb = res
      end
    end
  else
    nb = new_notebook()
  end

  if not nb then
    state[buf] = nil
    set_lines(buf, raw and vim.split(raw:gsub("\n$", ""), "\n", { plain = true }) or {})
    notify(("%s: %s, opened as text"):format(vim.fn.fnamemodify(path, ":t"), err), vim.log.levels.WARN)
  else
    state[buf] = {
      nb = nb,
      ft = M.lang(nb),
      stat = mtime(path),
      outputs = config.ipynb.outputs ~= false,
    }
    set_lines(buf, (M.render(nb)))
  end
  live[buf] = nil
  api.nvim_buf_clear_namespace(buf, cells_ns, 0, -1)

  api.nvim_clear_autocmds({ group = group, buffer = buf })
  api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    callback = function()
      state[buf], live[buf] = nil, nil
    end,
  })
  -- The rest of a normal read: filetype detection (vim.filetype asks
  -- M.filetype), then LSP, treesitter, last cursor position.
  doautocmd(buf, "BufReadPost", path)
  if vim.bo[buf].filetype == "" then -- filetype detection is off
    vim.bo[buf].filetype = M.filetype(buf)
  end
  if nb then
    show_outputs(buf)
  end
end

--- BufWriteCmd: write the buffer's cells into the notebook at `target`.
---@param buf integer
---@param target string
function M.write(buf, target)
  local path = vim.fn.fnamemodify(target, ":p")
  local function real(p)
    return vim.uv.fs_realpath(p) or vim.fs.normalize(p)
  end
  local own = real(path) == real(vim.fn.fnamemodify(api.nvim_buf_get_name(buf), ":p"))
  local st = state[buf]
  local name = vim.fn.fnamemodify(path, ":~:.")
  if own and st and st.stat and vim.v.cmdbang == 0 then
    local now = mtime(path)
    if now and (now.sec ~= st.stat.sec or now.nsec ~= st.stat.nsec) then
      return notify(
        name .. " changed on disk since it was read. :w! writes over it, :e! loads it",
        vim.log.levels.ERROR
      )
    end
  end

  doautocmd(buf, "BufWritePre", path)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local data, cells, nb
  if st then
    cells = M.parse(lines)
    nb = M.merge(st.nb, cells)
    -- Cells run in the REPL since: their outputs replace the saved ones.
    local marks, runs = anchors(buf), live[buf] or {}
    for j, c in ipairs(cells) do
      local run = marks[c.row] and runs[marks[c.row]]
      local cell = nb.cells[j]
      if run and cell.cell_type == "code" then
        cell.outputs = vim.tbl_map(saved_output, run.outputs)
        cell.execution_count = run.count or vim.NIL
      end
    end
    data = M.encode(nb)
  else
    data = table.concat(lines, "\n") .. "\n"
  end
  local ok, err = write_file(path, data)
  if not ok then
    return notify(("Could not write %s: %s"):format(name, err), vim.log.levels.ERROR)
  end
  if own then
    vim.bo[buf].modified = false
    if st then
      st.nb, st.stat = nb, mtime(path)
      live[buf] = nil
      show_outputs(buf)
    end
  end
  api.nvim_echo({ { ('"%s" %s written'):format(name, nb and (#nb.cells .. " cells") or (#lines .. "L")) } }, false, {})
  doautocmd(buf, "BufWritePost", path)
end

--- Show or hide the outputs in the current notebook.
function M.toggle_outputs()
  local buf = api.nvim_get_current_buf()
  local st = state[buf]
  if not st then
    return notify("Not a notebook", vim.log.levels.WARN)
  end
  st.outputs = not st.outputs
  show_outputs(buf)
end

return M
