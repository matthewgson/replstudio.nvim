"""replstudio.nvim notebook outputs.

What a command sent from a notebook cell prints, returns, displays, raises
and plots is recorded as nbformat outputs for that cell, so Neovim can save
them into the .ipynb as Jupyter would.

Before each command, Neovim writes $REPLSTUDIO_DIR/cell as
"<seq>\\t<token>\\t<start|more>"; an empty token means the code is not from a
notebook and nothing is recorded. Records are appended to
$REPLSTUDIO_DIR/outputs.jsonl, one JSON object per line:

  {"cell": token, "reset": true}             a fresh run of the cell
  {"cell": token, "output": {...}, "key": k}  an output (same key: replaces)
  {"cell": token, "count": n}                execution count
"""

import os
import sys

DIR = os.environ.get("REPLSTUDIO_DIR", "")
_MARK = os.path.join(DIR, "cell")
_OUT = os.path.join(DIR, "outputs.jsonl")
_MAX_TEXT = 1_000_000  # characters of stream text kept per command

token = ""  # cell being recorded; "" when not recording
results = True  # record the command's value (a cell keeps only its last)
_plain = False  # plain Python REPL: no hook runs before a command
_seq = None
_pending = []  # [name, text] stream chunks not yet written
_kept = 0  # stream characters recorded in this command
_paused = 0  # >0 while the REPL shows what is already recorded


class _Pause:
    def __enter__(self):
        global _paused
        _paused += 1

    def __exit__(self, *_):
        global _paused
        _paused -= 1


paused = _Pause()


def read_marker():
    """Which cell the next command belongs to (Neovim wrote it just before)."""
    global token, results, _seq, _kept
    try:
        with open(_MARK, encoding="utf-8") as f:
            parts = f.read().rstrip("\n").split("\t")
    except OSError:
        token = ""
        return
    if len(parts) < 3:
        token = ""
        return
    seq, tok, flag = parts[:3]
    token = tok
    results = len(parts) < 4 or parts[3] != "0"
    _kept = 0
    if seq != _seq:
        _seq = seq
        if tok and flag == "start":
            _write({"cell": tok, "reset": True})


def _write(rec):
    import json

    try:
        with open(_OUT, "a", encoding="utf-8") as f:
            f.write(json.dumps(rec, ensure_ascii=False, default=str) + "\n")
    except Exception as e:  # never break the user's session
        sys.__stderr__.write("replstudio: could not record output: %s\n" % e)


def flush_stream():
    """Write pending stdout/stderr text, consecutive chunks merged."""
    global _pending
    if not _pending or not token:
        _pending = []
        return
    chunks, _pending = _pending, []
    merged = []
    for name, text in chunks:
        if merged and merged[-1][0] == name:
            merged[-1][1] += text
        else:
            merged.append([name, text])
    for name, text in merged:
        _write({"cell": token, "output": {"output_type": "stream", "name": name, "text": text}})


def output(out, key=None):
    """Record one output for the current cell, after any pending text."""
    if not token:
        return
    flush_stream()
    rec = {"cell": token, "output": out}
    if key:
        rec["key"] = key
    _write(rec)


def _clean(bundle):
    """A mime bundle as JSON: bytes (PNG, JPEG) as base64 text."""
    import base64

    out = {}
    for mime, value in (bundle or {}).items():
        if isinstance(value, (bytes, bytearray)):
            value = base64.b64encode(value).decode("ascii")
        out[mime] = value
    return out


class Tee:
    """A stream that also keeps what a recorded command writes to it."""

    def __init__(self, stream, name):
        self._stream = stream
        self._name = name

    def write(self, s):
        global _kept
        if token and not _paused and isinstance(s, str) and s:
            if _kept < _MAX_TEXT:
                keep = s[: _MAX_TEXT - _kept]
                _kept += len(keep)
                if _kept >= _MAX_TEXT:
                    keep += "\n[output truncated]\n"
                _pending.append((self._name, keep))
        return self._stream.write(s)

    def writelines(self, lines):
        for line in lines:
            self.write(line)

    def __getattr__(self, name):
        return getattr(self._stream, name)


def figure(fig, page):
    """A figure drawn for the plot pane, as the notebook would show it."""
    if _plain:
        _plain_mark()
    if not token:
        return
    import base64
    import io

    buf = io.BytesIO()
    try:
        fig.savefig(buf, format="png", bbox_inches="tight")
    except Exception:
        return
    data = {"image/png": base64.b64encode(buf.getvalue()).decode("ascii"), "text/plain": repr(fig)}
    output({"output_type": "display_data", "data": data, "metadata": {}}, key="fig%d" % page)


# ── IPython ──────────────────────────────────────────────────────────────────


_MPL_IMAGES = ("image/png", "image/jpeg", "image/svg+xml", "application/pdf")


def install_ipython(ip):
    depth = [0]
    saved = []
    formatter = ip.display_formatter
    terminal_types = list(formatter.active_types)

    def pre_run_cell(*_):
        depth[0] += 1
        if depth[0] > 1:  # a nested run_cell (long code sent through a file)
            return
        read_marker()
        if token:
            saved[:] = [sys.stdout, sys.stderr]
            sys.stdout = Tee(sys.stdout, "stdout")
            sys.stderr = Tee(sys.stderr, "stderr")
            # Every format Jupyter would keep (a DataFrame's HTML table too);
            # the terminal still prints text/plain only.
            formatter.active_types = list(formatter.formatters)

    def post_run_cell(result=None):
        depth[0] = max(0, depth[0] - 1)
        if depth[0] > 0:
            return
        if token:
            flush_stream()
            n = getattr(result, "execution_count", None)
            if n is not None:
                _write({"cell": token, "count": n})
        if saved:
            sys.stdout, sys.stderr = saved
            saved[:] = []
            formatter.active_types = list(terminal_types)

    ip.events.register("pre_run_cell", pre_run_cell)
    ip.events.register("post_run_cell", post_run_cell)

    dh = ip.displayhook
    compute = dh.compute_format_data

    def compute_format_data(result):
        data, md = compute(result)
        if token and results:
            kept = _clean(data)
            if type(result).__module__.startswith("matplotlib"):
                # Figures are recorded as they are drawn, not again here.
                for mime in _MPL_IMAGES:
                    kept.pop(mime, None)
            if kept:  # empty: drawn by its own display hook (a ggplot)
                out = {
                    "output_type": "execute_result",
                    "execution_count": dh.prompt_count,
                    "data": kept,
                    "metadata": md or {},
                }
                output(out)
        return data, md

    dh.compute_format_data = compute_format_data
    for name in ("write_output_prompt", "write_format_data", "finish_displayhook"):
        _quiet(dh, name)

    dp = ip.display_pub
    publish = dp.publish

    def publish_(data, metadata=None, *args, **kwargs):
        if token and not kwargs.get("update"):
            output({"output_type": "display_data", "data": _clean(data), "metadata": metadata or {}})
        with paused:
            return publish(data, metadata, *args, **kwargs)

    dp.publish = publish_

    show = ip._showtraceback

    def _showtraceback(etype, evalue, stb):
        if token:
            name = getattr(etype, "__name__", str(etype))
            output({"output_type": "error", "ename": name, "evalue": str(evalue), "traceback": list(stb or [])})
        with paused:
            return show(etype, evalue, stb)

    ip._showtraceback = _showtraceback


def _quiet(obj, name):
    """While obj.name runs, what it prints is not recorded again."""
    fn = getattr(obj, name, None)
    if fn is None:
        return

    def wrapper(*args, **kwargs):
        with paused:
            return fn(*args, **kwargs)

    setattr(obj, name, wrapper)


# ── plain Python REPL ────────────────────────────────────────────────────────

_stale = True  # a prompt was shown: read the marker before the next record


def _plain_mark():
    global _stale
    if _stale:
        _stale = False
        read_marker()


class PlainTee(Tee):
    def write(self, s):
        if not _paused and isinstance(s, str) and s:
            _plain_mark()
        return Tee.write(self, s)


def install_plain():
    global _plain
    _plain = True
    sys.stdout = PlainTee(sys.stdout, "stdout")
    sys.stderr = PlainTee(sys.stderr, "stderr")
    prev_hook = sys.excepthook

    def excepthook(etype, value, tb):
        _plain_mark()
        if token:
            import traceback

            stb = traceback.format_exception(etype, value, tb)
            output({"output_type": "error", "ename": etype.__name__, "evalue": str(value), "traceback": stb})
        with paused:
            prev_hook(etype, value, tb)

    sys.excepthook = excepthook


def plain_displayhook(prev):
    def hook(value):
        # A ggplot is drawn into the pane (and recorded as a figure) instead.
        if value is not None and not type(value).__module__.startswith("plotnine"):
            _plain_mark()
            if token and results:
                output(
                    {
                        "output_type": "execute_result",
                        "execution_count": None,
                        "data": {"text/plain": repr(value)},
                        "metadata": {},
                    }
                )
        with paused:
            prev(value)

    return hook


def plain_after_command():
    """At the prompt: the command is over."""
    global _stale
    if token:
        flush_stream()
    _stale = True
