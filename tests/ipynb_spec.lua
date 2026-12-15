local ipynb = require("replstudio.ipynb")
local send = require("replstudio.send")

local function read(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return data
end

local raw = read("tests/fixtures/sample.ipynb")
local nb = vim.json.decode(raw)

--- The notebook after replacing the buffer with `lines`.
local function edited(lines)
  return ipynb.merge(nb, ipynb.parse(lines))
end

local function sources(n)
  return vim.tbl_map(function(c)
    return type(c.source) == "table" and table.concat(c.source) or c.source
  end, n.cells)
end

-- ── JSON, as Jupyter writes it ──────────────────────────────────────────────
eq(ipynb.encode(nb) == raw, true, "ipynb: encode reproduces Jupyter's bytes")
eq(
  ipynb.encode(vim.json.decode(read("tests/fixtures/sample_r.ipynb"))),
  read("tests/fixtures/sample_r.ipynb"),
  "ipynb: R / nbformat 4.4"
)
eq(
  ipynb.encode({ a = vim.empty_dict(), b = {}, c = vim.NIL, d = 0.1, e = 1e-05, f = 'q"\\\t\1/é' }),
  '{\n "a": {},\n "b": [],\n "c": null,\n "d": 0.1,\n "e": 1e-05,\n "f": "q\\"\\\\\\t\\u0001/é"\n}\n',
  "ipynb: empty dict vs list, null, floats, escapes"
)

-- ── rendering ───────────────────────────────────────────────────────────────
local lines, rows = ipynb.render(nb)
eq(
  vim.list_slice(lines, 1, 6),
  { "# %% [markdown]", "# # Sales", "#", "# A café ✓ notebook.", "#   indented line", "" },
  "ipynb: markdown as comments"
)
eq(lines[rows[6] + 2], "# # %% this comment looks like a cell marker", "ipynb: marker-like line escaped")
eq(#ipynb.parse(lines), #nb.cells, "ipynb: escaped marker does not split the cell")
eq(ipynb.encode(edited(lines)) == raw, true, "ipynb: unedited buffer writes the same bytes")
eq(ipynb.lang(nb), "python", "ipynb: language from kernelspec")
eq(ipynb.lang(vim.json.decode(read("tests/fixtures/sample_r.ipynb"))), "r", "ipynb: R kernel -> r")

-- ── edits ───────────────────────────────────────────────────────────────────
local function with(f)
  local l = vim.deepcopy(lines)
  f(l)
  return edited(l)
end

-- Edit the code of the print cell (cell 3): outputs and id stay.
local e = with(function(l)
  l[rows[3] + 2] = "print('hello, world')"
end)
eq(e.cells[3].id, "cell0002", "edit: id kept")
eq(#e.cells[3].outputs, 2, "edit: outputs kept")
eq(e.cells[3].source, { "print('hello, world')\n", "sum(x)" }, "edit: new source, nbformat line layout")
eq(e.cells[2], nb.cells[2], "edit: other cells untouched")

-- Insert a cell before the plot: a fresh cell, the plot keeps its image.
e = with(function(l)
  table.insert(l, rows[4] + 1, "# %%")
  table.insert(l, rows[4] + 2, "z = 3")
  table.insert(l, rows[4] + 3, "")
end)
eq(#e.cells, #nb.cells + 1, "insert: one more cell")
eq(
  { e.cells[4].source, e.cells[4].outputs, e.cells[4].execution_count },
  { { "z = 3" }, {}, vim.NIL },
  "insert: empty new cell"
)
eq(#e.cells[4].id, 8, "insert: new cell gets an 8-char id")
eq(e.cells[5].id, "cell0003", "insert: plot cell keeps id")
eq(e.cells[5].outputs, nb.cells[4].outputs, "insert: plot cell keeps its image")

-- Delete the error cell.
e = with(function(l)
  for _ = rows[5], rows[6] - 1 do
    table.remove(l, rows[5] + 1)
  end
end)
eq(
  vim.tbl_map(function(c)
    return c.id
  end, e.cells),
  { "cell0000", "cell0001", "cell0002", "cell0003", "cell0005", "cell0006", "cell0007" },
  "delete: cell gone"
)

-- Move the plot cell to the end: its output moves with it.
e = with(function(l)
  local block = vim.list_slice(l, rows[4] + 1, rows[5])
  for _ = rows[4], rows[5] - 1 do
    table.remove(l, rows[4] + 1)
  end
  l[#l + 1] = ""
  vim.list_extend(l, block)
end)
eq(e.cells[#e.cells].id, "cell0003", "move: cell moved")
eq(e.cells[#e.cells].outputs, nb.cells[4].outputs, "move: outputs moved with it")

-- Edit a cell and insert one right after it, in the same gap: the edited one
-- (most similar) keeps the outputs.
e = with(function(l)
  l[rows[3] + 2] = "print('hello again')"
  table.insert(l, rows[3] + 1, "# %%")
  table.insert(l, rows[3] + 2, "new_thing()")
  table.insert(l, rows[3] + 3, "")
end)
eq(
  { e.cells[3].id ~= "cell0002", #e.cells[3].outputs, e.cells[4].id, #e.cells[4].outputs },
  { true, 0, "cell0002", 2 },
  "edit+insert: outputs follow the similar cell"
)

-- A formatter adding blank lines between cells changes nothing.
e = with(function(l)
  for i = #l, 1, -1 do
    if l[i] == "" then
      table.insert(l, i, "")
    end
  end
end)
eq(ipynb.encode(e) == raw, true, "blank lines: same bytes")

-- Markdown edits come back without the "# " prefix.
e = with(function(l)
  l[2] = "# # Sales 2026"
end)
eq(sources(e)[1], "# Sales 2026\n\nA café ✓ notebook.\n  indented line", "markdown: uncommented")

-- Text above the first marker is a cell of its own.
local cells = ipynb.parse({ "import os", "", "# %%", "x = 1" })
eq(
  vim.tbl_map(function(c)
    return c.source
  end, cells),
  { "import os", "x = 1" },
  "parse: code before the first marker"
)
eq(#ipynb.parse({}), 0, "parse: empty buffer, no cells")

-- New notebook: nbformat 4.4 gets no ids.
local r = vim.json.decode(read("tests/fixtures/sample_r.ipynb"))
e = ipynb.merge(r, ipynb.parse({ "# %%", "y <- 2" }))
eq(e.cells[1].id, nil, "4.4: new cells get no id")

-- ── outputs ─────────────────────────────────────────────────────────────────
eq(
  vim.tbl_map(function(x)
    return x[1]
  end, ipynb.output_lines(nb.cells[3], 10)),
  { "hello", "6" },
  "outputs: stream + result"
)
eq(ipynb.output_lines(nb.cells[4], 10)[1][1], "[image/png]", "outputs: image placeholder")
eq(
  ipynb.output_lines(nb.cells[5], 10)[1],
  { "ZeroDivisionError: division by zero", "DiagnosticError" },
  "outputs: error"
)
local long = { outputs = { { output_type = "stream", name = "stdout", text = ("x\n"):rep(20) } } }
eq(#ipynb.output_lines(long, 5), 5, "outputs: capped")

-- ── cells sent to the REPL ──────────────────────────────────────────────────
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
vim.bo[buf].filetype = "python"
eq(send.pick_cell(buf, 1).text, "", "send: markdown cell sends nothing")
eq(send.pick_cell(buf, 1).next_row, rows[2] + 1, "send: markdown cell moves into the next cell")
eq(
  send.normalize(send.pick_cell(buf, rows[2] + 1).text),
  "%matplotlib inline\nimport math\nx = [1, 2, 3]",
  "send: magics sent as is"
)

-- ── the buffer: open, edit, write ───────────────────────────────────────────
dofile("plugin/replstudio.lua")
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
local path = dir .. "/nb.ipynb"
vim.fn.writefile(vim.split(raw, "\n", { plain = true }), path, "b")

vim.cmd.edit(vim.fn.fnameescape(path))
buf = vim.api.nvim_get_current_buf()
eq(vim.bo[buf].filetype, "python", "buffer: filetype from the kernel")
eq(vim.api.nvim_buf_get_lines(buf, 0, 2, false), { "# %% [markdown]", "# # Sales" }, "buffer: cells shown")
eq({ vim.bo[buf].modified, vim.bo[buf].buftype }, { false, "" }, "buffer: unmodified, normal file")
eq(#vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true }) > 0, true, "buffer: outputs drawn")

vim.cmd("silent write")
eq(read(path) == raw, true, "buffer: :w of an unedited notebook keeps the bytes")

vim.api.nvim_buf_set_lines(buf, rows[3] + 1, rows[3] + 2, false, { "print('bye')" })
vim.cmd("silent write")
local saved = vim.json.decode(read(path))
eq(table.concat(saved.cells[3].source), "print('bye')\nsum(x)", "buffer: edit written")
eq(#saved.cells[3].outputs, 2, "buffer: outputs written back")
eq(vim.bo[buf].modified, false, "buffer: unmodified after write")

-- Changed on disk since read: :w refuses, :w! writes.
vim.uv.fs_utime(path, os.time() + 5, os.time() + 5)
vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "# %% [markdown]" })
vim.bo[buf].modified = true
local notified
local orig = vim.notify
vim.notify = function(msg)
  notified = msg
end
vim.cmd("silent write")
vim.notify = orig
eq(
  vim.bo[buf].modified and (notified or ""):find("changed on disk") ~= nil,
  true,
  "buffer: :w refuses over a newer file"
)
vim.cmd("silent write!")
eq(vim.bo[buf].modified, false, "buffer: :w! writes")

-- Not a notebook: opened as its text and written back unchanged.
local bad = dir .. "/bad.ipynb"
vim.fn.writefile({ "{ not json" }, bad)
vim.notify = function() end
vim.cmd.edit(vim.fn.fnameescape(bad))
vim.notify = orig
eq(
  { vim.bo.filetype, vim.api.nvim_buf_get_lines(0, 0, -1, false) },
  { "json", { "{ not json" } },
  "bad: raw text, json"
)
vim.cmd("silent write")
eq(read(bad), "{ not json\n", "bad: written as is")

-- New notebook.
local fresh = dir .. "/new.ipynb"
vim.cmd.edit(vim.fn.fnameescape(fresh))
eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "# %%" }, "new: one empty code cell")
vim.api.nvim_buf_set_lines(0, 1, 1, false, { "print(1)" })
vim.cmd("silent write")
local made = vim.json.decode(read(fresh))
eq({ made.nbformat, made.nbformat_minor, made.cells[1].source[1] }, { 4, 5, "print(1)" }, "new: valid notebook written")

-- Code runs in the notebook's folder, as in Jupyter.
local detect = require("replstudio.detect")
vim.cmd.edit(vim.fn.fnameescape(path))
eq(detect.workdir(0, "/somewhere/else"), vim.uv.fs_realpath(dir), "workdir: notebook's folder")

-- ── outputs recorded by the REPL ────────────────────────────────────────────
local run_path = dir .. "/run.ipynb"
vim.fn.writefile(vim.split(raw, "\n", { plain = true }), run_path, "b")
vim.cmd.edit(vim.fn.fnameescape(run_path))
buf = vim.api.nvim_get_current_buf()
eq(ipynb.is_notebook(buf), true, "run: is a notebook")

-- Cell 3 (print/sum): a token, and the first code row.
local tok, first = ipynb.token(buf, rows[3] + 2)
eq({ tok ~= nil, first }, { true, rows[3] + 1 }, "run: token and first code row")
eq(ipynb.token(buf, rows[3] + 1), tok, "run: same cell, same token")
local tok2 = ipynb.token(buf, rows[4] + 1)
eq(tok2 ~= tok, true, "run: other cell, other token")

local png = dir .. "/p.png"
vim.fn.writefile({ "PNGDATA" }, png, "b")
ipynb.on_records({
  { cell = tok, reset = true },
  { cell = tok, output = { output_type = "stream", name = "stdout", text = "a\n" } },
  { cell = tok, output = { output_type = "stream", name = "stdout", text = "b\n" } },
  {
    cell = tok,
    output = {
      output_type = "execute_result",
      execution_count = 4,
      data = { ["text/plain"] = "42" },
      metadata = vim.empty_dict(),
    },
  },
  { cell = tok, count = 4 },
  { cell = tok2, reset = true },
  {
    cell = tok2,
    key = "fig1",
    output = { output_type = "display_data", data = { ["image/png"] = "old" }, metadata = vim.empty_dict() },
  },
  {
    cell = tok2,
    key = "fig1",
    output = {
      output_type = "display_data",
      data = { ["image/png"] = { file = png }, ["text/plain"] = "<Figure>" },
      metadata = vim.empty_dict(),
    },
  },
  { cell = "999:1", output = { output_type = "stream", name = "stdout", text = "nowhere" } },
})
eq(vim.bo[buf].modified, true, "run: outputs make the notebook modified")
vim.wait(200)
local shown = {}
for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
  for _, l in ipairs(m[4].virt_lines or {}) do
    shown[#shown + 1] = l[2][1]
  end
end
eq(
  vim.tbl_contains(shown, "42") and vim.tbl_contains(shown, "b") and not vim.tbl_contains(shown, "hello"),
  true,
  "run: new outputs drawn, old ones replaced"
)

-- A line added above the cell: the token still finds it.
vim.api.nvim_buf_set_lines(buf, rows[3], rows[3], false, { "# extra line in the cell before" })
eq(ipynb.token(buf, rows[3] + 3), tok, "run: cell mark follows edits")

vim.cmd("silent write")
local after = vim.json.decode(read(run_path))
local c3, c4 = after.cells[3], after.cells[4]
eq(c3.outputs, {
  { output_type = "stream", name = "stdout", text = { "a\n", "b\n" } },
  {
    output_type = "execute_result",
    execution_count = 4,
    data = { ["text/plain"] = { "42" } },
    metadata = vim.empty_dict(),
  },
}, "save: streams merged, nbformat line layout")
eq(c3.execution_count, 4, "save: execution count")
eq(c3.id, "cell0002", "save: cell id kept")
eq(#c4.outputs, 1, "save: a redrawn figure replaces its first version")
eq(c4.outputs[1].data["image/png"], vim.base64.encode("PNGDATA"), "save: image file inlined as base64")
eq(c4.execution_count, vim.NIL, "save: no count recorded -> null")
eq(after.cells[5].outputs, nb.cells[5].outputs, "save: cells not run keep their outputs")
eq(vim.bo[buf].modified, false, "save: unmodified after")

-- A fresh run of a cell drops the outputs of the one before.
ipynb.on_records({ { cell = tok, reset = true }, { cell = tok, count = 9 } })
vim.cmd("silent write")
after = vim.json.decode(read(run_path))
eq({ after.cells[3].outputs, after.cells[3].execution_count }, { {}, 9 }, "rerun: outputs replaced")

-- The record reader: whole lines only, the rest waits for the next read.
local repl = require("replstudio.repl")
local fake = { dir = dir }
local got = {}
local orig_on = ipynb.on_records
ipynb.on_records = function(recs)
  vim.list_extend(got, recs)
end
local jf = assert(io.open(dir .. "/outputs.jsonl", "w"))
jf:write('{"cell": "1:1", "count": 1}\n{"cell": "1:1", "co')
jf:close()
repl._read_records(fake)
eq(#got, 1, "records: complete line read")
jf = assert(io.open(dir .. "/outputs.jsonl", "a"))
jf:write('unt": 2}\n')
jf:close()
repl._read_records(fake)
eq({ #got, got[2] and got[2].count }, { 2, 2 }, "records: split line completed later")
ipynb.on_records = orig_on

vim.cmd("silent! %bwipeout!")
vim.fn.delete(dir, "rf")
