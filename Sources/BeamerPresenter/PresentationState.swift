import SwiftUI
import PDFKit
import Combine

/// Active drawing tool on the slide.
enum Tool { case none, pen, laser }

/// The fixed pen palette, shared by the in-app colour swatches and the menu bar.
enum PenPalette {
    static let colors: [(name: String, color: Color)] =
        [("Red", PenInk.red), ("Yellow", PenInk.yellow),
         ("Green", PenInk.green), ("Blue", PenInk.blue)]
}

/// One freehand annotation, stored in *unit* coordinates (0...1 of the slide
/// rect) and a *relative* width so it scales identically on the small presenter
/// pane and the full audience screen.
struct Stroke: Identifiable {
    let id = UUID()
    var points: [CGPoint]
    var color: Color
    var width: CGFloat   // fraction of slide width
}

/// Remembers the last viewed slide per presentation (keyed by file path), so
/// reopening a deck resumes where you left off instead of starting over.
enum SlidePositions {
    private static let key = "lastSlideByPath"

    static func save(_ index: Int, for url: URL) {
        var map = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
        map[url.path] = index
        UserDefaults.standard.set(map, forKey: key)
    }

    static func restore(for url: URL, pageCount: Int) -> Int {
        let map = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
        return min(max(0, map[url.path] ?? 0), max(0, pageCount - 1))
    }

    /// Drops entries whose files no longer exist (run once at launch, so the
    /// map doesn't grow forever).
    static func prune() {
        guard var map = UserDefaults.standard.dictionary(forKey: key) as? [String: Int],
              !map.isEmpty else { return }
        let dead = map.keys.filter { !FileManager.default.fileExists(atPath: $0) }
        guard !dead.isEmpty else { return }
        dead.forEach { map[$0] = nil }
        UserDefaults.standard.set(map, forKey: key)
    }
}

/// Single source of truth shared by both windows. A keypress or click mutates
/// state here and the presenter + audience views update in lockstep.
final class PresentationState: ObservableObject {
    @Published private(set) var sourceURL: URL?          // the opened PDF on disk
    @Published private(set) var slideDoc: PDFDocument?   // left half (or full page)
    @Published private(set) var notesDoc: PDFDocument?   // right half, nil for plain PDFs

    // Translated twin deck (e.g. the English version of Norwegian slides):
    // shown in the *console* instead of the audience deck while enabled —
    // the audience always sees the primary deck.
    @Published private(set) var referenceDoc: PDFDocument?
    @Published var showReference = false
    var hasReference: Bool { referenceDoc != nil }
    @Published private(set) var textNotes: [Int: String] = [:]   // notes parsed from a sibling .tex
    @Published private(set) var pageCount: Int = 0
    @Published private(set) var isLoaded: Bool = false

    /// True when this deck has any notes at all — either a PDF notes column or
    /// `\note{}` text read from the `.tex` source.
    var hasNotes: Bool { notesDoc != nil || !textNotes.isEmpty }
    @Published private(set) var title: String = ""
    @Published private(set) var slideAspect: CGFloat = 16.0 / 9.0

    @Published var index: Int = 0
    @Published var blackout: Bool = false
    @Published var showOverview: Bool = false
    @Published var scratch: String = ""          // free-form notes, saved next to the PDF as .txt

    // Elapsed timer with start/stop/reset.
    @Published private(set) var timerRunning = true
    @Published private(set) var startDate = Date()   // start of the current running segment
    private var accumulated: TimeInterval = 0        // time banked from previous segments

    /// Total elapsed presentation time, accounting for pauses.
    var elapsedSeconds: TimeInterval {
        timerRunning ? accumulated + Date().timeIntervalSince(startDate) : accumulated
    }

    /// Optional lecture target in minutes (0 = off). A normal lecture slot is
    /// 45 min; a double slot is 90 min (2 × 45). Persisted across launches.
    @Published var lectureMinutes: Int = UserDefaults.standard.integer(forKey: "lectureMinutes") {
        didSet { UserDefaults.standard.set(lectureMinutes, forKey: "lectureMinutes") }
    }

    /// Seconds left until the lecture target (negative once over), or nil if off.
    var remainingSeconds: TimeInterval? {
        lectureMinutes > 0 ? TimeInterval(lectureMinutes * 60) - elapsedSeconds : nil
    }

    /// Whiteboard appearance on screen: a white board or the dark Night board.
    /// Persisted across launches. The PDF/board export always stays light.
    @Published var boardLight: Bool = UserDefaults.standard.bool(forKey: "boardLight") {
        didSet { UserDefaults.standard.set(boardLight, forKey: "boardLight") }
    }

    /// The style the on-screen board renders in (presenter + audience).
    var boardStyle: BoardStyle { boardLight ? .light : .dark }

    // Mentimeter: when active, the audience screen shows the live present view.
    @Published var mentiActive = false
    @Published var mentiPresentURL: URL?

    func startMenti(_ url: URL) { mentiPresentURL = url; mentiActive = true }
    func stopMenti() { mentiActive = false }

    // Annotation / laser
    @Published var tool: Tool = .none
    @Published var penColor: Color = .red
    @Published var strokes: [Int: [Stroke]] = [:] { didSet { hasUnsavedChanges = true } }
    @Published var currentStroke: [CGPoint] = []
    @Published var laserPoint: CGPoint?

    // Whiteboards (blank scratch slides). `activeBoardIndex == nil` means the
    // deck is showing; a non-nil index overlays that board on both screens.
    @Published var boards: [Whiteboard] = [] { didSet { hasUnsavedChanges = true } }
    @Published var activeBoardIndex: Int?
    /// The board that was showing when it was last dismissed, so reopening
    /// returns to it (by id — deleting a board shifts the indices).
    private var lastBoardID: UUID?
    @Published var selectedItemID: UUID?
    @Published var boardStroke: [CGPoint] = []   // in-progress ink on the board

    /// True once the deck has unexported ink or whiteboard edits. Set whenever the
    /// strokes/boards change, cleared on load, unload, and a successful export — so
    /// the app can offer to save before the deck is closed or discarded.
    @Published private(set) var hasUnsavedChanges = false

    /// Call after the deck has been exported to a PDF: the edits are now saved.
    func markSaved() { hasUnsavedChanges = false }

    /// Bounded thumbnail cache (pages × size buckets would otherwise pile up
    /// across zoom levels for the whole session). Bounded by bitmap bytes as
    /// well as by count, since a count alone says nothing about memory.
    private let thumbCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 600
        cache.totalCostLimit = 256 << 20   // ~256 MB of thumbnails
        return cache
    }()

    // MARK: - Loading

    @discardableResult
    func load(url: URL) -> Bool {
        // Validate everything *before* touching any state, so a failed load of
        // a second deck can't leave half-mutated state behind (wrong sourceURL
        // would also mis-key the saved slide positions).
        guard let probe = PDFDocument(url: url), probe.pageCount > 0,
              probe.pageCount <= PDFModel.maxPageCount else { return false }
        let split = PDFModel.isNotesLayout(probe)
        guard let doc = PDFModel.croppedDocument(url: url, half: split ? .left : .full),
              let first = doc.page(at: 0) else { return false }
        let notes = split ? PDFModel.croppedDocument(url: url, half: .right) : nil

        if isLoaded { recordCurrentSession(); saveScratch() }   // finish the previous deck first
        sourceURL = url
        slideDoc = doc
        notesDoc = notes

        let box = first.bounds(for: .cropBox)
        let aspect = box.width / max(box.height, 1)
        // A degenerate page box (zero width) would otherwise lay every slide
        // out at zero width on both screens; fall back to 16:9 instead.
        slideAspect = (aspect.isFinite && aspect > 0) ? aspect : 16.0 / 9.0
        pageCount = doc.pageCount
        // A split deck already carries its notes in the right half; for a plain
        // PDF, fall back to `\note{}` text from a sibling `.tex`, then to
        // PowerPoint speaker notes from a sibling `.pptx` (converted decks).
        if split {
            textNotes = [:]
        } else {
            let tex = TexNotes.load(forPDF: url, pageCount: doc.pageCount)
            textNotes = tex.isEmpty ? PptxNotes.load(forPDF: url, pageCount: doc.pageCount) : tex
        }
        title = url.deletingPathExtension().lastPathComponent
        loadScratch()
        thumbCache.removeAllObjects()
        strokes.removeAll()
        currentStroke = []
        laserPoint = nil
        tool = .none
        boards.removeAll()
        activeBoardIndex = nil
        lastBoardID = nil
        selectedItemID = nil
        boardStroke = []
        // Resume where this deck was left last time (first slide for new decks).
        index = SlidePositions.restore(for: url, pageCount: doc.pageCount)
        // A translated twin deck next to the file (talk-no.pdf ↔ talk-en.pdf)
        // is picked up automatically; `E` toggles it in the console.
        referenceDoc = nil
        showReference = false
        if let twin = ReferenceDeck.autoDetect(for: url, pageCount: doc.pageCount) {
            loadReference(url: twin)
        }
        // Start blacked out per Settings, resumed deck or not — a deck opened
        // again mid-presentation must not put its slide on the projector before
        // the presenter is ready. Turn the setting off to resume live.
        blackout = UserDefaults.standard.object(forKey: Prefs.startBlackedOut) as? Bool ?? true
        showOverview = false
        accumulated = 0
        timerRunning = true
        startDate = Date()
        isLoaded = true
        hasUnsavedChanges = false   // a freshly loaded deck has nothing to save yet
        return true
    }

    func unload() {
        recordCurrentSession()
        saveScratch()
        scratch = ""
        scratchSaved = ""
        scratchLoaded = false
        sourceURL = nil
        slideDoc = nil
        notesDoc = nil
        referenceDoc = nil
        showReference = false
        textNotes = [:]
        pageCount = 0
        title = ""
        thumbCache.removeAllObjects()
        strokes.removeAll()
        currentStroke = []
        laserPoint = nil
        tool = .none
        boards.removeAll()
        activeBoardIndex = nil
        lastBoardID = nil
        selectedItemID = nil
        boardStroke = []
        index = 0
        blackout = false
        showOverview = false
        isLoaded = false
        hasUnsavedChanges = false
        mentiActive = false
        mentiPresentURL = nil
    }

    // MARK: - Reference (translated twin) deck

    /// Loads a translated twin deck shown in the console while `showReference`
    /// is on. Split-notes twins contribute their slide half only. The twin must
    /// have the same page count as the deck — like the auto-detected one — or
    /// the console would silently show a stale slide past its last page.
    /// Validated before anything is assigned, so a rejected pick leaves an
    /// already-loaded twin in place.
    @discardableResult
    func loadReference(url: URL) -> Bool {
        guard let probe = PDFDocument(url: url), probe.pageCount > 0,
              probe.pageCount == pageCount else { return false }
        let split = PDFModel.isNotesLayout(probe)
        guard let doc = PDFModel.croppedDocument(url: url, half: split ? .left : .full) else { return false }
        referenceDoc = doc
        showReference = true
        return true
    }

    func clearReference() {
        referenceDoc = nil
        showReference = false
    }

    func toggleReference() {
        guard hasReference else { return }
        showReference.toggle()
    }

    // MARK: - Scratch notes & session stats

    /// Free-form scratch notes are stored as `<pdf-name>.notes.txt` next to the PDF.
    private var scratchURL: URL? {
        sourceURL?.deletingPathExtension().appendingPathExtension("notes").appendingPathExtension("txt")
    }

    /// True once `loadScratch` either read the notes file or found none — i.e.
    /// the file at `scratchURL` is the app's own to rewrite or remove. It stays
    /// false for a file that is there but couldn't be read (a foreign encoding,
    /// a directory, no permission), so hand-written notes the app can't decode
    /// are never silently destroyed.
    private var scratchLoaded = false

    /// The notes text as it is on disk (empty for no file), so `saveScratch`
    /// writes only what was actually typed — never a file merely because a deck
    /// was opened or closed.
    private var scratchSaved = ""

    /// Scratch notes are typed text; a larger file is not the app's own.
    private static let maxScratchBytes = 4 << 20

    /// Whether something is at the notes path, and whether it is a regular file —
    /// the entry itself, never what a symbolic link there points at.
    private func scratchEntry(_ url: URL) -> (exists: Bool, regular: Bool) {
        guard let st = FileType.lstatus(url.path) else { return (false, false) }
        return (true, FileType.isRegular(st))
    }

    private func loadScratch() {
        scratch = ""
        scratchSaved = ""
        guard let url = scratchURL else { scratchLoaded = false; return }
        let entry = scratchEntry(url)
        guard entry.exists else { scratchLoaded = true; return }   // none yet: the path is ours
        // Read only a regular file, and never through a link: a `.notes.txt`
        // linked to ~/.ssh/id_rsa was read and then written back into the
        // deck's folder as a plain file. Anything else counts as unreadable,
        // so it is moved aside rather than overwritten.
        if entry.regular,
           let data = CappedFile.read(url, cap: Self.maxScratchBytes, followLinks: false),
           let text = String(data: data, encoding: .utf8) {
            scratch = text
            scratchSaved = text
            scratchLoaded = true
        } else {
            scratchLoaded = false
        }
    }

    func saveScratch() {
        guard let url = scratchURL, scratch != scratchSaved else { return }
        let fm = FileManager.default
        let entry = scratchEntry(url)
        if scratch.isEmpty {
            // Clean up only a regular notes file the app itself read or wrote.
            guard scratchLoaded, entry.regular else { return }
            do { try fm.trashItem(at: url, resultingItemURL: nil) }
            catch { try? fm.removeItem(at: url) }   // volumes without a Trash
            if !scratchEntry(url).exists { scratchSaved = "" }
        } else {
            if !scratchLoaded, entry.exists, !moveScratchAside(url) { return }
            // Atomic: written beside and renamed over, which replaces the entry
            // itself rather than writing through it.
            if (try? scratch.write(to: url, atomically: true, encoding: .utf8)) != nil {
                scratchSaved = scratch
                scratchLoaded = true
            }
        }
    }

    /// Moves an unreadable `<pdf-name>.notes.txt` to a free `.bak` name so the
    /// app's own notes can take the path without overwriting the user's file.
    /// False means nothing could be moved — then the file is left alone.
    private func moveScratchAside(_ url: URL) -> Bool {
        let fm = FileManager.default
        for n in 1...20 {
            let backup = url.appendingPathExtension(n == 1 ? "bak" : "bak\(n)")
            if fm.fileExists(atPath: backup.path) { continue }
            guard (try? fm.moveItem(at: url, to: backup)) != nil else { return false }
            scratchLoaded = true   // the path is the app's from here on
            return true
        }
        return false
    }

    /// Records the elapsed time of the current deck into the usage stats.
    func recordCurrentSession() {
        guard isLoaded else { return }
        Stats.record(seconds: elapsedSeconds)
        accumulated = 0           // so a later call doesn't double-count
        startDate = Date()
    }

    // MARK: - Navigation

    /// While a board is showing, a clicker press (or arrow key) only dismisses
    /// it — one press shouldn't both drop the board and move the deck on. The
    /// next press navigates as usual.
    func next() {
        if isBoardActive { hideBoard(); return }
        go(to: index + 1)
    }

    func previous() {
        if isBoardActive { hideBoard(); return }
        go(to: index - 1)
    }

    func goToFirst() { go(to: 0) }
    func goToLast()  { go(to: pageCount - 1) }

    func go(to i: Int) {
        guard pageCount > 0 else { return }
        if activeBoardIndex != nil { hideBoard() }   // navigating slides leaves the board
        let clamped = min(max(0, i), pageCount - 1)
        if clamped != index {
            currentStroke = []
            laserPoint = nil
            index = clamped
            // Persist only on an actual change — not on every key repeat at
            // the first/last slide.
            if let url = sourceURL { SlidePositions.save(clamped, for: url) }
        }
    }

    func resetTimer() {
        accumulated = 0
        startDate = Date()
    }

    /// Pauses or resumes the elapsed timer.
    func toggleTimer() {
        if timerRunning {
            accumulated += Date().timeIntervalSince(startDate)
            timerRunning = false
        } else {
            startDate = Date()
            timerRunning = true
        }
    }

    // MARK: - Tools / annotations

    func toggleTool(_ t: Tool) {
        tool = (tool == t) ? .none : t
        if tool != .laser { laserPoint = nil }
        if tool != .pen { currentStroke = [] }
    }

    func beginStroke(at p: CGPoint) { currentStroke = [p] }
    func extendStroke(to p: CGPoint) { currentStroke.append(p) }

    func endStroke(width: CGFloat = 0.004) {
        defer { currentStroke = [] }
        guard currentStroke.count > 1 else { return }
        strokes[index, default: []].append(Stroke(points: currentStroke, color: penColor, width: width))
    }

    func setLaser(_ p: CGPoint?) { laserPoint = p }

    /// Undo / clear / "has ink" route to the active board when one is showing,
    /// so the control bar and keyboard shortcuts work in both contexts.
    func undoStroke() {
        if activeBoardIndex != nil { boardUndo(); return }
        guard var s = strokes[index], !s.isEmpty else { return }
        s.removeLast()
        strokes[index] = s.isEmpty ? nil : s
    }

    func clearStrokes() {
        if activeBoardIndex != nil { boardClearInk(); return }
        strokes[index] = nil
        currentStroke = []
    }

    var hasInkOnCurrentSlide: Bool {
        if let board = activeBoard { return !board.strokes.isEmpty }
        return !(strokes[index]?.isEmpty ?? true)
    }

    // MARK: - Whiteboards

    var activeBoard: Whiteboard? {
        guard let i = activeBoardIndex, boards.indices.contains(i) else { return nil }
        return boards[i]
    }

    var isBoardActive: Bool { activeBoardIndex != nil }

    /// True when there's nothing drawn or placed on the active board yet.
    var activeBoardIsEmpty: Bool {
        guard let board = activeBoard else { return true }
        return board.strokes.isEmpty && board.items.isEmpty
    }

    /// True when the deck has any ink or whiteboards worth exporting.
    var hasAnnotations: Bool {
        !boards.isEmpty || strokes.values.contains { !$0.isEmpty }
    }

    var selectedItem: BoardItem? {
        guard let id = selectedItemID else { return nil }
        return activeBoard?.items.first { $0.id == id }
    }

    func toggleBoard() { isBoardActive ? hideBoard() : showBoards() }

    /// Shows a board, creating the first one on demand — and returns to the
    /// board that was showing last, not to the final one in the list.
    func showBoards() {
        if boards.isEmpty {
            addBoard()
        } else {
            let remembered = lastBoardID.flatMap { id in boards.firstIndex { $0.id == id } }
            activeBoardIndex = remembered ?? boards.count - 1
        }
    }

    func hideBoard() {
        lastBoardID = activeBoard?.id   // so W / Board reopens this board
        activeBoardIndex = nil
        selectedItemID = nil
        boardStroke = []
    }

    func addBoard() {
        boards.append(Whiteboard(name: "Whiteboard \(boards.count + 1)", slideIndex: index))
        activeBoardIndex = boards.count - 1
        selectedItemID = nil
        boardStroke = []
    }

    func nextBoard() {
        guard let i = activeBoardIndex, i + 1 < boards.count else { return }
        activeBoardIndex = i + 1
        selectedItemID = nil
    }

    func previousBoard() {
        guard let i = activeBoardIndex, i > 0 else { return }
        activeBoardIndex = i - 1
        selectedItemID = nil
    }

    func deleteActiveBoard() {
        guard let i = activeBoardIndex else { return }
        boards.remove(at: i)
        activeBoardIndex = boards.isEmpty ? nil : min(i, boards.count - 1)
        selectedItemID = nil
        boardStroke = []
    }

    private func mutateActiveBoard(_ change: (inout Whiteboard) -> Void) {
        guard let i = activeBoardIndex, boards.indices.contains(i) else { return }
        change(&boards[i])
    }

    // Items
    func addItem(_ kind: BoardItem.Kind) {
        let item = BoardItem.makeDefault(kind)
        mutateActiveBoard { $0.items.append(item) }
        selectedItemID = item.id
    }

    /// Inserts a text item pre-filled with `text` (used by the quick commands).
    func addTextItem(_ text: String) {
        var item = BoardItem.makeDefault(.text)
        item.text = text
        mutateActiveBoard { $0.items.append(item) }
        selectedItemID = item.id
    }

    func deleteItem(_ id: UUID) {
        mutateActiveBoard { $0.items.removeAll { $0.id == id } }
        if selectedItemID == id { selectedItemID = nil }
    }

    /// Adds an empty table of the chosen size (rows × columns), like the grid
    /// picker in Apple Notes.
    func addTable(rows: Int, columns: Int) {
        let r = max(1, rows), c = max(1, columns)
        let line = Array(repeating: "", count: c).joined(separator: " | ")
        let text = Array(repeating: line, count: r).joined(separator: "\n")
        let width = min(0.9, max(0.3, CGFloat(c) * 0.14))
        let item = BoardItem(kind: .table, center: CGPoint(x: 0.5, y: 0.4), width: width, text: text)
        mutateActiveBoard { $0.items.append(item) }
        selectedItemID = item.id
    }

    func updateItemText(_ id: UUID, _ text: String) {
        mutateActiveBoard { board in
            if let k = board.items.firstIndex(where: { $0.id == id }) { board.items[k].text = text }
        }
    }

    func moveItem(_ id: UUID, to center: CGPoint) {
        mutateActiveBoard { board in
            if let k = board.items.firstIndex(where: { $0.id == id }) {
                board.items[k].center = CGPoint(x: clamp01(center.x), y: clamp01(center.y))
            }
        }
    }

    func scaleItem(_ id: UUID, by factor: CGFloat) {
        mutateActiveBoard { board in
            if let k = board.items.firstIndex(where: { $0.id == id }) {
                board.items[k].width = min(max(0.05, board.items[k].width * factor), 1)
                board.items[k].fontScale = min(max(0.02, board.items[k].fontScale * factor), 0.2)
            }
        }
    }

    /// Sets an item's width (e.g. from a drag handle), scaling its font to match.
    func setItemWidth(_ id: UUID, _ width: CGFloat) {
        mutateActiveBoard { board in
            guard let k = board.items.firstIndex(where: { $0.id == id }) else { return }
            let old = max(board.items[k].width, 0.0001)
            let w = min(max(width, 0.05), 1)
            board.items[k].width = w
            board.items[k].fontScale = min(max(board.items[k].fontScale * (w / old), 0.02), 0.2)
        }
    }

    func deleteSelectedItem() {
        guard let id = selectedItemID else { return }
        mutateActiveBoard { $0.items.removeAll { $0.id == id } }
        selectedItemID = nil
    }

    // Board ink
    func boardBeginStroke(at p: CGPoint) { boardStroke = [p] }
    func boardExtendStroke(to p: CGPoint) { boardStroke.append(p) }

    func boardEndStroke(width: CGFloat = 0.004) {
        defer { boardStroke = [] }
        guard boardStroke.count > 1 else { return }
        let stroke = Stroke(points: boardStroke, color: penColor, width: width)
        mutateActiveBoard { $0.strokes.append(stroke) }
    }

    func boardUndo() {
        mutateActiveBoard { if !$0.strokes.isEmpty { $0.strokes.removeLast() } }
    }

    func boardClearInk() {
        mutateActiveBoard { $0.strokes.removeAll() }
        boardStroke = []
    }

    private func clamp01(_ v: CGFloat) -> CGFloat { min(max(0, v), 1) }

    // MARK: - Thumbnails

    /// Lazily renders and caches a thumbnail of the slide half for the strip and
    /// the overview grid. The cache is keyed by page *and* height, since the
    /// strip's thumbnails are zoomable while the overview uses its own size.
    func thumbnail(at i: Int, height: CGFloat = 110) -> NSImage? {
        guard let doc = slideDoc, i >= 0, i < doc.pageCount, let page = doc.page(at: i) else { return nil }
        let key = "\(i)@\(Int(height))" as NSString
        if let cached = thumbCache.object(forKey: key) { return cached }
        let box = page.bounds(for: .cropBox)
        let aspect = box.width / max(box.height, 1)
        let safe = (aspect.isFinite && aspect > 0) ? aspect : 16.0 / 9.0
        // Cap the bitmap's pixel count (keeping the aspect ratio, so wide decks
        // aren't distorted): an extremely wide page would otherwise rasterise
        // to hundreds of megabytes per thumbnail.
        let maxPixels: CGFloat = 500_000
        let area = height * height * safe
        let shrink = area > maxPixels ? (maxPixels / area).squareRoot() : 1
        let size = NSSize(width: max(1, height * safe * shrink), height: max(1, height * shrink))
        let image = page.thumbnail(of: size, for: .cropBox)
        thumbCache.setObject(image, forKey: key, cost: Int(size.width * size.height) * 4)
        return image
    }
}
