// Presenter window: home screen (open / drop / recents) and the console
// (current + next slide, notes, clock, elapsed timer, overview, blackout).
// The audience window renders the same deck itself and follows via events.

"use strict";

(() => {
  const { invoke, convertFileSrc } = window.__TAURI__.core;
  const { listen, emitTo } = window.__TAURI__.event;

  // ---- State ---------------------------------------------------------------

  const state = {
    path: null,      // PDF being presented
    page: 0,
    count: 0,
    split: false,    // Beamer "show notes on second screen=right" layout
    blackout: false,
    notes: new Map(), // pageIndex -> note text (plain-PDF decks only)
    // Whiteboard: boards live outside the PDF, in-memory for the session.
    boards: [],       // [{ strokes: [{color, width, points}] }]
    boardIndex: null, // active board while the whiteboard is up, else null
    boardLight: false,
    penColor: Board.PENS[0].color,
    // Translated twin deck (e.g. the English version of Norwegian slides):
    // shown in the console while showRef is on; the audience always gets
    // the primary deck.
    hasRef: false,
    showRef: false
  };

  const RefSlides = makeSlides();

  const el = (id) => document.getElementById(id);

  // ---- Audience sync -------------------------------------------------------

  function pushDeck() {
    emitTo("audience", "deck", { path: state.path, split: state.split });
  }
  function pushState() {
    emitTo("audience", "state", { page: state.page, blackout: state.blackout });
  }
  function pushBoard() {
    const active = state.boardIndex !== null;
    emitTo("audience", "board", {
      active,
      light: state.boardLight,
      aspect: Slides.slideAspect(),
      strokes: active ? state.boards[state.boardIndex].strokes : []
    });
  }

  // ---- Home screen ---------------------------------------------------------

  const RECENTS_KEY = "recents";
  const RECENTS_MAX = 10;
  const CARDS_MAX = 3;   // up to here: rich cards; more: a compact list
  const loadRecents = () => JSON.parse(localStorage.getItem(RECENTS_KEY) || "[]");
  function addRecent(path) {
    const list = [path, ...loadRecents().filter((p) => p !== path)].slice(0, RECENTS_MAX);
    localStorage.setItem(RECENTS_KEY, JSON.stringify(list));
  }

  function splitName(path) {
    const name = path.split("/").pop();
    const dot = name.lastIndexOf(".");
    return {
      base: dot > 0 ? name.slice(0, dot) : name,
      ext: dot > 0 ? name.slice(dot + 1).toUpperCase() : "PDF",
      dir: path.slice(0, path.length - name.length - 1) || "/"
    };
  }

  function renderRecents() {
    const box = el("recents");
    const list = loadRecents();
    box.innerHTML = "";
    const compact = list.length > CARDS_MAX;
    box.classList.toggle("compact", compact);
    for (const path of list) {
      const { base, ext, dir } = splitName(path);
      const cell = document.createElement("div");
      if (compact) {
        cell.className = "recent-row";
        cell.innerHTML =
          `<span class="row-ext"></span><span class="row-name"></span>
           <span class="row-path"></span>`;
        cell.querySelector(".row-ext").textContent = ext;
        cell.querySelector(".row-name").textContent = base;
        cell.querySelector(".row-path").textContent = dir;
      } else {
        cell.className = "recent-card card";
        cell.innerHTML =
          `<div class="recent-ext"></div>
           <div style="min-width:0">
             <div class="recent-name"></div><div class="recent-path"></div>
           </div>`;
        cell.querySelector(".recent-ext").textContent = ext;
        cell.querySelector(".recent-name").textContent = base;
        cell.querySelector(".recent-path").textContent = path;
      }
      cell.title = path;
      cell.addEventListener("click", () => openAny(path));
      box.appendChild(cell);
    }
  }

  // ---- Per-deck resume -----------------------------------------------------

  const POS_KEY = "lastSlideByPath";
  const loadPositions = () => JSON.parse(localStorage.getItem(POS_KEY) || "{}");
  function savePosition(path, page) {
    const map = loadPositions();
    map[path] = page;
    localStorage.setItem(POS_KEY, JSON.stringify(map));
  }

  // ---- Opening decks -------------------------------------------------------

  function hud(title, detail = "", closable = false) {
    el("hud-title").textContent = title;
    el("hud-detail").textContent = detail;
    el("hud-close").style.display = closable ? "inline-block" : "none";
    el("hud").classList.add("active");
  }
  const hideHud = () => el("hud").classList.remove("active");
  el("hud-close").addEventListener("click", hideHud);

  // Compiling a .tex or converting a PowerPoint runs code from the document,
  // so every route into compile_tex / convert_office — the Open dialog, a drop,
  // a recent — passes through this prompt first. It answers false on Cancel or
  // Escape.
  let trustAnswer = null;   // resolves the open prompt, while there is one

  function askTrust(kind, name) {
    const compile = kind === "compile";
    el("trust-title").textContent = `${compile ? "Compile" : "Convert"} ${name}?`;
    el("trust-detail").textContent = compile
      ? "Compiling runs code from the document. Only compile projects you trust."
      : "Converting opens the document in LibreOffice, which can run code from it. " +
        "Only convert files you trust.";
    el("trust-ok").textContent = compile ? "Compile" : "Convert";
    el("trust-dialog").style.display = "flex";
    el("trust-cancel").focus();   // the safe answer is the default one
    return new Promise((resolve) => { trustAnswer = resolve; });
  }
  function answerTrust(ok) {
    if (!trustAnswer) return;
    const resolve = trustAnswer;
    trustAnswer = null;
    el("trust-dialog").style.display = "none";
    resolve(ok);
  }
  el("trust-ok").addEventListener("click", () => answerTrust(true));
  el("trust-cancel").addEventListener("click", () => answerTrust(false));
  // Capture phase: while the prompt is up it owns the keyboard. Escape cancels;
  // Tab, Enter and Space stay with its buttons; nothing reaches the console.
  document.addEventListener("keydown", (e) => {
    if (!trustAnswer) return;
    if (e.key === "Tab" || e.key === "Enter" || e.key === " ") return;
    if (e.key === "Escape") answerTrust(false);
    e.preventDefault();
    e.stopPropagation();
  }, true);

  // One open at a time: a drop or click while the prompt, a compile or a
  // conversion is in progress is refused rather than queued behind it.
  let opening = false;

  // A picked/dropped file: a .pdf directly; a .tex via its sibling PDF or by
  // compiling it; a PowerPoint/ODP via its sibling PDF or a LibreOffice
  // conversion (mirrors the macOS open flow).
  async function openAny(path) {
    if (opening) return;
    opening = true;
    try {
      await openAnyNow(path);
    } finally {
      opening = false;
    }
  }

  async function openAnyNow(path) {
    const lower = path.toLowerCase();
    const name = path.split("/").pop();
    const viaSiblingOr = async (extRe, kind, title, detail, command, arg) => {
      const sibling = path.replace(extRe, ".pdf");
      if (await invoke("file_exists", { path: sibling })) return openPDF(sibling);
      if (!(await askTrust(kind, name))) return;
      hud(title, detail);
      let result;
      try {
        result = await invoke(command, arg);
      } catch (e) {
        result = { ok: false, log: String(e) };
      }
      hideHud();
      if (result.ok) return openPDF(result.pdf_path);
      hud(`Could not open ${name}`, result.log, true);
    };
    if (lower.endsWith(".tex")) {
      return viaSiblingOr(/\.tex$/i, "compile", `Compiling ${name}…`,
        "Running LaTeX…", "compile_tex", { texPath: path });
    }
    if (/\.(pptx|ppt|odp)$/.test(lower)) {
      return viaSiblingOr(/\.(pptx|ppt|odp)$/i, "convert", `Converting ${name}…`,
        "Using LibreOffice…", "convert_office", { path });
    }
    if (lower.endsWith(".pdf")) return openPDF(path);
    hud("Unsupported file", "Drop a .pdf, .tex, .pptx, .ppt or .odp.", true);
  }

  async function openPDF(path) {
    try {
      const info = await Slides.open(path);
      state.path = path;
      state.count = info.pageCount;
      state.split = info.split;
      // Resume where this deck was left last time (first slide for new decks).
      state.page = Math.min(Math.max(0, loadPositions()[path] || 0), info.pageCount - 1);
      state.blackout = false;
      // Plain single-screen PDFs pull \note{} text from the .tex next to them
      // — or PowerPoint speaker notes from a sibling .pptx (converted decks);
      // split decks carry their notes on the page's right half already.
      state.notes = info.split ? new Map() : await TexNotes.load(path, info.pageCount);
      if (!info.split && state.notes.size === 0) {
        const pptxNotes = await invoke("pptx_notes", { pdfPath: path });
        state.notes = new Map(pptxNotes
          .map((text, i) => [i, text])
          .filter(([, text]) => text && text.trim() !== ""));
      }
    } catch (e) {
      return hud("Could not open PDF", String(e), true);
    }
    await detectReferenceDeck(path);
    addRecent(path);
    el("deck-title").textContent = path.split("/").pop().replace(/\.pdf$/i, "");
    el("home").classList.add("hidden");
    el("console").classList.add("active");
    buildOverview();
    buildStrip();
    pushDeck();
    pushState();
    await invoke("show_audience");
    renderAll();
    if (state.count > MAX_THUMB_CELLS) {
      hud("Very long document", `The strip and the overview show the first ${MAX_THUMB_CELLS} ` +
        `of ${state.count} pages. Use the arrow keys, Home and End to reach the rest.`, true);
    }
  }

  function closeDeck() {
    Slides.close();
    RefSlides.close();
    state.hasRef = false;
    state.showRef = false;
    el("ref-btn").style.display = "none";
    state.path = null;
    state.blackout = false;
    state.boards = [];
    stroke = null;      // a stroke still in progress belongs to no board now
    if (boardActive()) { state.boardIndex = null; setBoardVisible(false); }
    pushBoard();
    invoke("hide_audience");
    stripThumbs.clear();
    overviewThumbs.clear();
    el("strip").innerHTML = "";
    el("ov-grid").innerHTML = "";
    el("console").classList.remove("active");
    el("overview").classList.remove("active");
    el("home").classList.remove("hidden");
    renderRecents();
  }

  // Leaving the presentation: back to the home screen, or quit entirely
  // (mirrors the macOS exit dialog).
  el("close-btn").addEventListener("click", () => {
    if (state.path) el("exit-dialog").style.display = "flex";
  });
  el("exit-home").addEventListener("click", () => {
    el("exit-dialog").style.display = "none";
    closeDeck();
  });
  el("exit-quit").addEventListener("click", () => invoke("quit_app"));
  el("exit-cancel").addEventListener("click", () => {
    el("exit-dialog").style.display = "none";
  });

  // ---- Console rendering ---------------------------------------------------

  /// Scales the rendered current slide to its pane without re-rendering — used
  /// while a resize is in progress; `renderAll` re-renders crisp afterwards.
  function fitCurrentToPane() {
    const canvas = el("current");
    const pane = document.querySelector(".current-pane");
    const cw = parseFloat(canvas.style.width), ch = parseFloat(canvas.style.height);
    if (!cw || !ch) return;
    const scale = Math.min((pane.clientWidth - 36) / cw, (pane.clientHeight - 36) / ch);
    canvas.style.transform = scale > 0 ? `scale(${scale})` : "";
  }

  let renderToken = 0;

  async function renderAll() {
    if (!state.path) return;
    const token = ++renderToken;
    const deck = consoleDeck();
    const deckHalf = deck.isSplit() ? "left" : "full";
    const pane = document.querySelector(".current-pane");
    // The pane is display:none while the whiteboard is up, so its size is 0;
    // rendering then would leave #current an empty box nothing repaints.
    const maxW = pane.clientWidth - 36, maxH = pane.clientHeight - 36;
    if (maxW > 0 && maxH > 0) {
      await deck.render(el("current"), state.page, maxW, maxH, deckHalf);
      if (token !== renderToken) return;   // superseded by a newer pass
      el("current").style.transform = "";
    }

    const nextWrap = document.querySelector(".next-frame");
    const nw = nextWrap.clientWidth - 16;
    if (state.page + 1 < state.count) {
      el("next").style.visibility = "visible";
      await deck.render(el("next"), state.page + 1, nw, nw / deck.slideAspect(),
        deckHalf);
      if (token !== renderToken) return;
    } else {
      el("next").style.visibility = "hidden";
    }

    if (state.split) {
      // Notes are the right half of the current page.
      el("notes").style.display = "none";
      const wrap = el("notes-canvas-wrap");
      wrap.style.display = "flex";
      await Slides.render(el("notes-canvas"), state.page,
        wrap.clientWidth - 24, 1e6, "right");
      if (token !== renderToken) return;
    } else {
      el("notes-canvas-wrap").style.display = "none";
      const notes = el("notes");
      notes.style.display = "block";
      const text = state.notes.get(state.page) || "";
      if (text) notes.innerHTML = NotesMarkup.html(text);
      else notes.textContent = "No notes for this slide.";
      notes.classList.toggle("empty", !text);
    }

    el("counter").textContent = `${state.page + 1} / ${state.count}`;
    const live = el("live");
    live.textContent = state.blackout ? "BLACK" : "LIVE";
    live.classList.toggle("black", state.blackout);
    highlightOverview();
    highlightStrip();
  }

  let resizeTimer = null;
  window.addEventListener("resize", () => {
    fitCurrentToPane();   // follow the window live; crisp re-render once it settles
    clearTimeout(resizeTimer);
    resizeTimer = setTimeout(() => { renderAll(); renderBoard(); }, 120);
  });

  // ---- Whiteboard ----------------------------------------------------------

  const boardActive = () => state.boardIndex !== null;
  const activeBoard = () => state.boards[state.boardIndex];

  function renderBoard(live = null) {
    if (!boardActive()) return;
    const area = el("board-area");
    Board.draw(el("board-canvas"), activeBoard(),
      state.boardLight ? "light" : "dark",
      area.clientWidth, area.clientHeight, Slides.slideAspect(), live);
    el("board-counter").textContent = `${state.boardIndex + 1}/${state.boards.length}`;
  }

  function setBoardVisible(on) {
    document.querySelector(".current-pane").style.display = on ? "none" : "flex";
    el("board-wrap").classList.toggle("active", on);
    el("board-btn").classList.toggle("on", on);
  }

  function toggleBoard() {
    if (!state.path) return;
    if (boardActive()) {
      state.boardIndex = null;
      stroke = null;        // a stroke still in progress is abandoned
      setBoardVisible(false);
      renderAll();          // the slide pane had no size while the board was up
    } else {
      if (state.boards.length === 0) state.boards.push({ strokes: [] });
      state.boardIndex = state.boards.length - 1;
      setBoardVisible(true);
      renderBoard();
    }
    pushBoard();
  }

  function switchBoard(delta) {
    if (!boardActive()) return;
    stroke = null;         // never commit it to the board we are leaving
    const n = state.boards.length;
    state.boardIndex = (state.boardIndex + delta + n) % n;
    renderBoard();
    pushBoard();
  }

  function newBoard() {
    if (!boardActive()) return;
    state.boards.push({ strokes: [] });
    state.boardIndex = state.boards.length - 1;
    renderBoard();
    pushBoard();
  }

  function deleteBoard() {
    if (!boardActive()) return;
    stroke = null;         // it belonged to the board being removed
    state.boards.splice(state.boardIndex, 1);
    if (state.boards.length === 0) state.boards.push({ strokes: [] });
    state.boardIndex = Math.min(state.boardIndex, state.boards.length - 1);
    renderBoard();
    pushBoard();
  }

  function undoStroke() {
    if (!boardActive()) return;
    activeBoard().strokes.pop();
    renderBoard();
    pushBoard();
  }

  function clearBoard() {
    if (!boardActive()) return;
    activeBoard().strokes = [];
    renderBoard();
    pushBoard();
  }

  function toggleBoardStyle() {
    state.boardLight = !state.boardLight;
    el("wb-style").textContent = state.boardLight ? "Dark" : "Light";
    renderBoard();
    pushBoard();
  }

  // Drawing: pointer events on the board canvas, in unit coordinates.
  let stroke = null;      // in-progress {color, width, points}
  let lastLiveEmit = 0;

  function boardPoint(e) {
    const rect = el("board-canvas").getBoundingClientRect();
    return [
      Math.min(1, Math.max(0, (e.clientX - rect.left) / rect.width)),
      Math.min(1, Math.max(0, (e.clientY - rect.top) / rect.height))
    ];
  }

  el("board-canvas").addEventListener("pointerdown", (e) => {
    if (!boardActive() || e.button !== 0) return;
    el("board-canvas").setPointerCapture(e.pointerId);
    stroke = { color: state.penColor, width: Board.RELATIVE_WIDTH, points: [boardPoint(e)] };
  });
  el("board-canvas").addEventListener("pointermove", (e) => {
    if (!stroke) return;
    stroke.points.push(boardPoint(e));
    renderBoard(stroke);
    const now = performance.now();
    if (now - lastLiveEmit > 40) {   // ~25 fps live ink on the projector
      lastLiveEmit = now;
      emitTo("audience", "board-live", stroke);
    }
  });
  const endStroke = () => {
    if (!stroke) return;
    // The board may have been closed mid-stroke, in which case there is no
    // board left to commit to — but the stroke still has to be dropped.
    if (boardActive() && stroke.points.length > 1) activeBoard().strokes.push(stroke);
    stroke = null;
    renderBoard();
    pushBoard();                      // full state; also clears the live stroke
  };
  el("board-canvas").addEventListener("pointerup", endStroke);
  el("board-canvas").addEventListener("pointercancel", endStroke);

  // Toolbar: colour dots + buttons.
  for (const pen of Board.PENS) {
    const dot = document.createElement("button");
    dot.className = "wb-color" + (pen.color === state.penColor ? " on" : "");
    dot.style.background = pen.color;
    dot.title = `Pen: ${pen.name}`;
    dot.addEventListener("click", () => {
      state.penColor = pen.color;
      document.querySelectorAll(".wb-color").forEach((b) => b.classList.remove("on"));
      dot.classList.add("on");
    });
    el("board-toolbar").insertBefore(dot, el("board-toolbar").querySelector(".sep"));
  }
  el("board-btn").addEventListener("click", toggleBoard);
  el("wb-close").addEventListener("click", toggleBoard);
  el("wb-undo").addEventListener("click", undoStroke);
  el("wb-clear").addEventListener("click", clearBoard);
  el("wb-prev").addEventListener("click", () => switchBoard(-1));
  el("wb-next").addEventListener("click", () => switchBoard(1));
  el("wb-new").addEventListener("click", newBoard);
  el("wb-delete").addEventListener("click", deleteBoard);
  el("wb-style").addEventListener("click", toggleBoardStyle);

  // ---- Translated twin deck (reference) ------------------------------------

  // talk-no.pdf <-> talk-en.pdf / talk_en.pdf / talk.en.pdf (and talk.pdf +
  // talk-en.pdf). Only a sibling with the SAME page count counts, so the two
  // decks stay in sync slide by slide. "en" is tried first.
  const LANG_CODES = ["en", "de", "no", "nb", "nn", "da", "sv", "fi",
                      "fr", "es", "it", "nl", "pl"];
  const LANG_SEPS = ["-", "_", "."];

  async function detectReferenceDeck(path) {
    state.hasRef = false;
    state.showRef = false;
    RefSlides.close();
    el("ref-btn").style.display = "none";

    const dir = path.slice(0, path.lastIndexOf("/") + 1);
    const stem = path.split("/").pop().replace(/\.pdf$/i, "");
    let base = stem, own = null;
    outer:
    for (const sep of LANG_SEPS) {
      for (const code of LANG_CODES) {
        if (stem.toLowerCase().endsWith(sep + code)) {
          base = stem.slice(0, stem.length - code.length - sep.length);
          own = code;
          break outer;
        }
      }
    }
    const ordered = ["en", ...LANG_CODES.filter((c) => c !== "en")]
      .filter((c) => c !== own);
    for (const code of ordered) {
      for (const sep of LANG_SEPS) {
        const candidate = `${dir}${base}${sep}${code}.pdf`;
        if (candidate === path) continue;
        if (!(await invoke("file_exists", { path: candidate }))) continue;
        try {
          const info = await RefSlides.open(candidate);
          if (info.pageCount === state.count) {
            state.hasRef = true;
            state.showRef = true;   // that's why the twin exists — read it
            el("ref-btn").style.display = "";
            el("ref-btn").classList.add("on");
            return;
          }
          RefSlides.close();
        } catch (e) { /* unreadable candidate — keep looking */ }
      }
    }
  }

  function toggleReference() {
    if (!state.hasRef) return;
    state.showRef = !state.showRef;
    el("ref-btn").classList.toggle("on", state.showRef);
    renderAll();
  }
  el("ref-btn").addEventListener("click", toggleReference);

  /// The deck the console panes render from (audience/strip stay primary).
  const consoleDeck = () => (state.showRef && state.hasRef ? RefSlides : Slides);

  // ---- Lazy thumbnails -----------------------------------------------------

  /// Paints a cell grid's canvases on demand: a cell is rendered while it is in
  /// (or near) `root`'s viewport and its bitmap is released once it scrolls out
  /// again, so a long deck costs a window of thumbnails instead of one per page
  /// (the macOS strip and overview are lazy the same way). `key()` is the
  /// current render size — a cell painted at an older key is repainted;
  /// `paint(cell, page)` resolves false if it could not render.
  function makeLazyThumbs(root, cellsHost, margin, key, paint) {
    const visible = new Set();
    let observer = null;
    let painting = null;
    let generation = 1;   // bumped when the cells are replaced
    let pumping = 0;      // generation being drained, 0 while idle

    function staleCell() {
      const want = key();
      for (const cell of visible) if (cell.dataset.thumb !== want) return cell;
      return null;
    }

    function release(cell) {
      const canvas = cell.querySelector("canvas");
      canvas.width = canvas.height = 0;   // both grids size their cells in CSS
      delete cell.dataset.thumb;
    }

    async function pump() {
      const gen = generation;
      if (pumping === gen) return;        // already draining this generation
      pumping = gen;
      try {
        for (let cell = staleCell(); cell && gen === generation; cell = staleCell()) {
          cell.dataset.thumb = key();     // claimed before awaiting
          painting = cell;
          const ok = await paint(cell, Number(cell.dataset.page));
          if (painting === cell) painting = null;
          if (ok && !visible.has(cell)) release(cell);   // scrolled out meanwhile
        }
      } finally {
        if (pumping === gen) pumping = 0;
      }
    }

    function clear() {
      observer?.disconnect();
      observer = null;
      visible.clear();
      generation++;   // a pass still awaiting a paint stops at its next step
    }

    /// (Re)starts watching the cells currently in `cellsHost`. Called with the
    /// grid on screen, so the first callback paints what the user can see.
    function watch() {
      clear();
      observer = new IntersectionObserver((entries) => {
        for (const entry of entries) {
          if (entry.isIntersecting) visible.add(entry.target);
          else if (visible.delete(entry.target) && entry.target !== painting) {
            release(entry.target);
          }
        }
        pump();
      }, { root, rootMargin: margin });
      for (const cell of cellsHost.children) observer.observe(cell);
    }

    return { watch, clear, refresh: pump };
  }

  // ---- Thumbnail strip (zoomable, mirrors the macOS strip) -----------------

  let stripHeight = (() => {
    const h = parseFloat(localStorage.getItem("stripHeight"));
    return Number.isFinite(h) ? Math.min(Math.max(h, 50), 200) : 70;
  })();
  // Thumbnails render at 64px buckets and are *displayed* scaled to the live
  // height, so dragging the zoom handle never re-renders per pixel.
  const stripBucket = () => Math.max(64, Math.ceil(stripHeight / 64) * 64);
  let stripCurrent = -1;   // cell marked `current`, so navigation is not O(n)

  const stripThumbs = makeLazyThumbs(el("strip"), el("strip"), "0px 400px",
    () => String(stripBucket()),
    (cell, page) => Slides.render(cell.querySelector("canvas"), page,
      stripBucket() * Slides.slideAspect(), stripBucket(),
      state.split ? "left" : "full"));

  /// The strip and the overview build one DOM cell per page; past this many a
  /// crafted PDF would just be a way to freeze the window, so the rest of the
  /// deck is reached with the keyboard (openPDF says so).
  const MAX_THUMB_CELLS = 5000;
  const thumbCount = () => Math.min(state.count, MAX_THUMB_CELLS);

  function buildStrip() {
    const strip = el("strip");
    stripThumbs.clear();
    strip.innerHTML = "";
    strip.style.setProperty("--thumb-aspect", String(Slides.slideAspect()));
    for (let i = 0; i < thumbCount(); i++) {
      const cell = document.createElement("div");
      cell.className = "strip-cell";
      cell.dataset.page = String(i);
      const canvas = document.createElement("canvas");
      const num = document.createElement("div");
      num.className = "strip-num";
      num.textContent = String(i + 1);
      cell.append(canvas, num);
      cell.addEventListener("click", () => goTo(i));
      strip.appendChild(cell);
    }
    stripCurrent = -1;
    applyStripScale();
    stripThumbs.watch();
  }

  function applyStripScale() {
    el("strip").style.setProperty("--thumb-h", `${stripHeight}px`);
  }

  /// Rescales the strip to the live height and repaints the thumbnails on
  /// screen if the render bucket changed; the rest follow as they scroll in.
  function renderStrip() {
    applyStripScale();
    stripThumbs.refresh();
  }

  function highlightStrip() {
    const cells = el("strip").children;
    cells[stripCurrent]?.classList.remove("current");
    stripCurrent = state.page;
    cells[state.page]?.classList.add("current");
    cells[state.page]?.scrollIntoView({ inline: "center", block: "nearest", behavior: "smooth" });
  }

  // Drag the handle to zoom; re-render crisp at the new bucket on release.
  // Mid-drag, at most one update per frame: the strip height is one CSS
  // variable and the current slide is scaled (not re-rendered) to its shrinking
  // pane — the same pure-scaling path a window resize takes.
  (() => {
    const handle = el("strip-handle");
    let startY = null, startH = null, lastY = null, frame = 0;
    const step = () => {
      frame = 0;
      if (startY === null) return;
      stripHeight = Math.min(Math.max(startH + (startY - lastY), 50), 200);
      applyStripScale();
      fitCurrentToPane();
    };
    handle.addEventListener("pointerdown", (e) => {
      startY = lastY = e.clientY;
      startH = stripHeight;
      el("strip").classList.add("zooming");
      handle.setPointerCapture(e.pointerId);
    });
    handle.addEventListener("pointermove", (e) => {
      if (startY === null) return;
      lastY = e.clientY;
      if (!frame) frame = requestAnimationFrame(step);
    });
    const done = () => {
      if (startY === null) return;
      if (frame) { cancelAnimationFrame(frame); step(); }
      startY = null;
      el("strip").classList.remove("zooming");
      localStorage.setItem("stripHeight", String(stripHeight));
      renderStrip();       // crisp re-render at the final bucket
      renderAll();         // and the current slide at its final pane size
    };
    handle.addEventListener("pointerup", done);
    handle.addEventListener("pointercancel", done);
  })();

  // ---- Navigation ----------------------------------------------------------

  function goTo(page) {
    const p = Math.max(0, Math.min(state.count - 1, page));
    if (p === state.page) return;
    state.page = p;
    if (state.path) savePosition(state.path, p);
    pushState();
    renderAll();
  }
  const next = () => goTo(state.page + 1);
  const previous = () => goTo(state.page - 1);

  function toggleBlackout() {
    state.blackout = !state.blackout;
    pushState();
    renderAll();
  }

  // ---- Overview grid -------------------------------------------------------

  let overviewCurrent = -1;   // see stripCurrent

  // #overview is the scroller; the cells live in #ov-grid inside it.
  const overviewThumbs = makeLazyThumbs(el("overview"), el("ov-grid"), "400px 0px",
    () => "220",
    async (cell, page) => {
      const canvas = cell.querySelector("canvas");
      const ok = await Slides.render(canvas, page, 220,
        220 / Slides.slideAspect(), state.split ? "left" : "full");
      sizeOverviewCanvas(canvas);   // the grid cell drives the size, not the bitmap
      return ok;
    });

  /// An overview canvas fills its grid cell at the slide's aspect, so its box
  /// stays the same whether or not it currently holds a bitmap.
  function sizeOverviewCanvas(canvas) {
    canvas.style.width = "100%";
    canvas.style.height = "auto";
    canvas.style.aspectRatio = String(Slides.slideAspect());
  }

  function buildOverview() {
    const grid = el("ov-grid");
    overviewThumbs.clear();
    grid.innerHTML = "";
    for (let i = 0; i < thumbCount(); i++) {
      const cell = document.createElement("div");
      cell.className = "ov-cell";
      cell.dataset.page = String(i);
      const canvas = document.createElement("canvas");
      sizeOverviewCanvas(canvas);
      const num = document.createElement("div");
      num.className = "ov-num";
      num.textContent = String(i + 1);
      cell.append(canvas, num);
      cell.addEventListener("click", () => {
        el("overview").classList.remove("active");
        overviewThumbs.clear();
        goTo(i);
      });
      grid.appendChild(cell);
    }
    overviewCurrent = -1;
  }

  function toggleOverview() {
    const ov = el("overview");
    const showing = ov.classList.toggle("active");
    // Thumbnails are painted lazily: start watching now the overlay has a box,
    // so the cells on screen render and the rest follow as the user scrolls.
    if (showing) overviewThumbs.watch();
    else overviewThumbs.clear();
    highlightOverview();
  }

  function highlightOverview() {
    const cells = el("ov-grid").children;
    cells[overviewCurrent]?.classList.remove("current");
    overviewCurrent = state.page;
    cells[state.page]?.classList.add("current");
  }

  // ---- Clock & timer -------------------------------------------------------

  const two = (n) => String(n).padStart(2, "0");
  let timerRunning = false;
  let timerAccum = 0;      // seconds accumulated while stopped
  let timerStarted = null; // Date when (re)started

  const elapsedSeconds = () =>
    timerAccum + (timerRunning ? Math.floor((Date.now() - timerStarted) / 1000) : 0);

  function tick() {
    const now = new Date();
    el("clock").textContent = `${two(now.getHours())}:${two(now.getMinutes())}`;
    const s = elapsedSeconds();
    el("timer").textContent =
      s >= 3600 ? `${Math.floor(s / 3600)}:${two(Math.floor((s % 3600) / 60))}:${two(s % 60)}`
                : `${two(Math.floor(s / 60))}:${two(s % 60)}`;
  }
  setInterval(tick, 500);
  tick();

  function toggleTimer() {
    if (timerRunning) {
      timerAccum = elapsedSeconds();
      timerRunning = false;
    } else {
      timerStarted = Date.now();
      timerRunning = true;
    }
    el("timer").classList.toggle("stopped", !timerRunning);
    el("timer-btn").textContent = timerRunning ? "Stop" : "Start";
  }
  function resetTimer() {
    timerAccum = 0;
    timerStarted = Date.now();
    tick();
  }
  el("timer-btn").addEventListener("click", toggleTimer);
  el("timer-reset").addEventListener("click", resetTimer);

  // ---- Keyboard ------------------------------------------------------------

  document.addEventListener("keydown", (e) => {
    if (!state.path || e.ctrlKey || e.metaKey || e.altKey) return;
    // While the exit dialog or the HUD covers the console that overlay owns the
    // keyboard: Escape dismisses it and the presentation shortcuts are
    // swallowed, so a stray Right arrow cannot advance the live projector
    // behind a modal. Tab and Enter stay with the dialog's own buttons.
    if (el("exit-dialog").style.display !== "none" || el("hud").classList.contains("active")) {
      if (e.key === "Tab" || e.key === "Enter") return;
      if (e.key === "Escape") {
        if (el("exit-dialog").style.display !== "none") el("exit-dialog").style.display = "none";
        else if (el("hud-close").style.display !== "none") hideHud();  // not a progress HUD
      }
      e.preventDefault();
      return;
    }
    switch (e.key) {
      case "ArrowRight": case " ": case "PageDown": next(); break;
      case "ArrowLeft": case "PageUp": previous(); break;
      case "Home": goTo(0); break;
      case "End": goTo(state.count - 1); break;
      case "b": case "B": toggleBlackout(); break;
      case "e": case "E": toggleReference(); break;
      case "g": case "G": toggleOverview(); break;
      case "w": case "W": toggleBoard(); break;
      case "z": case "Z": undoStroke(); break;
      case "c": case "C": clearBoard(); break;
      case "t": case "T": toggleTimer(); break;
      case "r": case "R": resetTimer(); break;
      case "f": case "F": invoke("toggle_audience_fullscreen"); break;
      case "Escape":
        if (el("overview").classList.contains("active")) toggleOverview();
        else if (boardActive()) toggleBoard();
        else if (state.blackout) toggleBlackout();
        break;
      default: return;
    }
    e.preventDefault();
  });

  // ---- Drag & drop (whole window, like the macOS home screen) --------------

  listen("tauri://drag-enter", () => el("dropzone").classList.add("targeted"));
  listen("tauri://drag-leave", () => el("dropzone").classList.remove("targeted"));
  listen("tauri://drag-drop", (event) => {
    el("dropzone").classList.remove("targeted");
    const paths = event.payload.paths || [];
    if (paths.length > 0 && !state.path) openAny(paths[0]);
  });

  // ---- Audience handshake --------------------------------------------------

  // The audience window asks for the deck once its scripts are up.
  listen("audience-ready", () => {
    if (state.path) { pushDeck(); pushState(); pushBoard(); }
  });

  // ---- Startup -------------------------------------------------------------

  el("open-btn").addEventListener("click", async () => {
    const path = await invoke("pick_file");
    if (path) openAny(path);
  });

  invoke("latex_engine").then((engine) => {
    el("latex-dot").className = "dot " + (engine ? "ok" : "warn");
    el("latex-status").textContent = engine
      ? `LaTeX ready — ${engine}`
      : "LaTeX not found — install TeX Live to compile .tex";
  });

  invoke("office_engine").then((engine) => {
    el("office-dot").className = "dot " + (engine ? "ok" : "warn");
    el("office-status").textContent = engine
      ? "LibreOffice ready — .pptx supported"
      : "LibreOffice not found — needed to open .pptx";
  });

  // Appearance: Night (dark, default) or Paper (light). Only this console
  // window follows it — the audience window stays Night.
  const applyTheme = (theme) => {
    if (theme === "paper") document.documentElement.dataset.theme = "paper";
    else delete document.documentElement.dataset.theme;
    const label = theme === "paper" ? "Night" : "Paper";
    for (const id of ["theme-btn", "theme-btn-console"]) el(id).textContent = label;
  };
  const toggleTheme = () => {
    const next = document.documentElement.dataset.theme === "paper" ? "night" : "paper";
    try { localStorage.setItem("appearance", next); } catch (e) {}
    applyTheme(next);
  };
  applyTheme(document.documentElement.dataset.theme === "paper" ? "paper" : "night");
  el("theme-btn").addEventListener("click", toggleTheme);
  el("theme-btn-console").addEventListener("click", toggleTheme);

  el("version").textContent = "BeamerPresenter 7.11 · Linux";
  renderRecents();
})();
