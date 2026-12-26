# replstudio.nvim

**Run R and Python line by line, see the plot, check the data, all without leaving Vim.**

Sometimes you just want to poke at some code: run a line, look at the plot, glance at the table. Google Colab is great at this because there is nothing to set up. But it lives in a browser tab, away from your editor and your keys, and it has quirks of its own.

replstudio.nvim brings that quick, setup-free loop into Neovim. It is Vim, extended for data science: minimal, snappy, and out of your way.

![replstudio.nvim demo](assets/demo.gif)

<sub>Ghostty + tmux, LazyVim. [Higher-quality MP4](assets/demo.mp4).</sub>

- **Run as you read.** `<Enter>` sends the statement under the cursor and moves to the next: whole functions, loops, pipe and ggplot chains.
- **Plots, right there.** ggplot2, base R, matplotlib and plotnine show up in a side pane as you draw them, with history.
- **No setup.** R and Python are found on their own, on macOS, Linux and Windows. No Python yet? It offers to make a ready-to-use environment with IPython, pandas, matplotlib and plotnine.
- **A parquet viewer that keeps up.** `:e data.parquet` opens any file as a table in a blink, even millions of rows or thousands of columns. Rows and columns stream in as you scroll, so you never wait.
- **Jupyter notebooks as plain code.** `:e analysis.ipynb` opens the notebook as a `# %%` script, outputs shown under each cell. Run cells in the REPL and their output, results, errors and plots become the cell's outputs; `:w` saves them into the notebook as Jupyter would. Unedited cells save byte for byte. No jupytext, no Jupyter, no Python needed to open one.
- **Quarto aware.** Send chunks from a `.qmd`; the code runs in the document's folder, as `quarto render` does.
- **Snappy by design.** Nothing loads until you open an R or Python file, and nothing polls in the background.

## Requirements

- Neovim ≥ 0.11, Treesitter parsers for `r` and `python`
- [snacks.nvim](https://github.com/folke/snacks.nvim) (ships with LazyVim)
- A terminal with kitty graphics (Ghostty, kitty, WezTerm). Under tmux: `set -g allow-passthrough on`
- Optional: `ragg` for R plots, the [Polars CLI](https://github.com/pola-rs/polars/tree/main/crates/polars-cli) ≥ 0.10 for parquet (`uv tool install polars-cli`)

## Install (lazy.nvim)

```lua
{
  "matthewgson/replstudio.nvim",
  ft = { "r", "python", "quarto" },
  cmd = "ReplStudio",
  event = { "BufReadCmd *.parquet", "BufReadCmd *.ipynb" },
  opts = {},
}
```

On LazyVim with the `lang.r` extra, also add `{ "R-nvim/R.nvim", enabled = false }` to free `<Enter>`.

## Keys

Buffer-local in `r`, `python` and `quarto` buffers, under `<leader>i`.

| Key | Action |
|---|---|
| `<Enter>` | Send statement (or selection) and advance |
| `<S-Enter>` / `<leader>ic` | Send cell or Quarto chunk |
| `<leader>ir` | Toggle REPL |
| `<leader>io` | Browse REPL output (`q` back) |
| `<leader>ip` | Toggle plot pane |
| `<leader>il` | Cycle layout: studio → side → focus |
| `<leader>is` | Source file |
| `<leader>ii` / `ix` / `iR` / `iq` | Interrupt / clear / restart / quit |
| `<leader>iz` | Zoom plot |
| `<leader>iD` | Delete all plots |
| `<leader>iv` | Interpreter info |
| `<leader>if` | Find a column by name (parquet files) |
| `[p` / `]p` | Previous / next plot |

In the plot pane: `h`/`l` browse, `o` open, `y` copy path, `s` save, `d` delete, `D` delete all, `z` zoom, `q` hide, `?` list these keys.

In a notebook: cells are `# %%` blocks, markdown and raw cells are `# ` comments under `# %% [markdown]` / `# %% [raw]`. `<S-Enter>` runs a code cell and steps over prose; magics (`%matplotlib`, `!pip`) go to IPython as written. Code runs in the notebook's folder, as in Jupyter. Add, delete, move or edit cells freely: on `:w` each cell is matched to the one it came from, so its outputs follow it; new cells start empty.

Running a cell (`<S-Enter>`, or `<Enter>` from its first line) replaces its outputs with what the run prints, returns, displays, raises and plots, with the execution count; further `<Enter>`s in the same cell add to them. As in Jupyter a whole cell keeps only its last value, and a DataFrame keeps its HTML table. Plots are saved at notebook size (matplotlib, plotnine, base R, ggplot2). The notebook shows as modified until you `:w`; cells you did not run keep their saved outputs. `:ReplStudio outputs` hides or shows the outputs. If a file changed on disk since you opened it, `:w` refuses and `:w!` writes over it.

![Running a notebook's cells in IPython, then saving the outputs](assets/notebook.gif)
<sub>Each cell's output appears under it as it runs; `:w` writes them into `orders.ipynb`. [MP4](assets/notebook.mp4). Recorded with [VHS](https://github.com/charmbracelet/vhs) from [assets/demo/notebook.tape](assets/demo/notebook.tape), whose terminal can't show images, hence `[image/png]` for the plot.</sub>

In a parquet file: `w`/`b` next/previous column, `K` full cell, `gg`/`G` first/last row (`{n}G` row n), `0`/`$` first/last column, `q` close. Only the part around the view is loaded, so `/` searches that part.

## Options (defaults)

```lua
opts = {
  prefix = "<leader>i",          -- false: no <leader> maps
  layout = "studio",
  size = { plots = 0.38, repl = 0.30 },
  float = { width = 0.45, height = 0.55 },
  auto_open_plots = true,
  quarto = { cwd = "file" },     -- .qmd/.ipynb code runs in the file's folder; or "root"
  plot_scale = 1.0,
  parquet = { rows = "auto", max_width = 32 }, -- rows per chunk ("auto": by column count)
  ipynb = { outputs = true, output_lines = 10 },
  r = { cmd = nil },             -- e.g. { "radian" }
  python = {
    cmd = nil,
    venv = "~/.local/share/replstudio/venv",
    packages = { "ipython", "matplotlib", "plotnine", "pandas", "numpy" },
    version = nil,
  },
}
```

Commands: `:ReplStudio start | stop | restart | info | plots [clear] | layout | venv | column <name> | outputs`
