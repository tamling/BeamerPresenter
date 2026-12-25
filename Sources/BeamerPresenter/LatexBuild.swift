import Foundation

// Foundation-only on purpose: the LaTeX build pipeline, the private deck copy it
// runs in, and the child-process runner shared with the LibreOffice conversion.
// Nothing here touches AppKit, so it can be built and exercised on its own.

// MARK: - Child processes

/// Runs a child to completion with a bounded log and a deadline.
enum ChildProcess {
    /// How long one compile or conversion may run, all passes together, before
    /// we kill it. Generous on purpose: a first run on a figure-heavy deck
    /// (fonts generated on demand) legitimately takes minutes.
    static let timeout: TimeInterval = 600
    /// How much of a child's output we hold on to while it runs.
    static let logTailLimit = 64 * 1024

    /// The last `logTailLimit` bytes of a child's output, collected as it runs.
    private final class LogTail: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func append(_ chunk: Data) {
            lock.lock()
            data.append(chunk)
            let limit = ChildProcess.logTailLimit
            if data.count > limit { data.removeFirst(data.count - limit) }
            lock.unlock()
        }

        /// Decoded leniently — the tail can start mid-character.
        var text: String {
            lock.lock()
            defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// Waits for `process` while draining `pipe`, and returns the tail of its
    /// output. Only the last bytes are kept, so a deck that floods its output
    /// cannot grow the app without bound, and a child still running at
    /// `deadline` is killed instead of hanging the caller forever.
    static func wait(_ process: Process, draining pipe: Pipe,
                     until deadline: DispatchTime) -> (log: String, timedOut: Bool) {
        let handle = pipe.fileHandleForReading
        let tail = LogTail()
        // Drained off this thread: a child's own children can keep the pipe open
        // after it is killed, so the read must never be what we wait on.
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            while let chunk = try? handle.read(upToCount: 1 << 16), !chunk.isEmpty {
                tail.append(chunk)
            }
            drained.signal()
        }
        var timedOut = false
        if drained.wait(timeout: deadline) == .timedOut {
            timedOut = true
            if process.isRunning { process.terminate() }
            if drained.wait(timeout: .now() + 5) == .timedOut, process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        return (String(tail.text.suffix(1500)), timedOut)
    }

    /// Runs `executable` in `directory` and waits for it. `nil` when it could not
    /// be started at all. stdin is closed, so nothing can stop to ask a question.
    static func run(_ executable: String, _ arguments: [String], in directory: URL,
                    environment: [String: String],
                    until deadline: DispatchTime) -> (status: Int32, log: String, timedOut: Bool)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return nil }
        let (log, timedOut) = wait(process, draining: pipe, until: deadline)
        return (process.terminationStatus, log, timedOut)
    }
}

// MARK: - File type checks

/// `lstat`/`fstat` file-type tests. The constants are spelled out because the C
/// macros import with different integer types on Darwin and Glibc.
enum FileType {
    private static let mask = mode_t(0o170000)
    static func isRegular(_ st: stat) -> Bool { st.st_mode & mask == mode_t(0o100000) }
    static func isDirectory(_ st: stat) -> Bool { st.st_mode & mask == mode_t(0o040000) }

    /// The entry at `path` itself, never what a symbolic link there points at.
    static func lstatus(_ path: String) -> stat? {
        var st = stat()
        return lstat(path, &st) == 0 ? st : nil
    }
}

// MARK: - Private deck copy

/// Copies a deck's folder into a fresh private directory, so the TeX run never
/// sees the original folder: not its symbolic links (which kpathsea's
/// `openin_any`/`openout_any=p` do not check — they look at the name only), not
/// its FIFOs or devices, and not the aux files an earlier — or hostile — build
/// left behind.
enum DeckCopy {
    /// Bounds on what we copy. A deck folder is a few MB in practice; a folder
    /// past these is almost certainly not a deck's own (a whole Downloads folder).
    static let maxDepth = 8
    static let maxEntries = 5000
    static let maxBytes: Int64 = 200 << 20

    /// Files LaTeX regenerates. Never copied, so stale (or planted) content —
    /// above all the `.aux`, which the next pass reads back — cannot reach the run.
    static let derivedExtensions: Set<String> = [
        "aux", "toc", "nav", "snm", "out", "bbl", "blg", "log", "fls", "fdb_latexmk",
    ]

    struct CopyError: Error {
        let message: String
    }

    /// A new, empty directory only this user can enter, or `nil`. `mkdtemp`
    /// picks a unique name, creates it 0700 and fails rather than reuse an
    /// existing path; the result is checked again before it is trusted.
    static func makePrivateDirectory() -> URL? {
        let template = FileManager.default.temporaryDirectory
            .appendingPathComponent("beamerpresenter-tex-XXXXXX").path
        var buffer = Array(template.utf8CString)
        let made: String? = buffer.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress, let path = mkdtemp(base) else { return nil }
            return String(cString: path)
        }
        guard let made else { return nil }
        guard let st = FileType.lstatus(made), FileType.isDirectory(st),
              st.st_mode & mode_t(0o777) == mode_t(0o700), st.st_uid == getuid() else {
            _ = rmdir(made)
            return nil
        }
        return URL(fileURLWithPath: made, isDirectory: true)
    }

    /// Copies the regular files and directories under `folder` into `destination`
    /// (an empty directory). Links, FIFOs, sockets and devices are skipped, never
    /// followed or opened; `skippingTopLevel` names (compared case-insensitively)
    /// and LaTeX's derived files are left out. Throws past the limits.
    static func copy(folder: URL, to destination: URL, skippingTopLevel: Set<String>) throws {
        var walk = Walk()
        let skip = Set(skippingTopLevel.map { $0.lowercased() })
        try copyDirectory(folder, to: destination, depth: 0, skip: skip, walk: &walk)
    }

    private struct Walk {
        var entries = 0
        var bytes: Int64 = 0
    }

    private static func copyDirectory(_ source: URL, to destination: URL, depth: Int,
                                      skip: Set<String>, walk: inout Walk) throws {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: source.path) }
        catch { throw CopyError(message: "Could not read the folder \(source.lastPathComponent).") }

        for name in names.sorted() {
            walk.entries += 1
            guard walk.entries <= maxEntries else {
                throw CopyError(message: "The folder holds more than \(maxEntries) files. "
                                + "Put the deck in a folder of its own and try again.")
            }
            if depth == 0, skip.contains(name.lowercased()) { continue }
            // Version-control history is never an input to the build, and can be
            // large enough on its own to trip the size limit.
            if name == ".git" { continue }
            if derivedExtensions.contains((name as NSString).pathExtension.lowercased()) { continue }

            let from = source.appendingPathComponent(name)
            let to = destination.appendingPathComponent(name)
            guard let st = FileType.lstatus(from.path) else { continue }   // vanished
            if FileType.isDirectory(st) {
                guard depth < maxDepth else {
                    throw CopyError(message: "The folder is nested more than \(maxDepth) levels deep. "
                                    + "Put the deck in a folder of its own and try again.")
                }
                guard mkdir(to.path, 0o700) == 0 else {
                    throw CopyError(message: "Could not copy the folder \(name).")
                }
                try copyDirectory(from, to: to, depth: depth + 1, skip: skip, walk: &walk)
            } else if FileType.isRegular(st) {
                try copyFile(from, to: to, walk: &walk)
            }
            // Anything else — a symbolic link, FIFO, socket or device — is skipped.
        }
    }

    private static func tooLarge() -> CopyError {
        CopyError(message: "The folder holds more than \(maxBytes >> 20) MB. "
                  + "Put the deck in a folder of its own and try again.")
    }

    /// Copies one regular file. `O_NOFOLLOW` and the `fstat` on the open
    /// descriptor mean a file swapped for a link after the `lstat` is not read
    /// through; `O_NONBLOCK` keeps a swapped-in FIFO from stalling the open.
    private static func copyFile(_ source: URL, to destination: URL, walk: inout Walk) throws {
        let inFD = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard inFD >= 0 else { return }   // vanished or became a link: skip it
        let input = FileHandle(fileDescriptor: inFD, closeOnDealloc: true)
        var st = stat()
        guard fstat(inFD, &st) == 0, FileType.isRegular(st) else { return }
        guard walk.bytes + Int64(st.st_size) <= maxBytes else { throw tooLarge() }

        let outFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outFD >= 0 else { throw CopyError(message: "Could not copy \(source.lastPathComponent).") }
        let output = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
        do {
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                // Counted as read, so a file that grows while we copy is still bounded.
                walk.bytes += Int64(chunk.count)
                guard walk.bytes <= maxBytes else { throw tooLarge() }
                try output.write(contentsOf: chunk)
            }
        } catch let error as CopyError {
            throw error
        } catch {
            throw CopyError(message: "Could not copy \(source.lastPathComponent).")
        }
    }
}

// MARK: - LaTeX build

/// Compiles a `.tex` in a private copy of its folder by running the TeX engine
/// directly — never latexmk, which parses the `.aux` a document writes and hands
/// names from it to Perl's two-argument `open` and to a shell, so a deck could
/// run commands through it whatever kpathsea allowed.
enum LatexBuild {
    enum Outcome {
        case success(URL)     // the PDF, installed next to the .tex
        case successWithWarning(URL, String)  // installed, but citations may be missing
        case failure(String)  // what to show
    }

    /// Appended to every failure: the app deliberately builds only the common case.
    static let outsideHint = "Decks that need biber, makeindex or latexmk rules must be built "
        + "outside the app (in a terminal or your TeX editor). Open the PDF instead."

    /// Caps how much of the `.aux` we read to look for `\bibdata`.
    private static let maxAuxBytes = 16 << 20

    /// Builds `texURL` with `engine` (pdflatex — see `Dependencies.latexTools`): engine twice,
    /// `bibtex` and the engine twice more if the document has a bibliography,
    /// then only `<name>.pdf` is copied back beside the original. Synchronous —
    /// call it off the main actor. `searchDirs` go in front of PATH and are where
    /// `bibtex` is looked for if it is not beside the engine.
    static func build(texURL: URL, engine: (name: String, path: String),
                      searchDirs: [String]) -> Outcome {
        let fm = FileManager.default
        let folder = texURL.deletingLastPathComponent()
        let job = texURL.deletingPathExtension().lastPathComponent
        let pdfName = job + ".pdf"

        // The copy skips links, so a linked .tex would simply be missing there.
        guard let texStat = FileType.lstatus(texURL.path), FileType.isRegular(texStat) else {
            return .failure("\(texURL.lastPathComponent) is not a regular file (it may be a "
                            + "symbolic link), so it is not compiled.")
        }
        guard let work = DeckCopy.makePrivateDirectory() else {
            return .failure("Could not create a private temporary folder to compile in.")
        }
        defer { try? fm.removeItem(at: work) }
        do {
            try DeckCopy.copy(folder: folder, to: work, skippingTopLevel: [pdfName])
        } catch let error as DeckCopy.CopyError {
            return .failure(error.message)
        } catch {
            return .failure("Could not copy the deck's folder.")
        }

        let environment = buildEnvironment(searchDirs: searchDirs)
        let deadline = DispatchTime.now() + ChildProcess.timeout
        // Anchored, so a deck named `-foo.tex` cannot pose as an option.
        let engineArgs = ["-no-shell-escape", "-interaction=nonstopmode", "-halt-on-error",
                          "./" + texURL.lastPathComponent]

        /// One pass; a failure message when it could not run or did not succeed.
        func pass(_ name: String, _ path: String, _ args: [String]) -> String? {
            guard let run = ChildProcess.run(path, args, in: work, environment: environment,
                                             until: deadline) else {
                return "Could not start \(name)."
            }
            if run.timedOut {
                return "Stopped \(name) after \(Int(ChildProcess.timeout / 60)) minutes.\n\n" + run.log
            }
            if run.status != 0 {
                return run.log.isEmpty ? "\(name) exited with status \(run.status)." : run.log
            }
            return nil
        }

        var failure: String?
        var warning: String?
        for _ in 0..<2 where failure == nil {
            failure = pass(engine.name, engine.path, engineArgs)
        }
        let aux = work.appendingPathComponent(job + ".aux")
        if failure == nil, let data = CappedFile.read(aux, cap: maxAuxBytes, followLinks: false),
           data.range(of: Data("\\bibdata".utf8)) != nil {
            if let bibtex = bibtexPath(near: engine.path, searchDirs: searchDirs) {
                // Status 1 is warnings only, with a usable .bbl. 2 and up is an
                // error — a missing .bib or .bst — and the engine passes would still
                // succeed with every citation as "??", so it must not stay silent.
                let bbl = work.appendingPathComponent(job + ".bbl")
                if let run = ChildProcess.run(bibtex, ["./" + job], in: work,
                                              environment: environment, until: deadline) {
                    if run.timedOut {
                        failure = "Stopped bibtex after \(Int(ChildProcess.timeout / 60)) minutes.\n\n"
                            + run.log
                    } else if run.status >= 2 || FileType.lstatus(bbl.path) == nil {
                        warning = "bibtex reported errors, so citations may show as ??. "
                            + "(A deck that ships only a .bbl and no .bib must be built outside "
                            + "the app.)\n\n" + run.log
                    }
                } else {
                    warning = "Could not start bibtex, so citations may show as ??."
                }
                for _ in 0..<2 where failure == nil {
                    failure = pass(engine.name, engine.path, engineArgs)
                }
            } else {
                warning = "The deck has a bibliography, but bibtex was not found, "
                    + "so citations may show as ??."
            }
        }

        let built = work.appendingPathComponent(pdfName)
        guard failure == nil, let st = FileType.lstatus(built.path), FileType.isRegular(st) else {
            let log = failure ?? "\(engine.name) produced no PDF."
            return .failure(log + (warning.map { "\n\n" + $0 } ?? "") + "\n\n" + outsideHint)
        }
        let destination = folder.appendingPathComponent(pdfName)
        do {
            try install(built, at: destination)
        } catch let error as DeckCopy.CopyError {
            return .failure(error.message)
        } catch {
            return .failure("Could not save \(pdfName).")
        }
        if let warning { return .successWithWarning(destination, warning) }
        return .success(destination)
    }

    /// The engine's environment. kpathsea takes these from the environment, so
    /// they override whatever texmf.cnf says: no shell escape at all, and no
    /// writing outside the (copied) folder — the copy holds no links, so the name
    /// checks are enough there. Reads are NOT confined: `openin_any=p` covers
    /// `\input`/`\openin` (and `\pdfximage`, `\pdffiledump`), but pdfTeX's
    /// `\pdfobj stream file {…}` opens an absolute path anyway, so a deck can copy
    /// any file the user can read into its PDF. The trust prompt says so; only a
    /// sandbox would stop it.
    static func buildEnvironment(searchDirs: [String]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        // The engine runs its own helpers (kpsewhich, mktexpk), so the TeX bin
        // has to be on PATH even when the app was launched from the Dock.
        env["PATH"] = searchDirs.joined(separator: ":") + ":" + (env["PATH"] ?? "")
        env["shell_escape"] = "f"
        env["openin_any"] = "p"
        env["openout_any"] = "p"
        // Would let `openout_any=p` write to a second place outside the copy.
        env["TEXMFOUTPUT"] = nil
        return env
    }

    /// `bibtex` beside the engine (same TeX install) or, failing that, in a
    /// search directory.
    private static func bibtexPath(near engine: String, searchDirs: [String]) -> String? {
        let fm = FileManager.default
        let beside = (engine as NSString).deletingLastPathComponent
        return ([beside] + searchDirs).map { "\($0)/bibtex" }.first { fm.isExecutableFile(atPath: $0) }
    }

    /// Copies `built` to `destination` through a temporary file in the
    /// destination folder and an atomic rename, so a reader never sees half a PDF.
    /// A link or other non-regular file already at `destination` is refused rather
    /// than replaced — it was not the app's to begin with.
    static func install(_ built: URL, at destination: URL) throws {
        let name = destination.lastPathComponent
        if let st = FileType.lstatus(destination.path), !FileType.isRegular(st) {
            throw DeckCopy.CopyError(message: "\(name) exists but is not a regular file (it may be "
                                     + "a symbolic link), so it was not replaced.")
        }
        let inFD = open(built.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard inFD >= 0 else { throw DeckCopy.CopyError(message: "Could not read the built PDF.") }
        let input = FileHandle(fileDescriptor: inFD, closeOnDealloc: true)

        let temp = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(name).\(UUID().uuidString).tmp")
        let outFD = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard outFD >= 0 else {
            throw DeckCopy.CopyError(message: "Could not write \(name) next to the .tex.")
        }
        let output = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
        do {
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
            try output.synchronize()
        } catch {
            _ = unlink(temp.path)
            throw DeckCopy.CopyError(message: "Could not write \(name) next to the .tex.")
        }
        // rename(2) replaces the directory entry itself: even a link swapped in
        // since the check above is replaced, never written through.
        guard rename(temp.path, destination.path) == 0 else {
            _ = unlink(temp.path)
            throw DeckCopy.CopyError(message: "Could not replace \(name) next to the .tex.")
        }
    }
}
