# The README's notebook demo. From the repository root:
#
#   DEMO_VENV=/path/to/venv vhs assets/demo/notebook.tape
#
# DEMO_VENV: a Python venv with ipython, pandas and matplotlib. The demo
# runs on a copy of assets/demo/demo.ipynb in a temporary folder, with
# your own Neovim config (LazyVim with replstudio.nvim installed). The plot
# pane stays closed: VHS's terminal cannot show images.

Output assets/notebook.gif
Output assets/notebook.mp4

Set Shell zsh
Set FontFamily "JetBrainsMono Nerd Font"
Set FontSize 15
Set Width 1200
Set Height 860
Set Padding 12
Set Theme "TokyoNight"
Set TypingSpeed 60ms
Set Framerate 24

Hide
Type `d=$(mktemp -d) && cp assets/demo/demo.ipynb $d/orders.ipynb && ln -s "$DEMO_VENV" $d/.venv && echo '{"venvPath": ".", "venv": ".venv"}' > $d/pyrightconfig.json && cd $d`
Enter
Type `nvim() { command nvim -c "lua require('replstudio.config').options.auto_open_plots = false" "$@"; }; PS1='%F{blue}%1~%f %F{magenta}❯%f '; clear`
Enter
Sleep 500ms
Show

Sleep 600ms
Type "nvim orders.ipynb" Sleep 400ms Enter
# Cut the start-up (LSP loading notices).
Hide
Sleep 9s
Show
Sleep 2.5s

# Step over the markdown cell, then run each cell (<leader>ic, as <S-Enter>).
Type@40ms " ic" Sleep 1s
Type@40ms " ic" Sleep 6s
Type@40ms " ic" Sleep 2.5s
Type@40ms " ic" Sleep 1s
Type@40ms " ic" Sleep 3s
Type@40ms " ic" Sleep 2.5s

# Save: the outputs go into the notebook.
Type ":w" Sleep 400ms Enter
Sleep 2s
# Hide the REPL: the whole notebook, outputs included.
Type@40ms " ir" Sleep 300ms
Type "gg" Sleep 3.5s

Hide
Type ":qa!" Enter
Sleep 1s
