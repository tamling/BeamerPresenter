import Foundation
import AppKit   // NSWorkspace, for locating LibreOffice via Launch Services

/// Startup checks and on-demand LaTeX compilation. A LaTeX install lets the app
/// compile a `.tex` to its PDF; nothing here is required to present a PDF.
enum Dependencies {
    /// The only LaTeX engine we run. Never latexmk: it parses the `.aux` a
    /// document writes and passes names from it to Perl's `open` and to a shell,
    /// so a deck could run commands through it (see `LatexBuild`). Not lualatex
    /// either: `\directlua` gets Lua's `io.open`, which kpathsea's `openout_any`
    /// does not check, so a deck could write anywhere (`--safer` breaks
    /// luaotfload). Nor xelatex: it starts xdvipdfmx through a shell with the job
    /// name in double quotes, so a file named `talk$(cmd).tex` runs `cmd`.
    private static let latexTools = ["pdflatex"]
    /// Common install locations (MacTeX / TeX Live, Homebrew).
    static let searchDirs = [
        "/Library/TeX/texbin", "/usr/texbin",
        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin",
    ]

    /// The first LaTeX engine found on disk (name + full path), or `nil`.
    static func latexEngine() -> (name: String, path: String)? {
        let fm = FileManager.default
        for dir in searchDirs {
            for tool in latexTools {
                let path = "\(dir)/\(tool)"
                if fm.isExecutableFile(atPath: path) { return (tool, path) }
            }
        }
        return nil
    }

    /// LibreOffice's `soffice` binary, used to convert PowerPoint/ODP to PDF.
    /// Cheap enough to call on every window appear / app activation, so an
    /// install made while the app is running is picked up without a relaunch.
    static func soffice() -> String? {
        let fm = FileManager.default
        let inside = "Contents/MacOS/soffice"
        let userApps = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true).path
        var candidates = [
            "/Applications/LibreOffice.app/\(inside)",
            "\(userApps)/LibreOffice.app/\(inside)",
        ]
        candidates += searchDirs.map { "\($0)/soffice" }
        candidates.append("/Applications/OpenOffice.app/\(inside)")
        if let found = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) { return found }

        // Last resort: Launch Services knows copies that were renamed (e.g.
        // "LibreOffice 24.8.app"). It also lists apps merely sitting in
        // ~/Downloads or an unpacked archive, which we would then run without
        // Gatekeeper ever seeing them — so only trust hits inside an
        // Applications folder, the same places the fixed paths above trust.
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.libreoffice.script")
        else { return nil }
        let appPath = app.resolvingSymlinksInPath().standardizedFileURL.path
        let trusted = ["/Applications/", userApps + "/"].contains { appPath.hasPrefix($0) }
        let binary = "\(appPath)/\(inside)"
        return trusted && fm.isExecutableFile(atPath: binary) ? binary : nil
    }

    enum CompileResult {
        case success(URL)     // the produced PDF
        case successWithWarning(URL, String)  // the PDF, plus something to tell the user
        case failure(String)  // a (truncated) log to show
    }

    /// Waits for `process` while draining `pipe` (see `ChildProcess.wait`), and
    /// returns the log tail to show if it failed.
    private static func waitForOutput(_ process: Process, draining pipe: Pipe,
                                      name: String) -> String {
        let (log, timedOut) = ChildProcess.wait(process, draining: pipe,
                                                until: .now() + ChildProcess.timeout)
        return timedOut
            ? "Stopped \(name) after \(Int(ChildProcess.timeout / 60)) minutes.\n\n" + log
            : log
    }

    /// Converts a presentation file (`.pptx`, `.ppt`, `.odp`, …) to PDF in its own
    /// folder using LibreOffice. Runs synchronously — call it off the main actor.
    static func convertToPDF(_ input: URL, soffice: String) -> CompileResult {
        let dir = input.deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: soffice)
        // Own profile: with the user's default one a headless run hands the job to
        // an already-open LibreOffice, which exits 0 and writes no PDF.
        process.arguments = ["-env:UserInstallation=\(sofficeProfile().absoluteString)",
                             "--headless", "--convert-to", "pdf", "--outdir", dir.path, input.path]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let pdf = dir.appendingPathComponent(input.deletingPathExtension().lastPathComponent + ".pdf")
        // Remembered before the run: an older sibling PDF from an earlier conversion
        // must not pass as this run's output.
        let pdfWasModified = modificationDate(of: pdf)

        do { try process.run() } catch {
            return .failure("Could not start LibreOffice: \(error.localizedDescription)")
        }
        let log = waitForOutput(process, draining: pipe, name: "LibreOffice")

        if FileManager.default.fileExists(atPath: pdf.path),
           modificationDate(of: pdf) != pdfWasModified || process.terminationStatus == 0 {
            return .success(pdf)
        }
        // soffice can exit silently (a running instance took the request, a stale
        // profile lock), so never hand back an empty log.
        if log.isEmpty {
            return .failure("LibreOffice exited with status \(process.terminationStatus) "
                            + "and produced no PDF.")
        }
        return .failure(log)
    }

    /// A file's last-modified date, or nil when it does not exist yet. Used to tell
    /// a PDF this run produced from one an earlier build left behind.
    private static func modificationDate(of url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// Where the headless conversions keep their LibreOffice profile. Stable, so
    /// the profile is built once rather than on every open. `temporaryDirectory`
    /// is already per-user on macOS.
    private static func sofficeProfile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("beamerpresenter-soffice", isDirectory: true)
    }

    /// Compiles `texURL` with the given engine in a private copy of its folder
    /// and puts only the PDF back beside it (see `LatexBuild`). Runs
    /// synchronously — call it off the main actor.
    static func compile(texURL: URL, engine: (name: String, path: String)) -> CompileResult {
        switch LatexBuild.build(texURL: texURL, engine: engine, searchDirs: searchDirs) {
        case .success(let pdf): return .success(pdf)
        case .successWithWarning(let pdf, let warning): return .successWithWarning(pdf, warning)
        case .failure(let message): return .failure(message)
        }
    }
}
