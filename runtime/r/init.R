# replstudio.nvim R hook, loaded through R_PROFILE_USER.
#
# Plots draw onto an off-screen null device; after each top-level command a
# task callback re-renders the current page to PNG (ragg, or quartz/cairo) at the plot pane's
# pixel size, written atomically into $REPLSTUDIO_DIR for Neovim to show.
# Nothing here loads ggplot2 or other packages up front.

# R reads R_PROFILE_USER *instead of* ./.Rprofile and ~/.Rprofile, so chain
# to whichever one R would have used (this keeps renv projects working).
local({
  prof <- Sys.getenv("REPLSTUDIO_R_PROFILE_USER")
  if (!nzchar(prof)) {
    prof <- if (file.exists(".Rprofile")) ".Rprofile" else path.expand("~/.Rprofile")
  }
  if (file.exists(prof)) source(prof, local = FALSE)
})

# Code from a .qmd runs in the document's folder, like `quarto render`. The
# profile above already ran from the project root (renv & co).
local({
  wd <- Sys.getenv("REPLSTUDIO_WD")
  if (nzchar(wd) && dir.exists(wd)) setwd(wd)
})

local({
  dir <- Sys.getenv("REPLSTUDIO_DIR")
  if (!nzchar(dir) || !interactive()) return(invisible())

  st <- new.env(parent = emptyenv())
  st$devs <- integer()   # devices we opened (user's own png()/pdf() are left alone)
  st$page <- 0L          # bumped on every new page
  st$saved_page <- -1L   # page / display-list length of the last PNG
  st$saved_len <- -1L
  st$rev <- 0L
  st$busy <- FALSE       # TRUE while we replay onto the PNG device
  st$png <- NULL        # PNG device that works here, picked on first use
  forced <- Sys.getenv("REPLSTUDIO_R_DEVICE") # ragg | quartz | cairo | default
  if (forced %in% c("ragg", "quartz", "cairo", "default")) st$png <- forced

  # ragg if installed (best text rendering); otherwise the native quartz
  # device on macOS (CRAN R's cairo needs XQuartz), then cairo, then R's
  # default. The first one that actually opens is remembered.
  open_png <- function(file, v) {
    devices <- list(
      ragg = function() ragg::agg_png(file, width = v[1], height = v[2], res = v[3], background = "white"),
      quartz = function() grDevices::png(file, width = v[1], height = v[2], res = v[3], type = "quartz", bg = "white"),
      cairo = function() grDevices::png(file, width = v[1], height = v[2], res = v[3], type = "cairo", bg = "white"),
      default = function() grDevices::png(file, width = v[1], height = v[2], res = v[3], bg = "white")
    )
    if (!is.null(st$png)) {
      before <- grDevices::dev.cur()
      ok <- tryCatch(suppressWarnings({ devices[[st$png]](); TRUE }), error = function(e) FALSE)
      if (ok && grDevices::dev.cur() != before) return(invisible(TRUE))
      st$png <- NULL # forced/remembered device stopped working: detect again
    }
    if (!requireNamespace("ragg", quietly = TRUE)) devices$ragg <- NULL
    if (!isTRUE(capabilities("aqua"))) devices$quartz <- NULL
    for (name in names(devices)) {
      before <- grDevices::dev.cur()
      ok <- tryCatch(suppressWarnings({ devices[[name]](); TRUE }), error = function(e) FALSE)
      if (ok && grDevices::dev.cur() != before) {
        st$png <- name
        return(invisible(TRUE))
      }
    }
    stop("replstudio: no working PNG device")
  }

  # ── notebook outputs ────────────────────────────────────────────────────
  # Commands sent from a notebook cell: what they print, message, raise and
  # plot is recorded for the .ipynb. Neovim writes "<seq>\t<token>\t<flag>"
  # to $REPLSTUDIO_DIR/cell before each command; records go to
  # outputs.jsonl (format: runtime/python/replstudio_nb.py).
  nb <- new.env(parent = emptyenv())
  nb$seq <- ""
  nb$token <- ""
  nb$con <- NULL         # our split sink: console output, also to a file
  nb$file <- file.path(dir, "r_stdout.txt")
  nb$pos <- 0            # bytes of that file already recorded
  nb$count <- 0L
  nb$images <- 0L
  nb$inside <- FALSE     # our own code is running: its conditions are not the user's

  json_str <- function(s) {
    s <- enc2utf8(paste(s, collapse = "\n"))
    s <- gsub("\\", "\\\\", s, fixed = TRUE)
    s <- gsub("\"", "\\\"", s, fixed = TRUE)
    s <- gsub("\n", "\\n", s, fixed = TRUE)
    s <- gsub("\r", "\\r", s, fixed = TRUE)
    s <- gsub("\t", "\\t", s, fixed = TRUE)
    s <- gsub("[\\x01-\\x1f]", "", s, perl = TRUE)
    paste0("\"", s, "\"")
  }
  emit <- function(body) {
    cat("{\"cell\": ", json_str(nb$token), ", ", body, "}\n",
        file = file.path(dir, "outputs.jsonl"), append = TRUE, sep = "")
  }
  read_marker <- function() {
    f <- file.path(dir, "cell")
    m <- if (file.exists(f)) tryCatch(suppressWarnings(readLines(f, n = 1L, warn = FALSE)), error = function(e) character()) else character()
    parts <- if (length(m)) strsplit(m, "\t", fixed = TRUE)[[1]] else character()
    nb$token <- if (length(parts) >= 2L) parts[2] else ""
    if (length(parts) >= 3L && !identical(parts[1], nb$seq)) {
      nb$seq <- parts[1]
      if (nzchar(nb$token) && identical(parts[3], "start")) emit("\"reset\": true")
    }
  }
  arm <- function() {
    if (!is.null(nb$con)) return(invisible())
    nb$con <- file(nb$file, open = "w")
    nb$pos <- 0
    sink(nb$con, split = TRUE)
    nb$depth <- sink.number()
  }
  disarm <- function() {
    if (is.null(nb$con)) return(invisible())
    if (sink.number() == nb$depth) sink()
    try(close(nb$con), silent = TRUE)
    nb$con <- NULL
  }
  # Console output since the last call.
  take_stdout <- function() {
    if (is.null(nb$con)) return("")
    flush(nb$con)
    size <- file.size(nb$file)
    if (is.na(size) || size <= nb$pos) return("")
    rc <- file(nb$file, "rb")
    on.exit(close(rc))
    seek(rc, nb$pos)
    txt <- rawToChar(readBin(rc, "raw", size - nb$pos))
    nb$pos <- size
    txt
  }
  record_stdout <- function() {
    txt <- take_stdout()
    if (nzchar(txt) && nzchar(nb$token)) {
      emit(paste0("\"output\": {\"output_type\": \"stream\", \"name\": \"stdout\", \"text\": ", json_str(txt), "}"))
    }
  }
  record_stderr <- function(txt) {
    if (nb$inside) return(invisible())
    nb$inside <- TRUE
    on.exit(nb$inside <- FALSE)
    read_marker()
    if (!nzchar(nb$token)) return(invisible())
    record_stdout()
    emit(paste0("\"output\": {\"output_type\": \"stream\", \"name\": \"stderr\", \"text\": ", json_str(txt), "}"))
  }
  # A plot, at a notebook's usual size, after the text printed before it.
  record_plot <- function(p, page) {
    read_marker()
    if (!nzchar(nb$token)) return(invisible())
    record_stdout()
    nb$images <- nb$images + 1L
    f <- file.path(dir, sprintf("nb_%04d.png", nb$images))
    open_png(f, c(700, 500, 100))
    ok <- tryCatch({ grDevices::replayPlot(p); TRUE }, error = function(e) FALSE)
    grDevices::dev.off()
    if (!ok) return(invisible())
    emit(paste0(
      "\"key\": \"plot", page, "\", \"output\": {\"output_type\": \"display_data\", \"metadata\": {}, ",
      "\"data\": {\"image/png\": {\"file\": ", json_str(f), "}, \"text/plain\": \"plot without title\"}}"
    ))
  }

  if (identical(Sys.getenv("REPLSTUDIO_NOTEBOOK"), "1")) arm()
  if (exists("globalCallingHandlers", baseenv())) {
    globalCallingHandlers(
      message = function(m) record_stderr(conditionMessage(m)),
      warning = function(w) record_stderr(paste0("Warning message:\n", conditionMessage(w), "\n"))
    )
  }
  local({
    prev <- getOption("error")
    options(error = function() {
      nb$inside <- TRUE
      on.exit(nb$inside <- FALSE)
      read_marker()
      if (nzchar(nb$token)) {
        record_stdout()
        msg <- sub("\n+$", "", geterrmessage())
        emit(paste0(
          "\"output\": {\"output_type\": \"error\", \"ename\": \"Error\", \"evalue\": ",
          json_str(sub("^Error[^:]*: *", "", msg)), ", \"traceback\": [", json_str(msg), "]}"
        ))
        # Task callbacks don't run after an error: count here.
        nb$count <- nb$count + 1L
        emit(paste0("\"count\": ", nb$count))
      }
      if (is.function(prev)) prev() else if (!is.null(prev)) eval(prev, globalenv())
    })
  })

  size <- function() {
    v <- tryCatch(suppressWarnings(scan(file.path(dir, "size"), quiet = TRUE)), error = function(e) NULL)
    if (length(v) == 3 && all(v > 0)) v else c(1000, 750, 144)
  }

  ours <- function() {
    cur <- grDevices::dev.cur()
    cur > 1L && cur %in% st$devs
  }

  # Re-renders when the page changed, or when the pane was resized since
  # (so a layout switch refits the current plot on the next command).
  render <- function() {
    p <- grDevices::recordPlot()
    len <- length(p[[1]])
    if (len == 0L) return(invisible())
    v <- size()
    if (st$page == st$saved_page && len == st$saved_len && identical(v, st$saved_size)) return(invisible())
    st$rev <- if (st$page == st$saved_page) st$rev + 1L else 0L
    st$saved_page <- st$page
    st$saved_len <- len
    st$saved_size <- v
    name <- sprintf("%04d_%03d", st$page, st$rev)
    tmp <- file.path(dir, paste0(".", name, ".tmp"))
    cur <- grDevices::dev.cur()
    st$busy <- TRUE
    inside <- nb$inside
    nb$inside <- TRUE
    on.exit({
      nb$inside <- inside
      st$busy <- FALSE
      if (cur %in% grDevices::dev.list()) grDevices::dev.set(cur)
    })
    open_png(tmp, v)
    ok <- tryCatch({ grDevices::replayPlot(p); TRUE }, error = function(e) FALSE)
    grDevices::dev.off()
    if (ok) file.rename(tmp, file.path(dir, paste0(name, ".png"))) else unlink(tmp)
    if (ok) record_plot(p, st$page)
    invisible()
  }

  # A page about to be replaced (loops, several plots in one chunk) is saved
  # first, so every page a command draws lands in the history. Base graphics
  # only start a new page when par("page") says so (a par(mfrow) grid fills
  # one page).
  before_base <- function(...) {
    st$base_new <- FALSE
    if (st$busy) return(invisible())
    if (grDevices::dev.cur() == 1L) {
      st$base_new <- TRUE # first plot opens a fresh device
    } else if (ours() && isTRUE(graphics::par("page"))) {
      st$base_new <- TRUE
      try(render(), silent = TRUE)
    }
  }
  after_base <- function(...) {
    if (!st$busy && ours() && isTRUE(st$base_new)) st$page <- st$page + 1L
  }
  before_grid <- function(...) {
    if (!st$busy && ours()) try(render(), silent = TRUE)
  }
  after_grid <- function(...) {
    if (!st$busy && ours()) st$page <- st$page + 1L
  }
  setHook("before.plot.new", before_base)
  setHook("plot.new", after_base)
  setHook("before.grid.newpage", before_grid)
  setHook("grid.newpage", after_grid)

  options(device = function(...) {
    grDevices::pdf(NULL, width = 7, height = 7 * 0.75)
    grDevices::dev.control("enable")
    st$devs <- c(st$devs, grDevices::dev.cur())
  })

  # htmlwidgets & friends: the browser (a terminal can't show HTML).
  options(viewer = function(url, ...) utils::browseURL(url))

  invisible(addTaskCallback(function(...) {
    if (ours()) try(render(), silent = TRUE)
    TRUE
  }, name = "replstudio"))

  # After each command (and its plot): the rest of its console output, and a
  # count, for a notebook cell. The first notebook command arms the capture
  # if the session did not start from a notebook.
  invisible(addTaskCallback(function(...) {
    nb$inside <- TRUE
    on.exit(nb$inside <- FALSE)
    read_marker()
    if (nzchar(nb$token)) {
      try(record_stdout(), silent = TRUE)
      nb$count <- nb$count + 1L
      emit(paste0("\"count\": ", nb$count))
      arm()
    } else {
      take_stdout()
    }
    if (!is.null(nb$con) && sink.number() < nb$depth) {
      # Someone closed our sink: arm again when needed.
      try(close(nb$con), silent = TRUE)
      nb$con <- NULL
    } else if (nb$pos > 1e6 && sink.number() == nb$depth) {
      disarm()
      arm()
    }
    TRUE
  }, name = "replstudio-notebook"))
})
