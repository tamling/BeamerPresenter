import SwiftUI
import PDFKit

/// One freehand annotation in *unit* coordinates (0…1 of the slide) so it scales
/// across slide sizes and (later) the external display.
struct InkStroke: Identifiable {
    let id = UUID()
    var points: [CGPoint]
    var color: Color
    var width: CGFloat               // base width, fraction of slide width
    var pointWidths: [CGFloat] = []  // per-point width from Apple Pencil pressure (empty = uniform)
}

/// Shared state for the presenter: the open document, the current slide, and the
/// per-slide ink.
@MainActor
final class PresentationModel: ObservableObject {
    @Published private(set) var document: PDFDocument?
    @Published private(set) var pageCount = 0
    @Published private(set) var title = ""
    @Published var index = 0
    /// Direction of the last navigation, for the slide-switch animation.
    @Published private(set) var forward = true

    // Pen
    @Published var penActive = false
    @Published var penColor: Color = .red
    @Published var penWidth: CGFloat = 0.004   // fraction of slide width
    @Published var strokes: [Int: [InkStroke]] = [:] { didSet { hasUnsavedChanges = true } }
    @Published var currentStroke: [CGPoint] = []
    @Published var currentWidths: [CGFloat] = []

    /// True once the deck has unexported ink or whiteboard edits (set when the
    /// strokes/boards change; cleared on open, close, and a successful export).
    @Published private(set) var hasUnsavedChanges = false
    func markSaved() { hasUnsavedChanges = false }

    // Laser pointer — a transient dot in unit coords, mirrored to the audience.
    // It is not persisted (not part of `strokes`).
    @Published var laserActive = false
    @Published var laserPoint: CGPoint?

    // Speaker notes
    @Published private(set) var notesByPage: [Int: String] = [:]
    @Published private(set) var splitNotes = false   // double-wide "notes on second screen" deck
    @Published private(set) var notesSourceName: String?
    /// False when notes were placed without a `.nav`, so every frame got a single
    /// page. Correct for a deck without overlays, wrong for one with them.
    @Published private(set) var notesExact = true

    // Whiteboard (scratch boards)
    @Published var boards: [Whiteboard] = [] { didSet { hasUnsavedChanges = true } }
    @Published var activeBoardIndex: Int?
    @Published var selectedItemID: UUID?
    @Published var boardStroke: [CGPoint] = []
    @Published var boardStrokeWidths: [CGFloat] = []

    var isBoardActive: Bool { activeBoardIndex != nil }
    var hasBoardInk: Bool { !(activeBoard?.strokes.isEmpty ?? true) }
    var activeBoard: Whiteboard? {
        guard let i = activeBoardIndex, boards.indices.contains(i) else { return nil }
        return boards[i]
    }

    /// Add a blank board (remembering the current slide) and switch to it.
    func addBoard() {
        boards.append(Whiteboard(name: "Board \(boards.count + 1)", slideIndex: index))
        activeBoardIndex = boards.count - 1
        selectedItemID = nil
        boardStroke = []
    }
    func showBoard(_ i: Int) {
        guard boards.indices.contains(i) else { return }
        activeBoardIndex = i; selectedItemID = nil; boardStroke = []
    }
    func closeBoard() { activeBoardIndex = nil; selectedItemID = nil; boardStroke = [] }
    func deleteActiveBoard() {
        guard let i = activeBoardIndex else { return }
        boards.remove(at: i)
        activeBoardIndex = nil; selectedItemID = nil; boardStroke = []
    }

    // Board items
    func addItem(_ kind: BoardItem.Kind) {
        guard let i = activeBoardIndex else { return }
        let item = BoardItem.makeDefault(kind)
        boards[i].items.append(item)
        selectedItemID = item.id
    }
    /// Insert an empty table of the given size (chosen via the grid picker).
    func addTable(rows: Int, columns: Int) {
        guard let i = activeBoardIndex else { return }
        let r = max(1, rows), c = max(1, columns)
        let line = Array(repeating: " ", count: c).joined(separator: " | ")
        var item = BoardItem.makeDefault(.table)
        item.text = Array(repeating: line, count: r).joined(separator: "\n")
        item.width = min(0.9, 0.16 * CGFloat(c))
        boards[i].items.append(item)
        selectedItemID = item.id
    }

    func moveItem(_ id: UUID, to p: CGPoint) {
        guard let i = activeBoardIndex,
              let j = boards[i].items.firstIndex(where: { $0.id == id }) else { return }
        boards[i].items[j].center = CGPoint(x: min(max(0, p.x), 1), y: min(max(0, p.y), 1))
    }
    func setItemWidth(_ id: UUID, _ w: CGFloat) {
        guard let i = activeBoardIndex,
              let j = boards[i].items.firstIndex(where: { $0.id == id }) else { return }
        boards[i].items[j].width = min(max(0.05, w), 0.95)
    }
    func updateItemText(_ id: UUID, _ text: String) {
        guard let i = activeBoardIndex,
              let j = boards[i].items.firstIndex(where: { $0.id == id }) else { return }
        boards[i].items[j].text = text
    }
    func deleteItem(_ id: UUID) {
        guard let i = activeBoardIndex else { return }
        boards[i].items.removeAll { $0.id == id }
        if selectedItemID == id { selectedItemID = nil }
    }
    func selectedItem() -> BoardItem? {
        guard let id = selectedItemID else { return nil }
        return activeBoard?.items.first { $0.id == id }
    }

    // Board ink
    func boardBeginStroke(at p: CGPoint, width: CGFloat? = nil) {
        boardStroke = [p]; boardStrokeWidths = [width ?? penWidth]
    }
    func boardExtendStroke(to p: CGPoint, width: CGFloat? = nil) {
        boardStroke.append(p); boardStrokeWidths.append(width ?? penWidth)
    }
    func boardEndStroke() {
        defer { boardStroke = []; boardStrokeWidths = [] }
        guard let i = activeBoardIndex, boardStroke.count > 1 else { return }
        boards[i].strokes.append(InkStroke(
            points: boardStroke, color: penColor, width: penWidth, pointWidths: boardStrokeWidths))
    }
    func boardUndoInk() {
        guard let i = activeBoardIndex, !boards[i].strokes.isEmpty else { return }
        boards[i].strokes.removeLast()
    }
    func boardClearInk() {
        guard let i = activeBoardIndex else { return }
        boards[i].strokes.removeAll()
    }

    // Black-out (audience screen). The message / clock / image are user defaults
    // edited in Settings and read by `BlackoutView` via @AppStorage.
    @Published var blackout = false

    func toggleBlackout() { blackout.toggle() }

    // Presentation timer (stopwatch)
    @Published private(set) var timerRunning = false
    private var timerStartedAt: Date?
    private var timerAccumulated: TimeInterval = 0

    /// Optional lecture target in minutes (0 = off). A normal lecture slot is
    /// 45 min; a double slot is 90 min (2 × 45). Persisted across launches.
    @Published var lectureMinutes: Int = UserDefaults.standard.integer(forKey: "lectureMinutes") {
        didSet { UserDefaults.standard.set(lectureMinutes, forKey: "lectureMinutes") }
    }

    /// Seconds left until the lecture target (negative once over), or nil if off.
    var remaining: TimeInterval? {
        lectureMinutes > 0 ? TimeInterval(lectureMinutes * 60) - elapsed : nil
    }

    /// Whiteboard appearance on screen: a white board or the dark Night board.
    /// Persisted across launches. The PDF/board export always stays light.
    @Published var boardLight: Bool = UserDefaults.standard.bool(forKey: "boardLight") {
        didSet { UserDefaults.standard.set(boardLight, forKey: "boardLight") }
    }

    /// The style the on-screen board renders in (presenter + audience).
    var boardStyle: BoardStyle { boardLight ? .light : .dark }

    // Mentimeter: when active, the external display shows the live present view.
    @Published var mentiActive = false
    @Published var mentiPresentURL: URL?
    func startMenti(_ url: URL) { mentiPresentURL = url; mentiActive = true }
    func stopMenti() { mentiActive = false }

    // Your own free-form notes for this deck, autosaved per deck in UserDefaults.
    @Published var scratch: String = ""

    @Published private(set) var recents: [URL] = RecentStore.load()

    /// Seconds elapsed on the presentation timer (live while running).
    var elapsed: TimeInterval {
        timerAccumulated + (timerStartedAt.map { Date().timeIntervalSince($0) } ?? 0)
    }

    func toggleTimer() {
        if timerRunning {
            timerAccumulated = elapsed
            timerStartedAt = nil
        } else {
            timerStartedAt = Date()
        }
        timerRunning.toggle()
    }

    /// Reset to zero; keeps running if it was running.
    func resetTimer() {
        timerAccumulated = 0
        timerStartedAt = timerRunning ? Date() : nil
        objectWillChange.send()
    }

    private var scopedURL: URL?
    private var deckKey: String?

    /// Bounded thumbnail cache, keyed by page *and* height — the strip and the
    /// overview grid ask for different sizes, and a page-only key hands whichever
    /// renders first to both. `NSCache` also purges itself under memory pressure.
    private let thumbCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 600
        cache.totalCostLimit = 128 << 20   // ~128 MB of thumbnails
        return cache
    }()

    /// Append a quick value (time / deck name / slide number) to the scratch notes.
    func appendScratch(_ value: String) {
        scratch += (scratch.isEmpty ? "" : "\n") + value
        saveScratch()
    }
    func saveScratch() {
        guard let key = deckKey else { return }
        UserDefaults.standard.set(scratch, forKey: "scratch:\(key)")
    }
    private func loadScratch() {
        scratch = deckKey.flatMap { UserDefaults.standard.string(forKey: "scratch:\($0)") } ?? ""
    }

    /// Whether the current deck has any notes to show (parsed `.tex` or a split deck).
    var hasNotes: Bool { splitNotes || !notesByPage.isEmpty }

    /// The note text for a page, if any (split decks carry their notes as the
    /// right-hand image, so they return nil here).
    func note(for i: Int) -> String? { notesByPage[i] }

    // MARK: - Loading

    /// Upper bound on the pages a deck may have, as on macOS (`PDFModel`). A
    /// crafted PDF can declare millions of pages in a few megabytes; walking them
    /// all in `detectSplitNotes` would wedge the app before a slide is shown.
    static let maxPageCount = 10_000

    func open(url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        guard let doc = PDFDocument(url: url), doc.pageCount > 0,
              doc.pageCount <= Self.maxPageCount else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return
        }
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = scoped ? url : nil

        document = doc
        pageCount = doc.pageCount
        title = url.deletingPathExtension().lastPathComponent
        // Resume where this deck was left last time (first slide for new decks).
        index = SlidePositions.restore(for: url.standardizedFileURL.path, pageCount: doc.pageCount)
        strokes = [:]
        currentStroke = []
        thumbCache.removeAllObjects()
        notesByPage = [:]
        notesSourceName = nil
        notesExact = true

        detectSplitNotes(doc)
        if !splitNotes {
            // Best-effort: a sibling `.tex` is only reachable when the PDF was
            // opened in place with folder access; otherwise the user can attach
            // one via `loadTexNotes(url:)`.
            let parsed = TexNotes.load(forPDF: url, pageCount: doc.pageCount)
            if !parsed.isEmpty {
                notesByPage = parsed
                notesSourceName = "\(url.deletingPathExtension().lastPathComponent).tex"
            }
        }

        deckKey = url.standardizedFileURL.path
        loadScratch()
        applyDefaults()
        RecentStore.add(url)
        recents = RecentStore.load()
        hasUnsavedChanges = false   // a freshly opened deck has nothing to save yet
    }

    /// Apply the user's Settings defaults when a deck opens.
    private func applyDefaults() {
        let d = UserDefaults.standard
        blackout = d.bool(forKey: "startBlackedOut")
        if let name = d.string(forKey: "defaultPenColorName") {
            penColor = AppColors.color(name)
        }
        let w = d.double(forKey: "defaultPenWidth")
        if w > 0 { penWidth = w }
    }

    /// A Beamer "show notes on second screen" deck has double-wide pages (slide on
    /// the left, notes on the right). Detect it from the first page's aspect ratio
    /// and carve the left/right halves into the bleed/trim boxes so PDFView can
    /// display each half independently.
    private func detectSplitNotes(_ doc: PDFDocument) {
        splitNotes = false
        guard let first = doc.page(at: 0) else { return }
        let b = first.bounds(for: .cropBox)
        guard b.height > 0, b.width / b.height > 2.3 else { return }
        splitNotes = true
        notesSourceName = "Embedded notes (split PDF)"
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let c = page.bounds(for: .cropBox)
            page.setBounds(CGRect(x: c.minX, y: c.minY, width: c.width / 2, height: c.height), for: .bleedBox)
            page.setBounds(CGRect(x: c.midX, y: c.minY, width: c.width / 2, height: c.height), for: .trimBox)
        }
    }

    /// Attach speaker notes from a `.tex` the user picks explicitly (handles the
    /// sandbox case where the sibling file isn't reachable automatically).
    /// Loads notes from a `.tex` the user picked. `navURL` is the matching `.nav`
    /// when they picked that too — the file picker grants access one file at a
    /// time, so without it the `.nav` beside the `.tex` cannot be read and a deck
    /// built with overlays gets its notes on the wrong slides. `notesExact` says
    /// which of the two happened. Returns false when the file held no `\note{}`,
    /// so the caller can tell the user rather than appear to do nothing.
    @discardableResult
    func loadTexNotes(url: URL, navURL: URL? = nil) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let navScoped = navURL?.startAccessingSecurityScopedResource() ?? false
        defer { if navScoped, let navURL { navURL.stopAccessingSecurityScopedResource() } }

        let result = TexNotes.load(fromTex: url, navURL: navURL, pageCount: max(pageCount, 1))
        guard !result.notes.isEmpty else { return false }
        notesByPage = result.notes
        notesExact = result.exact
        notesSourceName = url.lastPathComponent
        return true
    }

    /// Drops notes loaded by hand, leaving the pane empty until another file is
    /// picked or the deck is reopened.
    func clearNotes() {
        notesByPage = [:]
        notesExact = true
        notesSourceName = nil
    }

    func close() {
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        document = nil
        pageCount = 0
        title = ""
        strokes = [:]
        thumbCache.removeAllObjects()
        notesByPage = [:]
        splitNotes = false
        notesSourceName = nil
        boards = []
        activeBoardIndex = nil
        selectedItemID = nil
        boardStroke = []
        deckKey = nil
        scratch = ""
        hasUnsavedChanges = false
        mentiActive = false
        mentiPresentURL = nil
    }

    // MARK: - Navigation

    func next()     { go(to: index + 1) }
    func previous() { go(to: index - 1) }
    func go(to i: Int) {
        guard pageCount > 0 else { return }
        let clamped = min(max(0, i), pageCount - 1)
        forward = clamped >= index
        if clamped != index {
            currentStroke = []
            // Persist only on an actual change — not on every tap at the first
            // or last slide.
            if let key = deckKey { SlidePositions.save(clamped, for: key) }
        }
        index = clamped
    }

    /// The display box used for the on-screen slide — the left half for split decks.
    var slideBox: PDFDisplayBox { splitNotes ? .bleedBox : .cropBox }

    func aspect(of page: Int) -> CGFloat {
        guard let p = document?.page(at: page) else { return 16.0 / 9.0 }
        let box = p.bounds(for: slideBox)
        return box.width / max(box.height, 1)
    }

    // MARK: - Ink

    func beginStroke(at p: CGPoint, width: CGFloat? = nil) {
        currentStroke = [p]; currentWidths = [width ?? penWidth]
    }
    func extendStroke(to p: CGPoint, width: CGFloat? = nil) {
        currentStroke.append(p); currentWidths.append(width ?? penWidth)
    }
    func endStroke() {
        defer { currentStroke = []; currentWidths = [] }
        guard currentStroke.count > 1 else { return }
        strokes[index, default: []].append(InkStroke(
            points: currentStroke, color: penColor, width: penWidth, pointWidths: currentWidths))
    }
    func undoInk() {
        guard var s = strokes[index], !s.isEmpty else { return }
        s.removeLast()
        strokes[index] = s.isEmpty ? nil : s
    }
    func clearInk() { strokes[index] = nil; currentStroke = [] }
    var hasInk: Bool { !(strokes[index]?.isEmpty ?? true) }

    // MARK: - Tool selection (pen / laser are mutually exclusive)

    func togglePen() {
        penActive.toggle()
        if penActive { laserActive = false; laserPoint = nil }
    }
    func toggleLaser() {
        laserActive.toggle()
        if laserActive { penActive = false } else { laserPoint = nil }
    }

    // MARK: - Laser

    func moveLaser(to p: CGPoint) { laserPoint = p }
    func endLaser() { laserPoint = nil }

    // MARK: - Thumbnails

    func thumbnail(_ i: Int, height: CGFloat = 90) -> UIImage? {
        guard let page = document?.page(at: i) else { return nil }
        let key = "\(i)@\(Int(height))" as NSString
        if let cached = thumbCache.object(forKey: key) { return cached }
        let box = page.bounds(for: slideBox)
        let size = CGSize(width: height * (box.width / max(box.height, 1)), height: height)
        let image = page.thumbnail(of: size, for: slideBox)
        let pixels = size.width * size.height
        thumbCache.setObject(image, forKey: key, cost: pixels.isFinite ? Int(pixels) * 4 : 0)
        return image
    }
}

/// Remembers the last viewed slide per deck (keyed by file path), so reopening a
/// presentation resumes where it was left instead of starting over — the same
/// `lastSlideByPath` map the desktop app keeps.
enum SlidePositions {
    private static let key = "lastSlideByPath"

    static func save(_ index: Int, for deckKey: String) {
        var map = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
        map[deckKey] = index
        UserDefaults.standard.set(map, forKey: key)
    }

    static func restore(for deckKey: String, pageCount: Int) -> Int {
        let map = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
        return min(max(0, map[deckKey] ?? 0), max(0, pageCount - 1))
    }
}

/// Recently-opened files, as security-scoped bookmarks in UserDefaults.
enum RecentStore {
    private static let key = "recentBookmarks"
    private static let maxCount = 10

    static func load() -> [URL] {
        let datas = (UserDefaults.standard.array(forKey: key) as? [Data]) ?? []
        return datas.compactMap { data in
            var stale = false
            return try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
        }
    }

    static func add(_ url: URL) {
        guard let bookmark = try? url.bookmarkData() else { return }
        var datas = (UserDefaults.standard.array(forKey: key) as? [Data]) ?? []
        // de-dup by resolved path
        datas.removeAll { data in
            var stale = false
            let u = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
            return u?.path == url.path
        }
        datas.insert(bookmark, at: 0)
        if datas.count > maxCount { datas = Array(datas.prefix(maxCount)) }
        UserDefaults.standard.set(datas, forKey: key)
    }
}
