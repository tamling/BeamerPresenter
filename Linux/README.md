# BeamerPresenter for Linux

The Linux port of the presenter console: open a LaTeX **Beamer** PDF (or the
`.tex` itself), get the **console** on your laptop — current slide, next slide,
speaker notes, clock, elapsed timer, overview grid — and a clean **audience
window** for the projector.

Built with [Tauri 2](https://tauri.app) (Rust + WebKitGTK) and
[pdf.js](https://mozilla.github.io/pdf.js/) (vendored, no network needed).

![Presenter console](../docs/screenshots/console.png)

## Features (core console)

- **Two windows** — presenter console + audience. With a second monitor the
  audience window opens there full screen automatically; `F` toggles it.
- **Speaker notes**, both Beamer flavours:
  - `\setbeameroption{show notes on second screen=right}` double-width PDFs:
    the audience sees the left half, the console shows the right half.
  - Plain PDFs: `\note{…}` text is read from the `.tex` next to the PDF
    (exact page mapping via the sibling `.nav` file when present).
- **.tex opening** — uses the sibling PDF, or (after asking) compiles a
  private copy of the folder with `pdflatex` (+ `bibtex` when needed); no
  latexmk, so decks needing biber/makeindex are built outside the app.
- **PowerPoint** — `.pptx`/`.ppt`/`.odp` convert via headless LibreOffice;
  `.pptx` **speaker notes** are read straight from the file and shown in the
  console (the converted PDF alone wouldn't carry them).
- **Whiteboard** (`W`) — free-form scratch boards, drawn in the console and
  mirrored live on the projector: four pen colours, undo/clear, multiple
  boards, dark (dot grid) or light (ink-on-white) style.
- **Thumbnail strip** — zoomable (drag the handle above it), single click
  jumps to a slide; the current one is highlighted and kept in view.
- **Translated twin deck** — `talk-no.pdf` next to `talk-en.pdf` (same page
  count) is detected automatically: the audience sees the original, the
  console shows the translation; `E` toggles.
- **Resume** — reopening a deck continues on the slide you left.
- **Exit choice** — leaving a deck asks: home screen, quit, or cancel.
- **Blackout** (`B`) — audience shows a quiet pulsing dot and the clock.
- **Overview grid** (`G`), slide counter, wall clock, start/stop/reset timer.
- Drop a PDF or `.tex` **anywhere** on the home screen to open it; recents list.

### Keys

`←`/`→`/`Space` slides · `Home`/`End` first/last · `B` blackout · `G` overview ·
`E` translation · `W` whiteboard · `Z` undo stroke · `C` clear board ·
`F` audience full screen · `T` timer start/stop · `R` timer reset

## Building

Prerequisites (once):

```sh
# Debian / Ubuntu
sudo apt install libwebkit2gtk-4.1-dev build-essential curl wget file \
  libxdo-dev libssl-dev libayatana-appindicator3-dev librsvg2-dev
# Fedora
sudo dnf install webkit2gtk4.1-devel openssl-devel curl wget file \
  libappindicator-gtk3-devel librsvg2-devel
# Rust
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
```

Then:

```sh
cd Linux/src-tauri
cargo run            # development
cargo build --release   # → target/release/beamerpresenter
```

### .deb package

```sh
Linux/build-deb.sh   # → Linux/src-tauri/target/release/bundle/deb/*.deb
sudo apt install ./BeamerPresenter_*.deb
# Needs only Rust + dpkg; a Tauri CLI (cargo-tauri or Node/npx) is used
# when present but is not required.
```

Install with `apt install ./…` (not bare `dpkg -i`) so dependencies are
resolved: WebKitGTK, GTK and the XDG portal are hard `Depends`, and
LibreOffice Impress + TeX Live are `Recommends` — apt installs them
by default, `--no-install-recommends` skips them for a minimal install.

No Node/npm needed — the frontend is plain HTML/CSS/JS served from `ui/`,
with pdf.js vendored under `ui/vendor/pdfjs/`.

The vendored copy is **pdfjs-dist 6.5.438**, `legacy/build/`. The same facts are
recorded machine-readably in `ui/vendor/pdfjs/VERSION`, so a pdf.js advisory can
be matched against a version without grepping the minified bundles. Check the
working tree against that file, or move to another release, with:

```sh
Tools/update-pdfjs.sh            # verify the bundles against VERSION
Tools/update-pdfjs.sh 6.6.0      # fetch that release and rewrite VERSION
```

The script downloads from the npm registry into a scratch directory, records
both SHA-256 sums, and leaves the README and a render check to you. pdf.js 6
removed `PDFDocumentProxy.destroy()`; `ui/js/slides.js` tears the document down
through its loading task, which works on 4 and 6 alike.

Optional: TeX Live for compiling `.tex` files
(`sudo apt install texlive-latex-extra`), and LibreOffice for opening
`.pptx`/`.ppt`/`.odp` (`sudo apt install libreoffice-impress`).

## Layout

```
Linux/
  ui/                  # frontend (no build step)
    index.html         #   presenter: home screen + console
    audience.html      #   audience window
    css/night.css      #   Night Console theme (mirrors Theme.swift)
    js/slides.js       #   pdf.js wrapper: load, split detection, half rendering
    js/texnotes.js     #   \note{} + .nav parser (port of TexNotes.swift)
    js/presenter.js    #   console logic
    js/audience.js     #   audience logic
    vendor/pdfjs/      #   vendored pdf.js 6.5.438 (legacy build)
  src-tauri/           # Rust backend
    src/lib.rs         #   commands: file dialog, read files, compile .tex,
                       #   audience window control (second monitor, fullscreen)
```
