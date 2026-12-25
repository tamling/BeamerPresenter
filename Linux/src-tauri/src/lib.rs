use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

/// Cap for a note source beside a deck — real .tex/.nav files are tiny, and a
/// huge (or sparse) one next to an untrusted deck would exhaust memory.
const MAX_TEXT_BYTES: u64 = 16 * 1024 * 1024;

/// Reads a text file as UTF-8, falling back to Latin-1 (like the macOS app's
/// TexNotes reader) so older .tex files still parse. None above the cap.
fn read_text_lossy(path: &Path) -> Option<String> {
    read_lossy_from(fs::File::open(path).ok()?)
}

fn read_lossy_from(file: fs::File) -> Option<String> {
    use std::io::Read;
    let mut bytes = Vec::new();
    file.take(MAX_TEXT_BYTES + 1).read_to_end(&mut bytes).ok()?;
    if bytes.len() as u64 > MAX_TEXT_BYTES {
        return None;
    }
    match String::from_utf8(bytes) {
        Ok(s) => Some(s),
        Err(e) => Some(e.into_bytes().iter().map(|&b| b as char).collect()),
    }
}

/// Native "Open" dialog (via the XDG portal, so it matches the desktop theme).
#[tauri::command]
async fn pick_file() -> Option<String> {
    rfd::AsyncFileDialog::new()
        .add_filter("Presentations", &["pdf", "tex", "pptx", "ppt", "odp"])
        .pick_file()
        .await
        .map(|f| f.path().to_string_lossy().into_owned())
}

#[tauri::command]
fn file_exists(path: String) -> bool {
    Path::new(&path).is_file()
}

/// Grants the WebViews read access to one PDF through the asset protocol.
///
/// The protocol's configured scope is empty, so `convertFileSrc` resolves to
/// nothing until a deck is allowed here: a script that got into the page cannot
/// turn `asset://` into a read of the whole disk, it can only re-request files
/// the user already opened. Called from slides.js before each document is
/// loaded, which is the one place every deck passes through — the presenter and
/// the audience window both go through it.
#[tauri::command]
fn allow_deck(app: tauri::AppHandle, path: String) -> bool {
    use tauri::Manager;
    let file = PathBuf::from(&path);
    // Only an existing PDF, and only by its real path: the asset protocol has no
    // business serving anything else, and a symlink would widen the grant to
    // wherever it points.
    let Ok(real) = file.canonicalize() else { return false };
    if !real.is_file() || !real.extension().is_some_and(|e| e.eq_ignore_ascii_case("pdf")) {
        return false;
    }
    app.asset_protocol_scope().allow_file(&real).is_ok()
}

/// Text of a file (for .tex / .nav parsing in the frontend); None if unreadable
/// or not one of those two note sources — the only ones the frontend asks for,
/// so the command is not a read of anything else on the machine.
///
/// Async, so a slow disk does not stall the event loop; and only a regular
/// file is opened — opening a FIFO named `talk.tex` would block for ever.
#[tauri::command(async)]
fn read_text(path: String) -> Option<String> {
    let path = Path::new(&path);
    if !path.extension().is_some_and(|e| {
        e.eq_ignore_ascii_case("tex") || e.eq_ignore_ascii_case("nav")
    }) {
        return None;
    }
    // A deck folder can ship `talk.tex -> ~/secret`: the link is refused, not
    // followed into the WebView.
    let (file, _) = open_regular(path)?;
    read_lossy_from(file)
}

/// Opens `path` only if it is a regular file itself, not a link to one: lstat,
/// then a check that the opened handle is that same file, so a swap between the
/// two is caught too.
fn open_regular(path: &Path) -> Option<(fs::File, fs::Metadata)> {
    use std::os::unix::fs::MetadataExt;
    let meta = fs::symlink_metadata(path).ok().filter(|m| m.is_file())?;
    let file = fs::File::open(path).ok()?;
    let opened = file.metadata().ok()?;
    (opened.is_file() && opened.dev() == meta.dev() && opened.ino() == meta.ino()).then_some((file, opened))
}

#[derive(serde::Serialize)]
pub struct CompileResult {
    pub ok: bool,
    pub pdf_path: Option<String>,
    pub log: String,
}

/// How long one LaTeX or BibTeX run may take before it is killed — a heavy
/// Beamer deck can take minutes, but a non-terminating one would otherwise hang
/// the open for ever.
const LATEX_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(300);

/// The engines tried, in order. latexmk is deliberately not among them: it
/// parses the .aux the document writes and hands names from it to Perl's
/// two-argument `open` and to a shell, so a deck could run commands through it
/// whatever flags it was given.
const LATEX_ENGINES: [&str; 3] = ["pdflatex", "xelatex", "lualatex"];

/// What a failed compile adds below the log: the app now runs the engine (and
/// BibTeX) directly, so anything else a deck's build needs is out of reach.
const COMPILE_HINT: &str = "\n\nBeamerPresenter compiles in a private copy of the folder with pdflatex \
(and BibTeX when needed) only. Decks that need biber, makeindex, latexmk rules or files outside \
their own folder must be built outside the app — compile it in a terminal and open the PDF instead.";

/// Limits for the private copy of a deck's folder: a talk is a .tex and a few
/// figures, not a home directory.
const COPY_MAX_DEPTH: usize = 8;
const COPY_MAX_ENTRIES: usize = 5000;
const COPY_MAX_BYTES: u64 = 200 * 1024 * 1024;

/// Build products left in the deck's folder by an earlier (possibly hostile)
/// run. Never copied: the engine reads its .aux back at `\begin{document}`, so
/// a planted one would be executed as TeX before the deck's own code even runs.
const BUILD_PRODUCTS: [&str; 10] =
    ["aux", "toc", "nav", "snm", "out", "bbl", "blg", "log", "fls", "fdb_latexmk"];

/// Compiles a .tex and puts `<name>.pdf` next to it. Returns that PDF's path.
///
/// The frontend asks the user first (compiling runs code from the document);
/// this side then keeps what that code can reach small. The folder is copied to
/// a private temp dir without links, special files or stale build products,
/// the engine runs there directly with shell escape off and kpathsea's paranoid
/// file limits, and only the finished PDF (plus Beamer's .nav page map, for the
/// notes) is copied back.
#[tauri::command(async)]
fn compile_tex(tex_path: String) -> CompileResult {
    let fail = |log: String| CompileResult { ok: false, pdf_path: None, log };
    let tex = PathBuf::from(&tex_path);
    let (Some(dir), Some(stem)) = (tex.parent(), tex.file_stem().and_then(|s| s.to_str())) else {
        return fail("Not a .tex file.".into());
    };
    if !tex.extension().is_some_and(|e| e.eq_ignore_ascii_case("tex")) {
        return fail("Not a .tex file.".into());
    }
    // The copy skips links, so a linked .tex would silently go missing there.
    match fs::symlink_metadata(&tex) {
        Ok(m) if m.is_file() => {}
        Ok(_) => return fail(format!("{} is a link or not a regular file — open the file it points to instead.", tex.display())),
        Err(e) => return fail(format!("{}: {e}", tex.display())),
    }
    let Some((engine, exe)) = latex_binary() else {
        return fail("No LaTeX found — install TeX Live (e.g. texlive-latex-extra) to compile .tex files.".into());
    };
    let bibtex = which("bibtex");
    let work = match PrivateDir::new("tex") {
        Ok(w) => w,
        Err(e) => return fail(format!("Could not create a private build folder: {e}")),
    };
    let pdf_name = format!("{stem}.pdf");
    if let Err(e) = copy_deck(dir, work.path(), &pdf_name) {
        return fail(e);
    }
    let shipped_bbl = dir.join(format!("{stem}.bbl"));
    if let Err(log) = run_latex(engine, &exe, bibtex.as_deref(), work.path(), stem, &shipped_bbl) {
        return fail(log + COMPILE_HINT);
    }
    let built = work.path().join(&pdf_name);
    if !fs::symlink_metadata(&built).is_ok_and(|m| m.is_file()) {
        return fail(format!("{engine} finished without producing {pdf_name}.{COMPILE_HINT}"));
    }
    // The .nav is Beamer's frame-to-page map, which TexNotes reads beside the
    // .tex to put each \note on its overlay pages; without a fresh one, notes
    // would land on the wrong pages (or follow a stale map). Plain data the
    // frontend parses itself, so it may come back too; failing to place it
    // (a link there, say) only costs the exact mapping, not the compile.
    let nav_name = format!("{stem}.nav");
    let built_nav = work.path().join(&nav_name);
    if fs::symlink_metadata(&built_nav).is_ok_and(|m| m.is_file()) {
        let _ = place_file(&built_nav, &dir.join(&nav_name));
    }
    let dest = dir.join(&pdf_name);
    match place_file(&built, &dest) {
        Ok(()) => CompileResult { ok: true, pdf_path: Some(dest.to_string_lossy().into_owned()), log: String::new() },
        Err(e) => fail(e),
    }
    // `work` is dropped here, removing the copy and everything the run wrote.
}

/// Which LaTeX engine is installed, and the executable it resolves to.
fn latex_binary() -> Option<(&'static str, PathBuf)> {
    LATEX_ENGINES.into_iter().find_map(|name| which(name).map(|exe| (name, exe)))
}

/// Command line for one engine pass. `./` keeps a file name starting with `-`
/// from being read as an option.
fn latex_args(stem: &str) -> Vec<String> {
    vec![
        "-no-shell-escape".into(),
        "-interaction=nonstopmode".into(),
        "-halt-on-error".into(),
        format!("./{stem}.tex"),
    ]
}

/// kpathsea limits for every tool of a compile: no shell escape at all, and
/// reads and writes only by relative name below the working directory — no
/// dot files, no `..`, no absolute paths (TeX's own trees are still found by
/// search). The copy holds no links, so "below the working directory" really
/// is the copy.
const LATEX_ENV: [(&str, &str); 3] = [("shell_escape", "f"), ("openin_any", "p"), ("openout_any", "p")];

fn latex_command(exe: &Path, cwd: &Path) -> Command {
    let mut cmd = Command::new(exe);
    // Paranoid mode still allows absolute paths below $TEXMFOUTPUT, which would
    // reach outside the copy.
    cmd.envs(LATEX_ENV).env_remove("TEXMFOUTPUT").current_dir(cwd);
    cmd
}

/// Engine twice; if the document asked for a bibliography, BibTeX and then the
/// engine twice more. When BibTeX fails (or is missing) and the deck's folder
/// ships its own `<stem>.bbl` — arXiv-style sources often have no .bib — that
/// .bbl is used instead. `Err` carries the log tail to show.
fn run_latex(engine: &str, exe: &Path, bibtex: Option<&Path>, cwd: &Path, stem: &str, shipped_bbl: &Path) -> Result<(), String> {
    let pass = || {
        let mut cmd = latex_command(exe, cwd);
        cmd.args(latex_args(stem));
        run_step(engine, cmd, |s| s.success())
    };
    pass()?;
    pass()?;
    if !aux_wants_bibtex(&cwd.join(format!("{stem}.aux"))) {
        return Ok(());
    }
    let bib = match bibtex {
        Some(bibtex) => {
            let mut cmd = latex_command(bibtex, cwd);
            cmd.arg(format!("./{stem}"));
            // 1 means warnings only (an unused entry, a missing field): not a failure.
            run_step("bibtex", cmd, |s| matches!(s.code(), Some(0 | 1)))
        }
        None => Err("This document has a bibliography, but bibtex is not installed.".into()),
    };
    if let Err(log) = bib {
        if copy_regular_file(shipped_bbl, &cwd.join(format!("{stem}.bbl"))).is_err() {
            return Err(log);
        }
    }
    pass()?;
    pass()
}

/// Copies one regular file (never through a link, at most MAX_TEXT_BYTES) to
/// `to`, replacing whatever a failed tool run left there.
fn copy_regular_file(from: &Path, to: &Path) -> std::io::Result<()> {
    let not_regular = || std::io::Error::other("not a regular file");
    let (file, meta) = open_regular(from).ok_or_else(not_regular)?;
    if meta.len() > MAX_TEXT_BYTES {
        return Err(std::io::Error::other("too large"));
    }
    match fs::remove_file(to) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
        _ => {}
    }
    let mut output = fs::OpenOptions::new().write(true).create_new(true).open(to)?;
    std::io::copy(&mut std::io::Read::take(file, MAX_TEXT_BYTES), &mut output)?;
    Ok(())
}

/// Runs one tool to completion, mapping a failure or timeout to the log tail.
fn run_step(name: &str, cmd: Command, ok: impl Fn(&std::process::ExitStatus) -> bool) -> Result<(), String> {
    match run_with_timeout(cmd, LATEX_TIMEOUT) {
        Ok(Some(out)) if ok(&out.status) => Ok(()),
        Ok(Some(out)) => {
            let log = String::from_utf8_lossy(&out.stdout).into_owned() + &String::from_utf8_lossy(&out.stderr);
            Err(tail(&log, 40))
        }
        Ok(None) => Err(format!("{name} ran for more than {} s and was stopped.", LATEX_TIMEOUT.as_secs())),
        Err(e) => Err(format!("{name}: {e}")),
    }
}

/// Whether the engine's .aux names bibliography databases (`\bibdata`), i.e.
/// the document wants BibTeX.
fn aux_wants_bibtex(aux: &Path) -> bool {
    read_text_lossy(aux).is_some_and(|s| s.contains("\\bibdata"))
}

/// A fresh directory only this user can enter, removed with everything in it
/// when dropped.
struct PrivateDir(PathBuf);

impl PrivateDir {
    fn new(kind: &str) -> std::io::Result<Self> {
        use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
        use std::sync::atomic::{AtomicU64, Ordering};
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let base = std::env::temp_dir();
        for _ in 0..16 {
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.subsec_nanos())
                .unwrap_or(0);
            let name = format!(
                "beamerpresenter-{kind}-{}-{}-{nanos:08x}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            );
            let path = base.join(name);
            // mkdir fails on anything already there — a planted directory or a
            // link included — so a successful create is a directory we made.
            match fs::DirBuilder::new().mode(0o700).create(&path) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e),
            }
            let dir = PrivateDir(path);
            let meta = fs::symlink_metadata(&dir.0)?;
            if !meta.is_dir() || meta.uid() != current_uid() || meta.permissions().mode() & 0o077 != 0 {
                return Err(std::io::Error::other("temp folder is not private"));
            }
            return Ok(dir);
        }
        Err(std::io::Error::other("no unused temp folder name"))
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for PrivateDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// The user this process runs as (`/proc/self` belongs to it).
fn current_uid() -> u32 {
    use std::os::unix::fs::MetadataExt;
    fs::metadata("/proc/self").map(|m| m.uid()).unwrap_or(u32::MAX)
}

/// Copies a deck's folder into `dst` for compiling: regular files and
/// directories only, never following a link, within the COPY_* limits. Leaves
/// out dot files (kpathsea would refuse to read them anyway), the build
/// products in BUILD_PRODUCTS and, at the top, the output PDF itself.
fn copy_deck(src: &Path, dst: &Path, output_pdf: &str) -> Result<(), String> {
    let mut budget = CopyBudget { entries: 0, bytes: 0 };
    copy_level(src, dst, 0, Some(output_pdf), &mut budget)
}

struct CopyBudget {
    entries: usize,
    bytes: u64,
}

fn copy_level(src: &Path, dst: &Path, depth: usize, skip: Option<&str>, budget: &mut CopyBudget) -> Result<(), String> {
    use std::os::unix::fs::MetadataExt;
    let too_big = || {
        format!(
            "The folder of this deck is too large to compile in the app (more than {COPY_MAX_ENTRIES} \
             entries, {} MB or {COPY_MAX_DEPTH} levels of subfolders). Compile it in a terminal and \
             open the PDF instead.",
            COPY_MAX_BYTES / (1024 * 1024)
        )
    };
    let entries = fs::read_dir(src).map_err(|e| format!("{}: {e}", src.display()))?;
    for entry in entries {
        let entry = entry.map_err(|e| format!("{}: {e}", src.display()))?;
        budget.entries += 1;
        if budget.entries > COPY_MAX_ENTRIES {
            return Err(too_big());
        }
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else { continue };
        if name_str.starts_with('.') || Some(name_str) == skip || is_build_product(name_str) {
            continue;
        }
        let from = entry.path();
        // lstat: a link is reported as a link, never as what it points to.
        let Ok(meta) = fs::symlink_metadata(&from) else { continue };
        let to = dst.join(&name);
        if meta.is_dir() {
            if depth + 1 > COPY_MAX_DEPTH {
                return Err(too_big());
            }
            fs::create_dir(&to).map_err(|e| format!("{}: {e}", to.display()))?;
            copy_level(&from, &to, depth + 1, None, budget)?;
        } else if meta.is_file() {
            if budget.bytes + meta.len() > COPY_MAX_BYTES {
                return Err(too_big());
            }
            let mut input = fs::File::open(&from).map_err(|e| format!("{}: {e}", from.display()))?;
            // Swapped for a link (or anything else) since the lstat: skip it.
            let opened = input.metadata().map_err(|e| format!("{}: {e}", from.display()))?;
            if !opened.is_file() || opened.dev() != meta.dev() || opened.ino() != meta.ino() {
                continue;
            }
            let mut output = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&to)
                .map_err(|e| format!("{}: {e}", to.display()))?;
            let left = COPY_MAX_BYTES - budget.bytes;
            let copied = std::io::copy(&mut std::io::Read::take(&mut input, left + 1), &mut output)
                .map_err(|e| format!("{}: {e}", from.display()))?;
            budget.bytes += copied;
            if budget.bytes > COPY_MAX_BYTES {
                return Err(too_big());
            }
        }
        // Links, FIFOs, sockets and devices are left behind.
    }
    Ok(())
}

fn is_build_product(name: &str) -> bool {
    Path::new(name)
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| BUILD_PRODUCTS.iter().any(|p| e.eq_ignore_ascii_case(p)))
}

/// Puts a finished PDF at `dest`, replacing an older one atomically: written to
/// a fresh temp file in the destination folder, then renamed over it. Refuses
/// when `dest` is a link or anything but a regular file — the deck's folder is
/// not trusted to say where the output goes.
fn place_file(built: &Path, dest: &Path) -> Result<(), String> {
    let name = dest.file_name().and_then(|n| n.to_str()).unwrap_or("output.pdf");
    match fs::symlink_metadata(dest) {
        Ok(m) if !m.is_file() => {
            return Err(format!(
                "Not writing {}: it is a link or not a regular file. Remove it and try again.",
                dest.display()
            ));
        }
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(format!("{}: {e}", dest.display())),
    }
    let dir = dest.parent().unwrap_or(Path::new("."));
    let mut input = fs::File::open(built).map_err(|e| format!("{}: {e}", built.display()))?;
    for attempt in 0..16u32 {
        let temp = dir.join(format!(".{name}.{}-{attempt}.part", std::process::id()));
        // create_new is O_EXCL: it fails on an existing name, a link included.
        let mut output = match fs::OpenOptions::new().write(true).create_new(true).open(&temp) {
            Ok(f) => f,
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(format!("{}: {e}", dir.display())),
        };
        let written = std::io::copy(&mut input, &mut output)
            .and_then(|_| output.sync_all())
            // rename replaces the name itself, never a file a link points to.
            .and_then(|_| fs::rename(&temp, dest));
        if let Err(e) = written {
            let _ = fs::remove_file(&temp);
            return Err(format!("{}: {e}", dest.display()));
        }
        return Ok(());
    }
    Err(format!("{}: no unused temporary name", dir.display()))
}

/// How long LibreOffice may run before it is killed (a cold headless start is
/// already slow, so this is generous).
const OFFICE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(120);

/// Converts a PowerPoint/ODP to a sibling PDF via headless LibreOffice.
///
/// LibreOffice writes into a private temp dir, and only the PDF is moved next
/// to the source (refusing a link there), as for compile_tex.
#[tauri::command(async)]
fn convert_office(path: String) -> CompileResult {
    let fail = |log: String| CompileResult { ok: false, pdf_path: None, log };
    let source = PathBuf::from(&path);
    let (Some(dir), Some(stem)) = (source.parent(), source.file_stem().and_then(|s| s.to_str())) else {
        return fail("Not a presentation file.".into());
    };
    let Some((_, soffice)) = office_binary() else {
        return fail("LibreOffice not found — install it (e.g. libreoffice-impress) to open .pptx.".into());
    };
    let out_dir = match PrivateDir::new("office") {
        Ok(d) => d,
        Err(e) => return fail(format!("Could not create a private output folder: {e}")),
    };
    // Own profile: with the user's default one a headless run hands off to an
    // already-open LibreOffice, exits 0 and writes no PDF. A throwaway one when
    // the cached profile cannot be trusted; it is removed with `_scratch`.
    let mut _scratch = None;
    let profile = match soffice_profile() {
        Some(p) => p,
        None => match PrivateDir::new("soffice") {
            Ok(d) => _scratch.insert(d).path().to_path_buf(),
            Err(e) => return fail(format!("Could not create a LibreOffice profile folder: {e}")),
        },
    };
    let mut cmd = Command::new(&soffice);
    cmd.arg(format!("-env:UserInstallation={}", file_url(&profile)))
        .args(["--headless", "--convert-to", "pdf", "--outdir"])
        .arg(out_dir.path())
        .arg(&source);
    match run_with_timeout(cmd, OFFICE_TIMEOUT) {
        Ok(Some(out)) => {
            let pdf_name = format!("{stem}.pdf");
            let built = out_dir.path().join(&pdf_name);
            if out.status.success() && fs::symlink_metadata(&built).is_ok_and(|m| m.is_file()) {
                let dest = dir.join(&pdf_name);
                return match place_file(&built, &dest) {
                    Ok(()) => CompileResult { ok: true, pdf_path: Some(dest.to_string_lossy().into_owned()), log: String::new() },
                    Err(e) => fail(e),
                };
            }
            let log = String::from_utf8_lossy(&out.stdout).into_owned()
                + &String::from_utf8_lossy(&out.stderr);
            let log = tail(&log, 40);
            // soffice often fails silently — say something rather than
            // handing the frontend an empty explanation.
            fail(if log.trim().is_empty() { "LibreOffice produced no PDF from this file.".into() } else { log })
        }
        Ok(None) => fail(format!(
            "LibreOffice ran for more than {} s and was stopped.",
            OFFICE_TIMEOUT.as_secs()
        )),
        Err(e) => fail(e.to_string()),
    }
}

/// The LibreOffice profile the headless conversions reuse (a cold profile makes
/// every start slower): `$XDG_CACHE_HOME/beamerpresenter/soffice-profile`, or
/// under `~/.cache`. Never in shared /tmp, where another user could plant a
/// profile with macros in it first. None when the folder (or the one holding
/// it) is not a real directory owned by this user and closed to others'
/// writes; the caller then uses a throwaway one.
fn soffice_profile() -> Option<PathBuf> {
    use std::os::unix::fs::DirBuilderExt;
    let cache = std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| {
            std::env::var_os("HOME").map(PathBuf::from).filter(|p| p.is_absolute()).map(|h| h.join(".cache"))
        })?;
    let app = cache.join("beamerpresenter");
    let profile = app.join("soffice-profile");
    fs::DirBuilder::new().recursive(true).mode(0o700).create(&profile).ok()?;
    (is_private_dir(&app) && is_private_dir(&profile)).then_some(profile)
}

/// A directory (not a link to one) owned by this user that nobody else can
/// write to.
fn is_private_dir(path: &Path) -> bool {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    fs::symlink_metadata(path).is_ok_and(|m| {
        m.is_dir() && m.uid() == current_uid() && m.permissions().mode() & 0o022 == 0
    })
}

/// `file://` URL for an absolute path, percent-encoding everything but
/// unreserved characters and `/` (a space in $HOME would otherwise end it).
fn file_url(path: &Path) -> String {
    use std::os::unix::ffi::OsStrExt;
    let mut url = String::from("file://");
    for &b in path.as_os_str().as_bytes() {
        if b.is_ascii_alphanumeric() || b"/-._~".contains(&b) {
            url.push(b as char);
        } else {
            url.push_str(&format!("%{b:02X}"));
        }
    }
    url
}

/// Which LibreOffice binary (if any) is installed — shown on the home screen.
#[tauri::command]
fn office_engine() -> Option<String> {
    office_binary().map(|(name, _)| name.to_string())
}

/// The name LibreOffice is installed under, and the executable it resolves to.
fn office_binary() -> Option<(&'static str, PathBuf)> {
    ["soffice", "libreoffice"]
        .into_iter()
        .find_map(|name| which(name).map(|exe| (name, exe)))
}

/// Which LaTeX engine (if any) is installed — shown on the home screen.
#[tauri::command]
fn latex_engine() -> Option<String> {
    latex_binary().map(|(name, _)| name.to_string())
}

/// The absolute path of `name` in PATH. Only executable files count, and empty
/// PATH entries are skipped, so the tools are started by path and never
/// re-resolved against the deck's own folder.
fn which(name: &str) -> Option<PathBuf> {
    std::env::var_os("PATH").and_then(|paths| {
        std::env::split_paths(&paths)
            .filter(|dir| dir.is_absolute())
            .map(|dir| dir.join(name))
            .find(|p| is_executable(p))
    })
}

fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    fs::metadata(path)
        .map(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

/// Runs a child with a deadline, draining both pipes so a chatty tool can't
/// block on a full one. `Ok(None)` means it ran out of time and was killed.
fn run_with_timeout(
    mut cmd: Command,
    limit: std::time::Duration,
) -> std::io::Result<Option<std::process::Output>> {
    use std::io::Read;
    use std::os::unix::process::CommandExt;
    use std::process::Stdio;
    // Its own process group, so a timeout also reaches the engines it spawned.
    let mut child = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .process_group(0)
        .spawn()?;
    let out_pipe = child.stdout.take();
    let err_pipe = child.stderr.take();
    let out_reader = std::thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(mut pipe) = out_pipe {
            let _ = pipe.read_to_end(&mut buf);
        }
        buf
    });
    let err_reader = std::thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(mut pipe) = err_pipe {
            let _ = pipe.read_to_end(&mut buf);
        }
        buf
    });
    let deadline = std::time::Instant::now() + limit;
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break Some(status);
        }
        if std::time::Instant::now() >= deadline {
            kill_group(&mut child);
            break None;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    };
    let stdout = out_reader.join().unwrap_or_default();
    let stderr = err_reader.join().unwrap_or_default();
    Ok(status.map(|status| std::process::Output { status, stdout, stderr }))
}

/// Kills a child and whatever it spawned — it leads its own process group, so
/// the negative pid covers the whole tree.
fn kill_group(child: &mut std::process::Child) {
    use std::process::Stdio;
    let _ = Command::new("kill")
        .arg("-KILL")
        .arg(format!("-{}", child.id()))
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    let _ = child.kill();
    let _ = child.wait();
}

fn tail(s: &str, lines: usize) -> String {
    let all: Vec<&str> = s.lines().collect();
    let start = all.len().saturating_sub(lines);
    all[start..].join("\n")
}

// ---- PowerPoint speaker notes -----------------------------------------------
//
// A .pptx is a ZIP: slide order comes from ppt/presentation.xml
// (<p:sldIdLst>), each slide's _rels file points to its notes page
// (ppt/notesSlides/notesSlideN.xml), and the note text lives in that page's
// body-placeholder shape. Mirrors Sources/BeamerPresenter/PptxNotes.swift.

/// Caps for an untrusted .pptx: one part, all the XML parsed for notes, the
/// notes handed back, and the slide count. Real decks are orders of magnitude
/// smaller; a deflate bomb, or a slide list naming one slide a million times,
/// is not.
const MAX_ZIP_ENTRY_BYTES: u64 = 8 * 1024 * 1024;
const MAX_PARSED_BYTES: usize = 128 * 1024 * 1024;
const MAX_NOTES_BYTES: usize = 32 * 1024 * 1024;
const MAX_SLIDES: usize = 10_000;

/// Speaker notes per slide (in presentation order, "" where a slide has none)
/// for the .pptx with the same base name as the given PDF.
#[tauri::command(async)]
fn pptx_notes(pdf_path: String) -> Vec<String> {
    let pptx = PathBuf::from(&pdf_path).with_extension("pptx");
    let Ok(file) = fs::File::open(&pptx) else { return vec![] };
    let Ok(mut archive) = zip::ZipArchive::new(file) else { return vec![] };

    let Some(presentation) = zip_text(&mut archive, "ppt/presentation.xml") else { return vec![] };
    let Some(pres_rels) = zip_text(&mut archive, "ppt/_rels/presentation.xml.rels") else { return vec![] };
    let rel_targets = relationships(&pres_rels);

    let slide_re = regex::Regex::new(r#"<p:sldId\b[^>]*r:id="([^"]+)""#).unwrap();
    let slide_files: Vec<String> = slide_re
        .captures_iter(&presentation)
        .filter_map(|c| rel_targets.get(&c[1]).cloned()) // e.g. "slides/slide1.xml"
        .take(MAX_SLIDES)
        .collect();

    // Each slide part is read and parsed once, however often the list names
    // it; every byte parsed counts against MAX_PARSED_BYTES and every byte
    // returned (repeats included) against MAX_NOTES_BYTES.
    let mut parsed = presentation.len() + pres_rels.len();
    let mut seen: std::collections::HashMap<String, String> = std::collections::HashMap::new();
    let mut used = 0usize;
    slide_files
        .iter()
        .map(|slide_file| {
            if used >= MAX_NOTES_BYTES {
                return String::new();
            }
            let name = slide_file.rsplit('/').next().unwrap_or(slide_file).to_string();
            let notes = match seen.get(&name) {
                Some(notes) => notes.clone(),
                None => {
                    let notes = if parsed < MAX_PARSED_BYTES {
                        slide_notes(&mut archive, &name, &mut parsed)
                    } else {
                        String::new()
                    };
                    seen.insert(name, notes.clone());
                    notes
                }
            };
            used += notes.len();
            notes
        })
        .collect()
}

/// The notes of one slide part (by file name, e.g. "slide1.xml"), adding the
/// XML read to `parsed`.
fn slide_notes(archive: &mut zip::ZipArchive<fs::File>, name: &str, parsed: &mut usize) -> String {
    let Some(slide_rels) = zip_text(archive, &format!("ppt/slides/_rels/{name}.rels")) else {
        return String::new();
    };
    *parsed += slide_rels.len();
    let Some(notes_target) = relationships(&slide_rels)
        .into_values()
        .find(|t| t.contains("notesSlide"))
    else {
        return String::new();
    };
    let notes_name = notes_target.rsplit('/').next().unwrap_or(&notes_target).to_string();
    let Some(xml) = zip_text(archive, &format!("ppt/notesSlides/{notes_name}")) else {
        return String::new();
    };
    *parsed += xml.len();
    notes_text(&xml)
}

fn zip_text(archive: &mut zip::ZipArchive<fs::File>, name: &str) -> Option<String> {
    use std::io::Read;
    let entry = archive.by_name(name).ok()?;
    if entry.size() > MAX_ZIP_ENTRY_BYTES {
        return None;
    }
    let mut s = String::new();
    // The size above is the archive's own claim, so bound the read as well —
    // and give up rather than hand a truncated part to the parsers below.
    entry.take(MAX_ZIP_ENTRY_BYTES + 1).read_to_string(&mut s).ok()?;
    if s.len() as u64 > MAX_ZIP_ENTRY_BYTES {
        return None;
    }
    Some(s)
}

/// `Id → Target` for every `<Relationship …/>`, attribute order independent.
fn relationships(xml: &str) -> std::collections::HashMap<String, String> {
    let element_re = regex::Regex::new(r"<Relationship\b[^>]*>").unwrap();
    let id_re = regex::Regex::new(r#"\bId="([^"]+)""#).unwrap();
    let target_re = regex::Regex::new(r#"\bTarget="([^"]+)""#).unwrap();
    element_re
        .find_iter(xml)
        .filter_map(|m| {
            let e = m.as_str();
            Some((
                id_re.captures(e)?[1].to_string(),
                target_re.captures(e)?[1].to_string(),
            ))
        })
        .collect()
}

/// The note text of a notes page: the `<p:sp>` shape whose placeholder is
/// `type="body"` — paragraphs (`<a:p>`) joined by newlines, runs (`<a:t>`)
/// concatenated, entities unescaped.
fn notes_text(xml: &str) -> String {
    let shape_re = regex::Regex::new(r"(?s)<p:sp>.*?</p:sp>").unwrap();
    let para_re = regex::Regex::new(r"(?s)<a:p>.*?</a:p>").unwrap();
    let run_re = regex::Regex::new(r"(?s)<a:t>(.*?)</a:t>").unwrap();
    for shape in shape_re.find_iter(xml) {
        if !shape.as_str().contains(r#"type="body""#) {
            continue;
        }
        let text = para_re
            .find_iter(shape.as_str())
            .map(|p| {
                run_re
                    .captures_iter(p.as_str())
                    .map(|c| unescape(&c[1]))
                    .collect::<String>()
            })
            .collect::<Vec<_>>()
            .join("\n");
        return text.trim().to_string();
    }
    String::new()
}

fn unescape(s: &str) -> String {
    s.replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&") // last, so &amp;lt; doesn't double-decode
}

/// Quits the app (used by the console's exit dialog).
#[tauri::command]
fn quit_app(app: tauri::AppHandle) {
    app.exit(0);
}

// ---- Audience window control -----------------------------------------------

use tauri::Manager;

/// Shows the audience window. With a second monitor it moves there and goes
/// full screen; on a single monitor it stays a normal window (the user can
/// toggle full screen with `F` — mirrors the macOS default behaviour).
#[tauri::command]
fn show_audience(app: tauri::AppHandle) {
    let Some(audience) = app.get_webview_window("audience") else { return };
    if let Some(external) = second_monitor(&app) {
        let _ = audience.set_position(external.position().to_owned());
        let _ = audience.set_fullscreen(true);
    }
    let _ = audience.show();
    // Keep the console focused — presenting shouldn't steal the keyboard.
    if let Some(presenter) = app.get_webview_window("presenter") {
        let _ = presenter.set_focus();
    }
}

#[tauri::command]
fn hide_audience(app: tauri::AppHandle) {
    if let Some(audience) = app.get_webview_window("audience") {
        let _ = audience.set_fullscreen(false);
        let _ = audience.hide();
    }
}

/// Toggles audience full screen; returns the new state.
#[tauri::command]
fn toggle_audience_fullscreen(app: tauri::AppHandle) -> bool {
    let Some(audience) = app.get_webview_window("audience") else { return false };
    let now = !audience.is_fullscreen().unwrap_or(false);
    let _ = audience.set_fullscreen(now);
    now
}

/// A monitor other than the presenter's — where the audience belongs.
fn second_monitor(app: &tauri::AppHandle) -> Option<tauri::Monitor> {
    let presenter = app.get_webview_window("presenter")?;
    let current = presenter.current_monitor().ok().flatten();
    let monitors = presenter.available_monitors().ok()?;
    if monitors.len() < 2 {
        return None;
    }
    monitors
        .into_iter()
        .find(|m| current.as_ref().map(|c| c.position() != m.position()).unwrap_or(true))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    /// Builds a minimal two-slide .pptx (second slide reordered first, notes on
    /// one slide only) and checks the whole extraction chain.
    #[test]
    fn extracts_pptx_notes_in_presentation_order() {
        let dir = std::env::temp_dir().join(format!("pptx-notes-test-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let pptx = dir.join("deck.pptx");
        let file = fs::File::create(&pptx).unwrap();
        let mut z = zip::ZipWriter::new(file);
        let o = zip::write::SimpleFileOptions::default();

        // Presentation order: slide2 first, then slide1.
        z.start_file("ppt/presentation.xml", o).unwrap();
        z.write_all(br#"<p:sldIdLst><p:sldId id="257" r:id="rIdB"/><p:sldId id="256" r:id="rIdA"/></p:sldIdLst>"#).unwrap();
        z.start_file("ppt/_rels/presentation.xml.rels", o).unwrap();
        z.write_all(br#"<Relationships><Relationship Id="rIdA" Target="slides/slide1.xml"/><Relationship Target="slides/slide2.xml" Id="rIdB"/></Relationships>"#).unwrap();
        // Only slide2 (shown first) has a notes page.
        z.start_file("ppt/slides/_rels/slide2.xml.rels", o).unwrap();
        z.write_all(br#"<Relationships><Relationship Id="rId9" Target="../notesSlides/notesSlide1.xml"/></Relationships>"#).unwrap();
        z.start_file("ppt/notesSlides/notesSlide1.xml", o).unwrap();
        z.write_all(br#"<p:sp><p:ph type="sldImg"/></p:sp><p:sp><p:nvSpPr><p:ph type="body" idx="1"/></p:nvSpPr><p:txBody><a:p><a:r><a:t>Greet the </a:t></a:r><a:r><a:t>audience &amp; smile</a:t></a:r></a:p><a:p><a:r><a:t>Second line</a:t></a:r></a:p></p:txBody></p:sp>"#).unwrap();
        z.finish().unwrap();

        let notes = pptx_notes(dir.join("deck.pdf").to_string_lossy().into_owned());
        fs::remove_dir_all(&dir).ok();

        assert_eq!(notes.len(), 2);
        assert_eq!(notes[0], "Greet the audience & smile\nSecond line");
        assert_eq!(notes[1], "");
    }

    /// The same slide listed many times is parsed once and the list is capped.
    #[test]
    fn pptx_notes_caps_repeated_slides() {
        let dir = PrivateDir::new("test-pptx").unwrap();
        let file = fs::File::create(dir.path().join("deck.pptx")).unwrap();
        let mut z = zip::ZipWriter::new(file);
        let o = zip::write::SimpleFileOptions::default();
        z.start_file("ppt/presentation.xml", o).unwrap();
        z.write_all(r#"<p:sldId id="256" r:id="rIdA"/>"#.repeat(MAX_SLIDES + 50).as_bytes()).unwrap();
        z.start_file("ppt/_rels/presentation.xml.rels", o).unwrap();
        z.write_all(br#"<Relationship Id="rIdA" Target="slides/slide1.xml"/>"#).unwrap();
        z.start_file("ppt/slides/_rels/slide1.xml.rels", o).unwrap();
        z.write_all(br#"<Relationship Id="rId9" Target="../notesSlides/notesSlide1.xml"/>"#).unwrap();
        z.start_file("ppt/notesSlides/notesSlide1.xml", o).unwrap();
        z.write_all(br#"<p:sp><p:ph type="body"/><a:p><a:r><a:t>Hi</a:t></a:r></a:p></p:sp>"#).unwrap();
        z.finish().unwrap();
        let notes = pptx_notes(dir.path().join("deck.pdf").to_string_lossy().into_owned());
        assert_eq!(notes.len(), MAX_SLIDES);
        assert!(notes.iter().all(|n| n == "Hi"));
    }

    // ---- LaTeX pipeline ------------------------------------------------------

    #[test]
    fn engine_command_line_is_hardened() {
        assert!(!LATEX_ENGINES.contains(&"latexmk"));
        assert_eq!(
            latex_args("talk"),
            ["-no-shell-escape", "-interaction=nonstopmode", "-halt-on-error", "./talk.tex"]
        );
        // A name that looks like an option stays a file name.
        assert_eq!(latex_args("-shell-escape").last().unwrap(), "./-shell-escape.tex");
        let cmd = latex_command(Path::new("/bin/true"), Path::new("/tmp"));
        let envs: Vec<(String, String)> = cmd
            .get_envs()
            .filter_map(|(k, v)| Some((k.to_string_lossy().into(), v?.to_string_lossy().into())))
            .collect();
        for pair in [("shell_escape", "f"), ("openin_any", "p"), ("openout_any", "p")] {
            assert!(envs.contains(&(pair.0.into(), pair.1.into())), "{pair:?} missing");
        }
        // TEXMFOUTPUT would re-open absolute paths under paranoid mode: removed.
        assert!(cmd.get_envs().any(|(k, v)| k == "TEXMFOUTPUT" && v.is_none()));
        assert_eq!(cmd.get_current_dir(), Some(Path::new("/tmp")));
    }

    #[test]
    fn private_dir_is_0700_and_removed() {
        use std::os::unix::fs::PermissionsExt;
        let path = {
            let dir = PrivateDir::new("test").unwrap();
            let mode = fs::symlink_metadata(dir.path()).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o700);
            fs::write(dir.path().join("x"), "x").unwrap();
            dir.path().to_path_buf()
        };
        assert!(!path.exists());
    }

    #[test]
    fn bibdata_detection() {
        let dir = PrivateDir::new("test-aux").unwrap();
        let aux = dir.path().join("talk.aux");
        fs::write(&aux, "\\relax\n\\citation{knuth}\n\\bibstyle{plain}\n\\bibdata{refs}\n").unwrap();
        assert!(aux_wants_bibtex(&aux));
        fs::write(&aux, "\\relax\n\\@writefile{nav}{}\n").unwrap();
        assert!(!aux_wants_bibtex(&aux));
        assert!(!aux_wants_bibtex(&dir.path().join("missing.aux")));
    }

    #[test]
    fn deck_copy_keeps_only_files_and_folders() {
        use std::os::unix::fs::symlink;
        let src = PrivateDir::new("test-src").unwrap();
        let dst = PrivateDir::new("test-dst").unwrap();
        let s = src.path();
        fs::write(s.join("talk.tex"), "tex").unwrap();
        fs::write(s.join("talk.pdf"), "old output").unwrap();
        fs::write(s.join("talk.aux"), "stale").unwrap();
        fs::write(s.join("talk.fdb_latexmk"), "stale").unwrap();
        fs::write(s.join(".latexmkrc"), "system('x')").unwrap();
        fs::write(s.join("refs.bib"), "bib").unwrap();
        fs::create_dir(s.join("figures")).unwrap();
        fs::write(s.join("figures/plot.pdf"), "figure").unwrap();
        fs::write(s.join("figures/chapter.aux"), "stale").unwrap();
        symlink("/etc", s.join("etc-link")).unwrap();
        symlink("talk.tex", s.join("alias.tex")).unwrap();
        let fifo = std::process::Command::new("mkfifo").arg(s.join("pipe.tex")).status();
        copy_deck(s, dst.path(), "talk.pdf").unwrap();
        let mut got: Vec<String> = Vec::new();
        for e in fs::read_dir(dst.path()).unwrap() {
            let e = e.unwrap();
            got.push(e.file_name().to_string_lossy().into());
            assert!(!e.file_type().unwrap().is_symlink());
        }
        got.sort();
        assert_eq!(got, ["figures", "refs.bib", "talk.tex"]);
        assert_eq!(fs::read_to_string(dst.path().join("figures/plot.pdf")).unwrap(), "figure");
        assert!(!dst.path().join("figures/chapter.aux").exists());
        assert!(fifo.is_ok_and(|s| s.success()), "mkfifo for the test failed");
    }

    #[test]
    fn deck_copy_limits() {
        // Depth: nine nested folders is one too many.
        let src = PrivateDir::new("test-deep").unwrap();
        let mut p = src.path().to_path_buf();
        for i in 0..=COPY_MAX_DEPTH {
            p = p.join(format!("d{i}"));
        }
        fs::create_dir_all(&p).unwrap();
        let dst = PrivateDir::new("test-dst").unwrap();
        assert!(copy_deck(src.path(), dst.path(), "x.pdf").unwrap_err().contains("too large"));
        // Exactly the limit is fine.
        let src = PrivateDir::new("test-deep-ok").unwrap();
        let mut p = src.path().to_path_buf();
        for i in 0..COPY_MAX_DEPTH {
            p = p.join(format!("d{i}"));
        }
        fs::create_dir_all(&p).unwrap();
        let dst = PrivateDir::new("test-dst").unwrap();
        copy_deck(src.path(), dst.path(), "x.pdf").unwrap();

        // Size: checked before copying, so a sparse file costs nothing.
        let src = PrivateDir::new("test-big").unwrap();
        fs::File::create(src.path().join("huge.bin")).unwrap().set_len(COPY_MAX_BYTES + 1).unwrap();
        let dst = PrivateDir::new("test-dst").unwrap();
        assert!(copy_deck(src.path(), dst.path(), "x.pdf").is_err());

        // Entries.
        let src = PrivateDir::new("test-many").unwrap();
        for i in 0..=COPY_MAX_ENTRIES {
            fs::File::create(src.path().join(format!("f{i}"))).unwrap();
        }
        let dst = PrivateDir::new("test-dst").unwrap();
        assert!(copy_deck(src.path(), dst.path(), "x.pdf").is_err());
    }

    #[test]
    fn output_never_follows_a_link() {
        use std::os::unix::fs::symlink;
        let dir = PrivateDir::new("test-place").unwrap();
        let built = dir.path().join("built.pdf");
        fs::write(&built, "new pdf").unwrap();
        let victim = dir.path().join("victim");
        fs::write(&victim, "keep me").unwrap();
        let dest = dir.path().join("talk.pdf");
        symlink(&victim, &dest).unwrap();
        assert!(place_file(&built, &dest).is_err());
        assert_eq!(fs::read_to_string(&victim).unwrap(), "keep me");
        // A directory there is refused too.
        fs::remove_file(&dest).unwrap();
        fs::create_dir(&dest).unwrap();
        assert!(place_file(&built, &dest).is_err());
        fs::remove_dir(&dest).unwrap();
        // Absent, then an older regular file: written / replaced, no temp left.
        place_file(&built, &dest).unwrap();
        fs::write(&built, "newer pdf").unwrap();
        place_file(&built, &dest).unwrap();
        assert_eq!(fs::read_to_string(&dest).unwrap(), "newer pdf");
        let names: Vec<_> = fs::read_dir(dir.path()).unwrap().map(|e| e.unwrap().file_name()).collect();
        assert_eq!(names.len(), 3, "{names:?}");
    }

    /// Real pdflatex runs, skipped where TeX Live is not installed.
    fn have_latex() -> bool {
        let ok = latex_binary().is_some() && which("bibtex").is_some();
        if !ok {
            eprintln!("skipping: no pdflatex/bibtex");
        }
        ok
    }

    const BEAMER_DECK: &str = r"\documentclass{beamer}
\begin{document}
\begin{frame}{Hello}Cite \cite{knuth}.\note{Say hello}\end{frame}
\begin{frame}{References}\bibliographystyle{plain}\bibliography{refs}\end{frame}
\end{document}
";
    const BIB: &str = "@book{knuth, author={Donald Knuth}, title={The TeXbook}, year={1984}, publisher={Addison-Wesley}}\n";

    #[test]
    fn compiles_a_beamer_deck_with_bibliography() {
        if !have_latex() {
            return;
        }
        let root = PrivateDir::new("test-deck").unwrap();
        // A backtick in the folder name used to reach latexmk's shell string.
        let deck = root.path().join("my `touch BACKTICK` talk");
        fs::create_dir(&deck).unwrap();
        fs::write(deck.join("talk.tex"), BEAMER_DECK).unwrap();
        fs::write(deck.join("refs.bib"), BIB).unwrap();
        // A stale, hostile .aux from "an earlier run" must never be read back.
        fs::write(deck.join("talk.aux"), "\\errmessage{STALE AUX WAS READ}\n").unwrap();
        let r = compile_tex(deck.join("talk.tex").to_string_lossy().into());
        assert!(r.ok, "{}", r.log);
        let pdf = deck.join("talk.pdf");
        assert_eq!(r.pdf_path.as_deref(), Some(pdf.to_str().unwrap()));
        assert!(fs::read(&pdf).unwrap().starts_with(b"%PDF"));
        // Only the PDF and the .nav came back; no other build products, no temp file.
        let mut names: Vec<String> = fs::read_dir(&deck).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into()).collect();
        names.sort();
        assert_eq!(names, ["refs.bib", "talk.aux", "talk.nav", "talk.pdf", "talk.tex"]);
        assert!(!root.path().join("BACKTICK").exists());
        assert!(!Path::new("BACKTICK").exists());
        // The bibliography really went through BibTeX: the label is resolved.
        let pdftotext = std::process::Command::new("pdftotext").arg(&pdf).arg("-").output();
        if let Ok(out) = pdftotext {
            let text = String::from_utf8_lossy(&out.stdout);
            assert!(text.contains("Knuth") && text.contains("[1]"), "{text}");
        }
    }

    #[test]
    fn aux_and_bibstyle_injections_run_nothing() {
        if !have_latex() {
            return;
        }
        let root = PrivateDir::new("test-attack").unwrap();
        let marker1 = root.path().join("marker-aux");
        let marker2 = root.path().join("marker-bst");
        let tex = format!(
            r#"\documentclass{{article}}
\makeatletter
\AtBeginDocument{{\immediate\write\@auxout{{\string\@input{{touch {m1}|}}}}%
\immediate\write\@auxout{{\string\bibstyle{{";touch {m2};"}}}}}}
\makeatother
\begin{{document}}
Hi \cite{{knuth}}.
\bibliography{{refs}}
\end{{document}}
"#,
            m1 = marker1.display(),
            m2 = marker2.display()
        );
        fs::write(root.path().join("evil.tex"), tex).unwrap();
        fs::write(root.path().join("refs.bib"), BIB).unwrap();
        let r = compile_tex(root.path().join("evil.tex").to_string_lossy().into());
        // The bogus style makes BibTeX fail; what matters is that no command ran.
        assert!(!marker1.exists(), "aux \\@input pipe executed");
        assert!(!marker2.exists(), "bibstyle reached a shell");
        if !r.ok {
            assert!(r.log.contains("biber"), "hint missing: {}", r.log);
        }
    }

    #[test]
    fn links_in_the_deck_folder_reach_nothing_outside() {
        use std::os::unix::fs::symlink;
        if !have_latex() {
            return;
        }
        let root = PrivateDir::new("test-links").unwrap();
        let outside = root.path().join("outside");
        fs::create_dir(&outside).unwrap();
        fs::write(outside.join("secret.tex"), "SECRET").unwrap();
        let deck = root.path().join("deck");
        fs::create_dir(&deck).unwrap();
        symlink("../outside", deck.join("a")).unwrap();
        fs::write(deck.join(".hidden.tex"), "HIDDEN").unwrap();
        let read_tex = r"\documentclass{article}
\begin{document}
\IfFileExists{a/secret.tex}{\errmessage{LEAK: read through link}}{}
\IfFileExists{.hidden.tex}{\errmessage{LEAK: dot file}}{}
\IfFileExists{/etc/hostname}{\errmessage{LEAK: absolute path}}{}
ok
\end{document}
";
        fs::write(deck.join("read.tex"), read_tex).unwrap();
        let r = compile_tex(deck.join("read.tex").to_string_lossy().into());
        assert!(r.ok, "{}", r.log);

        let write_tex = r"\documentclass{article}
\newwrite\w
\immediate\openout\w=a/x.desktop
\immediate\write\w{[Desktop Entry]}
\immediate\closeout\w
\begin{document}ok\end{document}
";
        fs::write(deck.join("write.tex"), write_tex).unwrap();
        let _ = compile_tex(deck.join("write.tex").to_string_lossy().into());
        assert!(!outside.join("x.desktop").exists(), "wrote through the link");
        assert_eq!(fs::read_dir(&outside).unwrap().count(), 1);
    }

    #[test]
    fn refuses_a_linked_output_pdf() {
        use std::os::unix::fs::symlink;
        if !have_latex() {
            return;
        }
        let root = PrivateDir::new("test-outlink").unwrap();
        let victim = root.path().join("victim");
        fs::write(&victim, "keep me").unwrap();
        fs::write(root.path().join("t.tex"), r"\documentclass{article}\begin{document}x\end{document}").unwrap();
        symlink(&victim, root.path().join("t.pdf")).unwrap();
        let r = compile_tex(root.path().join("t.tex").to_string_lossy().into());
        assert!(!r.ok);
        assert_eq!(fs::read_to_string(&victim).unwrap(), "keep me");
    }

    /// An overlay deck brings a fresh .nav back, replacing a stale one, so
    /// TexNotes maps each note to its frame's pages.
    #[test]
    fn compile_brings_back_a_fresh_nav() {
        if !have_latex() {
            return;
        }
        let root = PrivateDir::new("test-nav").unwrap();
        let deck = r"\documentclass{beamer}
\begin{document}
\begin{frame}A\pause B\pause C\note{first}\end{frame}
\begin{frame}D\note{second}\end{frame}
\end{document}
";
        fs::write(root.path().join("talk.tex"), deck).unwrap();
        fs::write(root.path().join("talk.nav"), "\\headcommand {\\beamer@framepages {1}{1}}\n").unwrap();
        let r = compile_tex(root.path().join("talk.tex").to_string_lossy().into());
        assert!(r.ok, "{}", r.log);
        let nav = fs::read_to_string(root.path().join("talk.nav")).unwrap();
        // Frame 1 has three overlay pages, frame 2 is page 4.
        assert!(nav.contains("\\beamer@framepages {1}{3}"), "{nav}");
        assert!(nav.contains("\\beamer@framepages {4}{4}"), "{nav}");
        // A link at the .nav's place is left alone; the PDF still arrives.
        use std::os::unix::fs::symlink;
        let victim = root.path().join("victim");
        fs::write(&victim, "keep me").unwrap();
        fs::remove_file(root.path().join("talk.nav")).unwrap();
        symlink(&victim, root.path().join("talk.nav")).unwrap();
        let r = compile_tex(root.path().join("talk.tex").to_string_lossy().into());
        assert!(r.ok, "{}", r.log);
        assert_eq!(fs::read_to_string(&victim).unwrap(), "keep me");
    }

    /// A deck that ships a .bbl but no .bib still compiles: BibTeX fails, the
    /// shipped .bbl is used.
    #[test]
    fn falls_back_to_a_shipped_bbl() {
        if !have_latex() {
            return;
        }
        let root = PrivateDir::new("test-bbl").unwrap();
        fs::write(root.path().join("talk.tex"), BEAMER_DECK).unwrap();
        fs::write(
            root.path().join("talk.bbl"),
            "\\begin{thebibliography}{1}\n\\bibitem{knuth} Donald Knuth.\n\\newblock The TeXbook, 1984.\n\\end{thebibliography}\n",
        )
        .unwrap();
        let r = compile_tex(root.path().join("talk.tex").to_string_lossy().into());
        assert!(r.ok, "{}", r.log);
        let pdftotext = std::process::Command::new("pdftotext").arg(root.path().join("talk.pdf")).arg("-").output();
        if let Ok(out) = pdftotext {
            let text = String::from_utf8_lossy(&out.stdout);
            assert!(text.contains("Knuth") && text.contains("[1]"), "{text}");
        }
        // Without a .bbl the missing .bib is still an error.
        fs::remove_file(root.path().join("talk.bbl")).unwrap();
        let r = compile_tex(root.path().join("talk.tex").to_string_lossy().into());
        assert!(!r.ok);
    }

    #[test]
    fn read_text_refuses_links() {
        use std::os::unix::fs::symlink;
        let dir = PrivateDir::new("test-read").unwrap();
        let secret = dir.path().join("secret.txt");
        fs::write(&secret, "SECRET").unwrap();
        let tex = dir.path().join("talk.tex");
        symlink(&secret, &tex).unwrap();
        symlink(&secret, dir.path().join("talk.nav")).unwrap();
        assert_eq!(read_text(tex.to_string_lossy().into()), None);
        assert_eq!(read_text(dir.path().join("talk.nav").to_string_lossy().into()), None);
        fs::remove_file(&tex).unwrap();
        fs::write(&tex, "\\note{hi}").unwrap();
        assert_eq!(read_text(tex.to_string_lossy().into()).as_deref(), Some("\\note{hi}"));
        assert_eq!(read_text(secret.to_string_lossy().into()), None);
    }
}

pub fn run() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![
            pick_file,
            file_exists,
            allow_deck,
            read_text,
            compile_tex,
            latex_engine,
            convert_office,
            office_engine,
            pptx_notes,
            show_audience,
            hide_audience,
            toggle_audience_fullscreen,
            quit_app
        ])
        .run(tauri::generate_context!())
        .expect("error while running BeamerPresenter");
}
