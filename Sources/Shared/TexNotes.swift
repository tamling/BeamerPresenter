import Foundation

/// Reads LaTeX Beamer `\note{...}` speaker notes straight from the `.tex` source
/// next to a presentation, so a *plain* single-screen PDF can still show notes in
/// the presenter view — no `show notes on second screen` recompile required.
///
/// Page ranges come from the Beamer `.nav` file when it sits beside the PDF
/// (exact and overlay-aware); otherwise each frame is assumed to be a single
/// page, in document order.
enum TexNotes {
    /// Returns a page-index → note map for the PDF, read from the `.tex` with the
    /// same base name next to it. Only that file is used: an unrelated `.tex`
    /// sitting in the same folder must not supply another deck's notes. Returns
    /// an empty map when nothing usable is found.
    static func load(forPDF pdfURL: URL, pageCount: Int) -> [Int: String] {
        let texURL = pdfURL.deletingPathExtension().appendingPathExtension("tex")
        return notes(fromTex: texURL, navURL: nil, pageCount: pageCount).notes
    }

    /// Parses a `.tex` the user picked themselves, with the `.nav` passed in
    /// separately. iOS needs that: its file picker grants access one file at a
    /// time, so the sibling `.nav` cannot be read unless it was picked too.
    ///
    /// `exact` is false when no usable `.nav` was available and every frame fell
    /// back to a single page. That is right for a deck without overlays and
    /// wrong for one with them — where a frame spans several pages, the notes
    /// then sit on the first page of each frame instead of all of them — so the
    /// caller should say so rather than present the result as authoritative.
    static func load(fromTex texURL: URL, navURL: URL? = nil,
                     pageCount: Int) -> (notes: [Int: String], exact: Bool) {
        notes(fromTex: texURL, navURL: navURL, pageCount: pageCount)
    }

    /// Parses one `.tex` file into a page-index → note map, using a `.nav` for
    /// exact page ranges when one is available.
    private static func notes(fromTex texURL: URL, navURL: URL?,
                              pageCount: Int) -> (notes: [Int: String], exact: Bool) {
        guard let source = readText(texURL) else { return ([:], false) }

        let notes = framesWithNotes(in: source)        // frameIndex → cleaned note
        guard !notes.isEmpty else { return ([:], false) }

        let nav = navURL ?? texURL.deletingPathExtension().appendingPathExtension("nav")
        let ranges = readText(nav).map(framePages) ?? []

        // Collected per page and joined once: appending to the joined string
        // copied it for every note, which a page shared by many notes made
        // quadratic. The total is capped, because a `.nav` range repeats a note
        // on every page it covers.
        var parts: [Int: [String]] = [:]
        var budget = maxOutputBytes
        for (frame, note) in notes.sorted(by: { $0.key < $1.key }) {
            let pages: ClosedRange<Int>
            if frame < ranges.count {
                pages = ranges[frame]
            } else if ranges.isEmpty {
                pages = frame...frame              // one page per frame (0-based)
            } else {
                continue                           // nav present but frame unknown
            }
            // Clamp before iterating: a crafted `.nav` range is otherwise walked
            // one page at a time, with the filter bounding the body, not the loop.
            let lo = max(0, pages.lowerBound)
            let hi = min(pages.upperBound, pageCount - 1)
            guard lo <= hi else { continue }
            let cost = note.utf8.count + 2
            for p in lo...hi {
                guard budget >= cost else { break }
                budget -= cost
                parts[p, default: []].append(note)
            }
        }
        let byPage = parts.mapValues { $0.joined(separator: "\n\n") }
        return (byPage, !ranges.isEmpty)
    }

    /// Bounds on the parse result. A real deck has a few hundred notes and well
    /// under a megabyte of note text, even with every page of a frame repeated.
    private static let maxNotes = 20_000
    private static let maxOutputBytes = 16 << 20

    // MARK: - File reading

    /// A `.tex`/`.nav` beside a deck is a few hundred KB at most in practice.
    /// Anything far larger is refused, so a padded sibling file cannot stall the
    /// open path or exhaust memory (the parse costs ~16 bytes per source byte).
    private static let maxTextBytes = 4 << 20

    private static func readText(_ url: URL) -> String? {
        // Checked on the open file, not the path: a size taken from the path is
        // a link's own, and `/dev/zero` or a huge target behind it passed.
        guard let data = CappedFile.read(url, cap: maxTextBytes) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    // MARK: - .nav parsing

    /// Each `\beamer@framepages {start}{end}` in the `.nav` file gives the 1-based
    /// page range of a frame, emitted once per frame in document order. Converted
    /// here to 0-based closed ranges.
    private static let framePagesRegex =
        try? NSRegularExpression(pattern: #"\\beamer@framepages\s*\{(\d+)\}\{(\d+)\}"#)

    private static func framePages(_ nav: String) -> [ClosedRange<Int>] {
        guard let re = framePagesRegex else { return [] }
        let ns = nav as NSString
        var ranges: [ClosedRange<Int>] = []
        for m in re.matches(in: nav, range: NSRange(location: 0, length: ns.length)) {
            let a = Int(ns.substring(with: m.range(at: 1))) ?? 0
            let b = Int(ns.substring(with: m.range(at: 2))) ?? 0
            let lo = max(0, a - 1)
            let hi = max(lo, b - 1)
            ranges.append(lo...hi)
        }
        return ranges
    }

    // MARK: - .tex parsing

    /// Walks the (comment-stripped) source, counting frames and collecting the
    /// `\note{...}` bodies that belong to each one.
    private static func framesWithNotes(in rawSource: String) -> [Int: String] {
        let chars = Array(stripComments(rawSource))
        let n = chars.count
        var notes: [Int: [String]] = [:]   // joined once at the end, not per note
        var noteCount = 0
        var frame = -1            // index of the most recently opened frame
        var i = 0
        // An unterminated `{` makes `bracedGroup` walk to the end of the source,
        // so a file full of `\note{` would cost O(n²). Group scanning draws on a
        // budget a well-formed source never comes close to exhausting.
        var scanBudget = 8 * n + (1 << 20)

        while i < n, noteCount < maxNotes {
            guard chars[i] == "\\" else { i += 1; continue }

            // Read the control-word name (letters/`@`) following the backslash.
            var j = i + 1
            while j < n, chars[j].isLetter || chars[j] == "@" { j += 1 }
            if j == i + 1 { i += 2; continue }            // control symbol (\%, \{, …)
            let name = String(chars[(i + 1)..<j])

            switch name {
            case "frame", "againframe":
                frame += 1
                i = j
            case "begin":
                if let (env, after) = bracedGroup(chars, skipSpaces(chars, j), &scanBudget), env == "frame" {
                    frame += 1
                    i = after
                } else {
                    i = j
                }
            case "note":
                var k = skipSpaces(chars, j)
                k = skipOptional(chars, k, open: "<", close: ">")   // \note<2>{…}
                k = skipSpaces(chars, k)
                k = skipOptional(chars, k, open: "[", close: "]")   // \note[item]{…}
                k = skipSpaces(chars, k)
                if let (body, after) = bracedGroup(chars, k, &scanBudget) {
                    let text = cleanup(body)
                    if frame >= 0, !text.isEmpty {
                        notes[frame, default: []].append(text)
                        noteCount += 1
                    }
                    i = after
                } else {
                    i = j
                }
            default:
                i = j
            }
        }
        return notes.mapValues { $0.joined(separator: "\n\n") }
    }

    private static func skipSpaces(_ c: [Character], _ i: Int) -> Int {
        var i = i
        while i < c.count, c[i] == " " || c[i] == "\t" || c[i] == "\n" || c[i] == "\r" { i += 1 }
        return i
    }

    /// Overlay specs and `\note[item]` labels are short, so a longer "optional
    /// group" is malformed and not worth scanning for.
    private static let maxOptionalGroup = 1024

    /// If `c[i]` opens an optional group, returns the index just past its close;
    /// otherwise returns `i` unchanged. The scan is bounded, so an unterminated
    /// group costs a constant rather than a pass over the rest of the source.
    private static func skipOptional(_ c: [Character], _ i: Int, open: Character, close: Character) -> Int {
        guard i < c.count, c[i] == open else { return i }
        var j = i + 1
        let limit = min(c.count, i + 1 + maxOptionalGroup)
        while j < limit, c[j] != close { j += 1 }
        return j < limit ? j + 1 : i
    }

    /// Reads a balanced `{ … }` group starting at `c[i] == "{"`, honouring nested
    /// braces and `\{` / `\}` escapes. Returns the inner text and the index past
    /// the closing brace. Scanning is charged to `budget`, so unterminated groups
    /// cannot add up to a quadratic walk of the source.
    private static func bracedGroup(_ c: [Character], _ i: Int, _ budget: inout Int) -> (String, Int)? {
        guard i < c.count, c[i] == "{" else { return nil }
        var depth = 0
        var j = i
        let start = i + 1
        while j < c.count, budget > 0 {
            let ch = c[j]
            if ch == "\\" { j += 2; budget -= 2; continue }  // skip escaped char
            if ch == "{" { depth += 1 }
            else if ch == "}" {
                depth -= 1
                if depth == 0 { return (String(c[start..<j]), j + 1) }
            }
            j += 1
            budget -= 1
        }
        return nil
    }

    // MARK: - Comment & markup cleanup

    /// Drops everything after an unescaped `%` on each line.
    private static func stripComments(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for line in s.split(separator: "\n", omittingEmptySubsequences: false) {
            var escaped = false
            for ch in line {
                if escaped { out.append(ch); escaped = false; continue }
                if ch == "\\" { out.append(ch); escaped = true; continue }
                if ch == "%" { break }
                out.append(ch)
            }
            out.append("\n")
        }
        return out
    }

    /// Best-effort conversion of a LaTeX note body to readable plain text.
    private static func cleanup(_ tex: String) -> String {
        var s = tex

        // List markup → bullets / blank lines.
        s = regexReplace(s, listMarkup, "\n")
        s = s.replacingOccurrences(of: "\\item", with: "\n• ")
        s = s.replacingOccurrences(of: "\\par", with: "\n\n")
        s = s.replacingOccurrences(of: "\\\\", with: "\n")          // explicit line break

        // Common escaped specials.
        for (esc, plain) in [("\\&", "&"), ("\\%", "%"), ("\\_", "_"),
                             ("\\#", "#"), ("\\$", "$"), ("~", " ")] {
            s = s.replacingOccurrences(of: esc, with: plain)
        }

        // Unwrap simple `\cmd[..]{text}` to its argument (a few passes for nesting),
        // then drop any remaining bare commands and stray braces. The optional
        // argument is tied to its own `[` and bounded in length, so the two
        // whitespace runs cannot trade characters and `[^\]]` cannot swallow the
        // rest of the body — either would make a pass quadratic.
        for _ in 0..<3 {
            s = regexReplace(s, simpleCommand, "$2")
        }
        s = regexReplace(s, bareCommand, "")
        s = s.replacingOccurrences(of: "{", with: "")
        s = s.replacingOccurrences(of: "}", with: "")

        // Tidy whitespace.
        s = regexReplace(s, spaceRun, " ")
        s = regexReplace(s, blankLines, "\n\n")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Compiled once, not once per note: a deck with thousands of notes paid for
    // every pattern again on each.
    private static let listMarkup = regex(#"\\(begin|end)\s*\{(itemize|enumerate|description)\}"#)
    private static let simpleCommand = regex(#"\\[a-zA-Z@]+\*?\s*(?:(\[[^\]]{0,200}\])\s*)?\{([^{}]*)\}"#)
    private static let bareCommand = regex(#"\\[a-zA-Z@]+\*?"#)
    private static let spaceRun = regex(#"[ \t]+"#)
    private static let blankLines = regex(#"\n{3,}"#)

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern)
    }

    private static func regexReplace(_ s: String, _ re: NSRegularExpression?, _ template: String) -> String {
        guard let re else { return s }
        let range = NSRange(location: 0, length: (s as NSString).length)
        return re.stringByReplacingMatches(in: s, range: range, withTemplate: template)
    }
}

/// Reads a small file without trusting what its path points at. The type and
/// size are checked on the open descriptor, so the file checked is the file read:
/// a size taken from the path is a symbolic link's own, which let `/dev/zero` or
/// a huge target through.
enum CappedFile {
    /// The whole file if it is a regular file of at most `cap` bytes, else `nil`.
    /// With `followLinks: false` a symbolic link is refused instead of read
    /// through. Opened non-blocking, so a FIFO in its place cannot stall the
    /// caller in `open`.
    static func read(_ url: URL, cap: Int, followLinks: Bool = true) -> Data? {
        var flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC
        if !followLinks { flags |= O_NOFOLLOW }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, flags)
        }
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & mode_t(0o170000) == mode_t(0o100000),
              st.st_size <= off_t(cap) else { return nil }
        // Read to EOF but never past the cap: a file that grew since the fstat
        // is refused, not truncated.
        var data = Data()
        do {
            while data.count <= cap,
                  let chunk = try handle.read(upToCount: cap + 1 - data.count), !chunk.isEmpty {
                data.append(chunk)
            }
        } catch { return nil }
        return data.count <= cap ? data : nil
    }
}
