local config = require("replstudio.config")
local parquet = require("replstudio.parquet")

-- ── column types ────────────────────────────────────────────────────────────
eq(
  vim.tbl_map(
    parquet._kind,
    { "BIGINT", "UTINYINT", "DECIMAL(18,2)", "DOUBLE PRECISION", "REAL", "INTERVAL", "TIMESTAMP(3)" }
  ),
  { "num", "num", "num", "num", "num", "time", "time" },
  "numeric and temporal kinds"
)
eq(
  vim.tbl_map(parquet._kind, { "VARCHAR", "BYTEA", "CATEGORICAL", "ENUM('x')", "BOOLEAN", "null" }),
  { "str", "str", "str", "str", "bool", "other" },
  "string, bool, other kinds"
)
eq(
  vim.tbl_map(parquet._kind, { "BIGINT[]", "STRUCT<a INTEGER>", "MAP(VARCHAR, INTEGER)", "array[f64, 2]" }),
  { "nested", "nested", "nested", "nested" },
  "nested kinds"
)
eq(
  vim.tbl_map(
    parquet._type_label,
    { "DOUBLE PRECISION", "BYTEA", "TIMESTAMP WITH TIME ZONE", "DATETIME64(6, 'America/New_York')", "TIMESTAMP(3)" }
  ),
  { "double", "blob", "timestamptz", "timestamptz", "timestamp(3)" },
  "long type names shortened"
)
eq(
  vim.tbl_map(parquet._read, { "BIGINT", "DATE", "VARCHAR", "DOUBLE PRECISION", "REAL", "BYTEA", "DECIMAL(10,2)" }),
  { "raw", "raw", "text", "float", "float", "bytes", "raw" },
  "how plain columns are read"
)
eq(
  vim.tbl_map(parquet._read, {
    "DOUBLE PRECISION[]",
    "VARCHAR[]",
    "array[f64, 1536]",
    "BIGINT[][]",
    "STRUCT<x BIGINT>[]",
    "INTERVAL[]",
    "null[]",
  }),
  { "list", "list", "list", "raw", "raw", "raw", "raw" },
  "lists of plain values are joined in SQL, the rest come as JSON"
)
eq(
  vim.tbl_map(parquet._read, {
    "BYTEA[]",
    "STRUCT<b BYTEA, n BIGINT>",
    "array[binary, 2]",
    "STRUCT<months INTEGER, days INTEGER, nanoseconds INTERVAL(9)>",
  }),
  { "binary", "binary", "binary", "interval" },
  "what polars cannot write or read gets a placeholder"
)

-- ── sql ─────────────────────────────────────────────────────────────────────
local function col(name, type)
  return { name = name, type = type, kind = parquet._kind(type), read = parquet._read(type) }
end
eq(
  parquet._schema_sql("/tmp/it's.parquet"),
  "SELECT count(*) AS n FROM '/tmp/it''s.parquet';\nDESCRIBE '/tmp/it''s.parquet';",
  "schema: single quote doubled"
)
eq(
  parquet._tile_sql("/tmp/it's.parquet", { col("a", "BIGINT"), col('we"ird', "VARCHAR") }, 1000, 3000),
  [[SELECT "a" AS "1", LEFT("we""ird", 256) AS "2" FROM '/tmp/it''s.parquet' LIMIT 1000 OFFSET 3000;]],
  "tile: named columns, quotes doubled, text cut"
)
eq(
  parquet._tile_sql("/d/a[1]*?.parquet", { col("x", "DATE") }, 1, 0):find("'/d/a[[]1][*][?].parquet'", 1, true) ~= nil,
  true,
  "glob characters in a path are escaped"
)
eq(
  parquet._tile_sql("/d/x.parquet", { col("x", "VARCHAR") }, 1, 4, true),
  [[SELECT "x" AS "1" FROM '/d/x.parquet' LIMIT 1 OFFSET 4;]],
  "full value for K"
)

-- ── finding columns ─────────────────────────────────────────────────────────
local named = vim.tbl_map(function(n)
  return { name = n }
end, { "id", "Price", "price_usd", "unit price", "s15", "s150", "s1500" })
eq(parquet._match_columns(named, "s15"), { 5 }, "exact name wins over names containing it")
eq(parquet._match_columns(named, "PRICE"), { 2 }, "then the name in any case")
eq(parquet._match_columns(named, "pric"), { 2, 3, 4 }, "then names containing it, in table order")
eq(parquet._match_columns(named, "zzz"), {}, "no match")

-- ── chunk size ──────────────────────────────────────────────────────────────
eq(
  { parquet._chunk(7), parquet._chunk(31), parquet._chunk(1), parquet._chunk(2000) },
  { 2857, 645, 5000, 333 },
  "auto: cells ÷ loaded columns (at most 60), clamped"
)
config.setup({ parquet = { rows = 300 } })
eq(parquet._chunk(31), 300, "fixed rows per chunk")
config.setup({})

-- ── parsing polars output ───────────────────────────────────────────────────
local N = "\1"
local res = parquet._schema(table.concat({
  '{"n":1234}',
  '{"column_name":"id","column_type":"BIGINT"}',
  '{"column_name":"new\\nline","column_type":"DOUBLE PRECISION"}',
  '{"column_name":"iv","column_type":"STRUCT<months INTEGER, days INTEGER, nanoseconds INTERVAL(9)>"}',
}, "\n") .. "\n")
eq(res.total, 1234, "total rows")
eq(res.cols, {
  { name = "id", type = "bigint", kind = "num", read = "raw" },
  { name = "new\nline", type = "double", kind = "num", read = "float" },
  { name = "iv", type = "interval", kind = "time", read = "interval" },
}, "columns")
eq(parquet._schema("ComputeError"), nil, "garbage is nil")

local function row(line, ...)
  return parquet._row(line, vim.tbl_map(function(t)
    return col("c", t)
  end, { ... }))
end
eq(
  row('{"1":9007199254740993,"2":null,"3":"null","4":true}', "BIGINT", "BIGINT", "VARCHAR", "BOOLEAN"),
  { "9007199254740993", N, "null", "true" },
  "integers keep every digit; NULL is not the text null"
)
eq(
  row([[{"1":"a\nb \"q\" \\","2":"","3":"},{"}]], "VARCHAR", "VARCHAR", "VARCHAR"),
  { 'a\nb "q" \\', "", "},{" },
  "escapes, empty text, brackets in text"
)
eq(
  row([[{"1":{"z":[1,null],"a":"}\"]"},"2":[],"3":5}]], "STRUCT<z BIGINT[], a VARCHAR>", "BIGINT[][]", "BIGINT"),
  { [[{"z":[1,null],"a":"}\"]"}]], "[]", "5" },
  "nested values as their JSON"
)
eq(#row('{"1":["' .. ("x"):rep(999) .. '"]}', "VARCHAR[][]")[1], 256, "long nested values are cut")
eq(row('{"1":"104 105","2":"255 0 17","3":""}', "BYTEA", "BYTEA", "BYTEA"), { "hi", "0xff0011", "" }, "binary: text or hex")
eq((parquet._bytes(("230 151 165 "):rep(400):sub(1, 1024)):gsub("日", "")), "", "binary text cut inside a character")
eq(pcall(row, '{"1":"cut', "VARCHAR"), false, "cut-off output is an error")

-- The CLI calls its output unstable: check it for real where it is installed.
if vim.fn.executable("polars") == 1 then
  local path = vim.fn.tempname() .. "[1].parquet"
  local function run(sql)
    local r = vim.system({ "polars", "--format", "ndjson", "-c", sql }, { text = true }):wait()
    eq(r.code, 0, "polars runs: " .. sql .. (r.stderr or ""))
    return r.stdout
  end
  run(([[COPY (
    SELECT 1 AS i, 'a"b' AS s, 1.5::DOUBLE AS f, NULL::VARCHAR AS e, ARRAY[1, 2] AS l, DATE '2020-01-02' AS d
  ) TO '%s']]):format(path))
  local got = parquet._schema(run(parquet._schema_sql(path)))
  eq(got.total, 1, "polars: row count")
  eq(
    vim.tbl_map(function(c)
      return c.name .. " " .. c.kind .. " " .. c.read
    end, got.cols),
    { "i num raw", "s str text", "f num float", "e str text", "l nested list", "d time raw" },
    "polars: columns"
  )
  local line = vim.trim(run(parquet._tile_sql(path, got.cols, 5, 0)))
  eq(parquet._row(line, got.cols), { "1", 'a"b', "1.5", N, "[1, 2]", "2020-01-02" }, "polars: values")
  vim.fn.delete(path)
end

-- ── layout ──────────────────────────────────────────────────────────────────
config.setup({ parquet = { max_width = 8 } })
local view = {
  cols = {
    { name = "n", type = "bigint", kind = "num" },
    { name = "s", type = "varchar", kind = "str" },
  },
  rows = { { "5", "a long value here" }, { "123", N }, { "7", "日本語テキスト" } },
}
local lines, marks = parquet._layout(view)
eq(view.widths, { 6, 8 }, "widths: header type vs capped value")
eq(view.starts, { 1, 10 }, "display starts")
eq(lines[1], " n      │ s       ", "names line")
eq(lines[2], " bigint │ varchar ", "types line")
eq(lines[3], "────────┼─────────", "rule")
eq(lines[4], "      5 │ a long …", "numbers right, long text truncated")
eq(lines[5], "    123 │ NULL    ", "NULL shown")
eq(lines[6], "      7 │ 日本語… ", "wide chars truncated by display width")
local null = vim.tbl_filter(function(m)
  return m[4] == "ReplStudioParquetNull"
end, marks)
eq(null, { { 4, 12, 16, "ReplStudioParquetNull" } }, "NULL highlight byte span")
eq(
  vim.tbl_map(function(l)
    return vim.fn.strdisplaywidth(l)
  end, lines),
  { 18, 18, 18, 18, 18, 18 },
  "every line the same display width"
)

-- Control characters stay on one line.
view.rows = { { "1", "a\tb\nc" } }
lines = parquet._layout(view)
eq(lines[4], "      1 │ a→b↵c  ", "tab and newline shown as glyphs")

config.setup({})

-- Header names and types are cleaned like cells: a newline in a column name
-- stays on one line, and a wide-character type keeps the columns aligned.
config.setup({ parquet = { max_width = 32 } })
view = {
  cols = {
    { name = "multi\nline", type = "integer", kind = "num" },
    { name = "s", type = 'struct("가" integer)', kind = "nested" },
  },
  rows = { { "1", "{'가': 1}" } },
}
lines = parquet._layout(view)
eq(vim.tbl_filter(function(l)
  return l:find("\n")
end, lines), {}, "no newline in any line")
eq(vim.startswith(lines[1], " multi↵line "), true, "newline in a name shown as a glyph")
eq(
  vim.tbl_map(function(l)
    return vim.fn.strdisplaywidth(l)
  end, lines),
  { 34, 34, 34, 34 },
  "wide-character type: every line the same display width"
)
config.setup({})
