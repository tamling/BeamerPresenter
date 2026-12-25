import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Start screen ("home menu") shown before a presentation is loaded: branding and
/// actions on the left, favourites + recents on the right, and a small dashboard
/// (usage stats + version) across the bottom.
struct WelcomeView: View {
    let onOpen: () -> Void
    let onOpenURL: (URL) -> Void

    @State private var recents: [URL] = RecentFiles.load()
    @State private var favorites: [URL] = Favorites.load()
    @State private var browseTarget: BrowseTarget?
    @State private var dropTargeted = false
    @State private var statsTick = 0
    @State private var latexEngine: String?
    @State private var sofficePath: String?
    @ObservedObject private var chrome = WindowChrome.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebarBranding
                    .padding(30)
                    // Clear the traffic lights floating over the top-left
                    // corner (no system title bar any more).
                    .padding(.top, chrome.titlebarHeight)
                    .frame(width: 404)
                Rectangle().fill(Theme.hairline).frame(width: 1)
                library
                    .frame(maxWidth: .infinity)
            }
            Rectangle().fill(Theme.hairline).frame(height: 1)
            dashboard
        }
        .frame(minWidth: 680, minHeight: 460)
        .background(Theme.base)
        .tint(Theme.accentInk)
        // Accept drops anywhere on the home screen — the drop zone below is
        // just the visual anchor (it still lights up while dragging).
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { handleDrop($0) }
        .onReceive(NotificationCenter.default.publisher(for: Favorites.didChange)) { _ in
            favorites = Favorites.load()
        }
        .onReceive(NotificationCenter.default.publisher(for: Stats.didChange)) { _ in
            statsTick += 1
        }
        .sheet(item: $browseTarget) { target in
            FolderBrowser(root: target.url) { url in
                browseTarget = nil
                onOpenURL(url)
            }
        }
    }

    // MARK: - Left

    private var sidebarBranding: some View {
        VStack(alignment: .leading, spacing: 22) {
            // The mark, the name and the pitch read as one centred block — the
            // icon is taken from the running app, so it follows the Night/Paper
            // swap instead of pinning one variant into the window.
            VStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().interpolation(.high)
                    .frame(width: 76, height: 76)
                    .accessibilityHidden(true)
                VStack(spacing: 10) {
                    Text(AppInfo.name).font(.display(30)).tracking(-0.3)
                        .foregroundStyle(Theme.textPrimary)
                    Text("Present · Annotate · Two screens")
                        .font(.mono(10)).textCase(.uppercase).tracking(1.6)
                        .foregroundStyle(Theme.accentInk)
                    Text("Present LaTeX Beamer PDFs with speaker notes — your console on one screen, clean slides on the other.")
                        .font(.ui(15)).foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity)

            Button(action: onOpen) {
                Label("Open PDF · .tex · .pptx", systemImage: "rectangle.on.rectangle")
            }
            .buttonStyle(PrimaryButtonStyle())
            .keyboardShortcut("o", modifiers: .command)

            // The drop zone lives here (not in the library column), so long
            // favourites/recents lists never push it out of the window.
            dropZone
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .frame(minHeight: 120)

            VStack(alignment: .leading, spacing: 8) {
                Rectangle().fill(Theme.hairline).frame(height: 1)
                Text("Tip").microLabel()
                Text("Keep the .tex with \\note{…} next to the PDF — or just open the .tex.")
                    .font(.ui(13)).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // Re-checked on every appear and whenever the app comes back to the
        // front: installing LaTeX/LibreOffice while the app keeps running (it
        // can live on in the menu bar) must not leave a stale "not found".
        .onAppear(perform: refreshDependencies)
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshDependencies()
        }
    }

    /// Probes the disk (and Launch Services) off the main thread, then
    /// publishes the result back on it.
    private func refreshDependencies() {
        DispatchQueue.global(qos: .utility).async {
            let engine = Dependencies.latexEngine()?.name
            let soffice = Dependencies.soffice()
            DispatchQueue.main.async {
                latexEngine = engine
                sofficePath = soffice
            }
        }
    }

    /// Green/yellow startup status of optional dependencies (in the bottom bar).
    private var systemStatus: some View {
        VStack(alignment: .leading, spacing: 5) {
            statusRow(ok: latexEngine != nil,
                      okText: "LaTeX ready — \(latexEngine ?? "")",
                      missingText: "LaTeX not found — install MacTeX to compile .tex")
            statusRow(ok: sofficePath != nil,
                      okText: "LibreOffice ready — .pptx supported",
                      missingText: "LibreOffice not found — needed to open .pptx")
                .help(sofficePath ?? "Looked in /Applications, ~/Applications, Launch Services and Homebrew")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func statusRow(ok: Bool, okText: String, missingText: String) -> some View {
        HStack(spacing: 8) {
            Circle().fill(ok ? Theme.statusOk : Theme.statusWarn).frame(width: 9, height: 9)
                .shadow(color: (ok ? Theme.statusOk : Theme.statusWarn).opacity(0.6), radius: 4)
            Text(ok ? okText : missingText)
                .lineLimit(1).truncationMode(.tail)
        }
    }

    // MARK: - Right (library: favourites + recents, fits the window height)

    /// Shows as many favourites/recents as the column height allows — resize
    /// the window and more entries appear. The scroll view is only a safety
    /// net: in a short window the sections themselves don't fit.
    private var library: some View {
        GeometryReader { geo in
            let layout = libraryLayout(for: geo.size.height - chrome.titlebarHeight)
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeader("Favorite Folders") {
                            smallKeyButton("plus") { addFavoriteFolder() }
                                .help("Add a folder of presentations")
                                .accessibilityLabel("Add a folder of presentations")
                        }
                        if favorites.isEmpty {
                            dashedBox("No favourite folders yet — drop a folder here to pin it.")
                        } else {
                            VStack(spacing: 8) {
                                ForEach(Array(favorites.prefix(layout.favorites)), id: \.self) {
                                    favoriteCard($0, height: layout.rowHeight)
                                }
                            }
                            if favorites.count > layout.favorites {
                                Text("+ \(favorites.count - layout.favorites) more — enlarge the window to see them")
                                    .font(.ui(12)).foregroundStyle(Theme.textFaint)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeader("Recent") {
                            if !recents.isEmpty {
                                Button("Clear") { RecentFiles.clear(); recents = [] }
                                    .buttonStyle(.plain)
                                    .font(.ui(13, "Medium")).foregroundStyle(Theme.accentInk)
                            }
                        }
                        if recents.isEmpty {
                            dashedBox("No recent presentations yet.")
                        } else {
                            VStack(spacing: 8) {
                                ForEach(Array(recents.prefix(layout.recents)), id: \.self) {
                                    recentCard($0, height: layout.rowHeight)
                                }
                            }
                            // Say so when entries were dropped, the way the
                            // favourites list above does.
                            if recents.count > layout.recents {
                                Text("+ \(recents.count - layout.recents) more — enlarge the window to see them")
                                    .font(.ui(12)).foregroundStyle(Theme.textFaint)
                            }
                        }
                    }

                    // With an empty list there's room to spare: fill it with the
                    // console's keyboard shortcuts (handy before a first talk).
                    if layout.showsShortcuts {
                        shortcutsCard
                    }

                    Spacer(minLength: 0)
                }
                .padding(28)
                // Line the section headers up with the sidebar, which sits below
                // the traffic lights.
                .padding(.top, chrome.titlebarHeight)
            }
        }
        .background(Theme.base)
    }

    private var showsShortcuts: Bool { favorites.isEmpty || recents.isEmpty }

    /// The presenter-console keys (see `AppDelegate.handleKey`).
    private static let shortcuts: [(keys: [String], action: String)] = [
        (["←", "→"], "Previous / next slide"),
        (["Space"], "Next slide"),
        (["Home", "End"], "First / last slide"),
        (["G"], "Slide overview"),
        (["B"], "Black audience screen"),
        (["W"], "Whiteboard"),
        (["P"], "Pen"),
        (["L"], "Laser pointer"),
        (["Z"], "Undo stroke"),
        (["C"], "Clear strokes"),
        (["R"], "Reset timer"),
        (["E"], "Translated deck in console"),
        (["Esc"], "Close tool, board or overview"),
        (["⌘", "O"], "Open a presentation"),
    ]

    private var shortcutsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Keyboard shortcuts").microLabel()
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 24, alignment: .leading),
                                GridItem(.flexible(), spacing: 24, alignment: .leading)],
                      alignment: .leading, spacing: 10) {
                ForEach(Self.shortcuts, id: \.action) { item in
                    HStack(spacing: 10) {
                        HStack(spacing: 4) {
                            ForEach(item.keys, id: \.self) { keyCap($0) }
                        }
                        .frame(minWidth: 86, alignment: .leading)
                        Text(item.action)
                            .font(.ui(13)).foregroundStyle(Theme.textSecondary)
                            .lineLimit(1).truncationMode(.tail)
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .nightCard()
    }

    private func keyCap(_ label: String) -> some View {
        Text(label)
            .font(.mono(11, bold: true)).foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 7).frame(minWidth: 26, minHeight: 24)
            .background(Theme.key, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.hairlineStrong, lineWidth: 1))
            .overlay(alignment: .bottom) {   // a hint of key depth
                RoundedRectangle(cornerRadius: 6).fill(Theme.hairlineStrong)
                    .frame(height: 2).padding(.horizontal, 2)
            }
    }

    /// Splits the rows that fit into the column between the two sections
    /// (half each, unused slots handed to the fuller one) — and when fewer
    /// entries exist than would fit, the cards grow to fill the free space.
    private func libraryLayout(for height: CGFloat)
        -> (favorites: Int, recents: Int, rowHeight: CGFloat, showsShortcuts: Bool) {
        let baseRow: CGFloat = 80       // card (~72 pt) + 8 pt spacing
        let cardHeight: CGFloat = 320   // the shortcuts card (~7 rows + title)
        // padding, headers, section gap, hint line — plus the dashed box an
        // empty section shows in place of its rows.
        let fixed: CGFloat = 170 + (favorites.isEmpty ? 62 : 0) + (recents.isEmpty ? 62 : 0)
        // Only offer the shortcuts card while a row still fits beneath it;
        // otherwise it pushes the lists off the bottom of the column.
        let showsCard = showsShortcuts && height - fixed >= cardHeight + baseRow
        let overhead = fixed + (showsCard ? cardHeight : 0)
        let rows = max(2, Int((height - overhead) / baseRow))
        var fav = min(favorites.count, max(1, rows / 2))
        let rec = min(recents.count, rows - fav)
        fav = min(favorites.count, rows - rec)   // hand back unused recent slots
        let shown = max(1, fav + rec)
        let row = min(118, max(72, (height - overhead) / CGFloat(shown) - 8))
        return (fav, rec, row, showsCard)
    }

    private func sectionHeader<T: View>(_ title: String, @ViewBuilder trailing: () -> T) -> some View {
        HStack {
            Text(title).microLabel()
            Spacer()
            trailing()
        }
    }

    private func smallKeyButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 30, height: 26)
                .background(Theme.key, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func dashedBox(_ text: String) -> some View {
        Text(text).font(.ui(15)).foregroundStyle(Theme.textMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.vertical, 22)
            .background(RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Theme.hairlineStrong, style: StrokeStyle(lineWidth: 1, dash: [5])))
    }

    private func tile<G: View>(@ViewBuilder _ glyph: () -> G) -> some View {
        glyph()
            .frame(width: 48, height: 44)
            .background(Theme.key, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.hairline, lineWidth: 1))
    }

    private func recentCard(_ url: URL, height: CGFloat) -> some View {
        Button { onOpenURL(url) } label: {
            HStack(spacing: 13) {
                tile { Text(url.pathExtension.uppercased().isEmpty ? "PDF" : url.pathExtension.uppercased())
                        .font(.mono(10, bold: true)).foregroundStyle(Theme.accentInk) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(url.deletingPathExtension().lastPathComponent)
                        .font(.ui(16, "SemiBold")).foregroundStyle(Theme.textPrimary)
                    Text(url.deletingLastPathComponent().path)
                        .font(.mono(11)).foregroundStyle(Theme.textMuted)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textFaint)
            }
            .padding(.horizontal, 14)
            .frame(height: height)      // grows with the window, filling the column
            .nightCard().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// A favourite folder (left-aligned). Click it to browse and open the files
    /// inside (navigating sub-folders); the minus removes the favourite.
    private func favoriteCard(_ folder: URL, height: CGFloat) -> some View {
        HStack(spacing: 13) {
            Button { browseTarget = BrowseTarget(url: folder) } label: {
                HStack(spacing: 13) {
                    tile { Image(systemName: "folder.fill").foregroundStyle(Theme.accentInk) }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folder.lastPathComponent)
                            .font(.ui(16, "SemiBold")).foregroundStyle(Theme.textPrimary).lineLimit(1)
                        Text("\(Favorites.children(of: folder).files.count) files")
                            .font(.mono(11)).foregroundStyle(Theme.textMuted)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Browse this folder")

            // Named per row, so it's clear which folder goes — and given the
            // plus button's hit area, since it removes something.
            Button { Favorites.remove(folder) } label: {
                Image(systemName: "minus.circle")
                    .frame(width: 30, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
            .help("Remove from favorites")
            .accessibilityLabel("Remove \(folder.lastPathComponent) from favorites")
        }
        .padding(.horizontal, 14)
        .frame(height: height)          // grows with the window, filling the column
        .nightCard()
    }

    // MARK: - Bottom dashboard

    private var dashboard: some View {
        HStack(spacing: 26) {
            statTile("rectangle.on.rectangle", "\(Stats.count)", "Presentations")
            statTile("stopwatch", Stats.format(Stats.averageSeconds), "Avg. session")
            statTile("clock", Stats.format(Stats.totalSeconds), "Total time")

            Spacer(minLength: 16)

            systemStatus
                .layoutPriority(-1)   // truncates first when the window is narrow

            Spacer(minLength: 16)

            VStack(alignment: .trailing, spacing: 3) {
                Text("\(AppInfo.name) \(AppInfo.version)")
                    .font(.ui(13.5, "Medium")).foregroundStyle(Theme.textSecondary)
                Text(AppInfo.buildLine).microLabel()
            }
        }
        .padding(.horizontal, 30)
        .frame(height: 66)
        .background(Theme.raised)
        .id(statsTick)   // refresh when stats change
    }

    private func statTile(_ icon: String, _ value: String, _ title: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.title3).foregroundStyle(Theme.accentInk)
            VStack(alignment: .leading, spacing: 1) {
                Text(value).font(.display(19)).foregroundStyle(Theme.textPrimary)
                Text(title).microLabel()
            }
        }
    }

    // MARK: - Actions

    private func addFavoriteFolder() {
        let panel = NSOpenPanel()
        panel.title = "Add Folder to Favorites"
        panel.prompt = "Add"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Favorites.add(url)   // posts didChange → refreshes the list
        }
    }

    /// Compact drop target for the sidebar (drops land anywhere on the
    /// window; this is the visual anchor).
    private var dropZone: some View {
        ZStack {
            DotGrid().opacity(0.6)
            VStack(spacing: 10) {
                ZStack {
                    Circle().strokeBorder(Theme.accentRing.opacity(dropTargeted ? 1 : 0.7), lineWidth: 1.5)
                        .frame(width: 44, height: 44)
                        .shadow(color: Theme.accent.opacity(dropTargeted ? 0.6 : 0.25), radius: 10)
                    Image(systemName: "arrow.down").font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.accentInk)
                }
                Text("Drop a PDF, .tex or .pptx")
                    .font(.display(15)).foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.center)
                Text("anywhere in this window — a folder becomes a favourite")
                    .font(.ui(12)).foregroundStyle(Theme.textFaint)
                    .multilineTextAlignment(.center)
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, minHeight: 120)
        .background(dropTargeted ? Theme.accentDim : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .strokeBorder(dropTargeted ? Theme.accentRing : Theme.hairlineStrong,
                          style: StrokeStyle(lineWidth: 1.5, dash: [5])))
    }

    /// Handles a file drop anywhere on the home screen: a folder becomes a
    /// favourite, a presentation file opens.
    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                guard let data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                var isDir: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                DispatchQueue.main.async {
                    if exists, isDir.boolValue {
                        Favorites.add(url)            // a folder → favorite
                    } else {
                        let ext = url.pathExtension.lowercased()
                        if ["pdf", "tex", "pptx", "ppt", "odp"].contains(ext) { onOpenURL(url) }
                    }
                }
            }
        }
        return true
    }
}

/// A faint dotted grid, used behind the drop zone.
struct DotGrid: View {
    var step: CGFloat = 15

    var body: some View {
        Canvas { ctx, size in
            let r: CGFloat = 0.9
            var y = step
            while y < size.height {
                var x = step
                while x < size.width {
                    ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)),
                             with: .color(Theme.textFaint.opacity(0.55)))
                    x += step
                }
                y += step
            }
        }
    }
}

/// Identifies the favourite folder currently being browsed (for `.sheet(item:)`).
struct BrowseTarget: Identifiable {
    let id = UUID()
    let url: URL
}

/// A small file browser for a favourite folder: navigate into sub-folders and
/// open a `.pdf` or `.tex`. A search field and pinned section headers keep it
/// organised when a folder holds many files. Presented as a sheet.
struct FolderBrowser: View {
    let root: URL
    let onOpen: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var stack: [URL]
    @State private var query = ""

    init(root: URL, onOpen: @escaping (URL) -> Void) {
        self.root = root
        self.onOpen = onOpen
        _stack = State(initialValue: [root])
    }

    private var current: URL { stack.last ?? root }

    private func matches(_ url: URL) -> Bool {
        query.isEmpty || url.lastPathComponent.localizedCaseInsensitiveContains(query)
    }

    var body: some View {
        let kids = Favorites.children(of: current)
        let folders = kids.folders.filter(matches)
        let files = kids.files.filter(matches)

        VStack(spacing: 0) {
            // Header: back · current folder · done.
            HStack(spacing: 10) {
                Button { if stack.count > 1 { stack.removeLast(); query = "" } } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.plain)
                .disabled(stack.count <= 1)
                .foregroundStyle(stack.count > 1 ? Theme.textPrimary : Theme.textFaint)
                .help("Back to the enclosing folder")
                .accessibilityLabel("Back to the enclosing folder")

                Image(systemName: "folder.fill").foregroundStyle(Theme.accentInk)
                Text(current.lastPathComponent)
                    .font(.ui(15, "SemiBold")).foregroundStyle(Theme.textPrimary).lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.plain).foregroundStyle(Theme.accentInk)
            }
            .padding(14)

            // Search.
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.textMuted)
                TextField("Search", text: $query).textFieldStyle(.plain)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(Theme.inset, in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 12).padding(.bottom, 10)

            Rectangle().fill(Theme.hairline).frame(height: 1)

            if folders.isEmpty && files.isEmpty {
                Spacer()
                Text(query.isEmpty ? "Empty folder" : "No matches")
                    .font(.ui(14)).foregroundStyle(Theme.textMuted)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3, pinnedViews: [.sectionHeaders]) {
                        if !folders.isEmpty {
                            Section {
                                ForEach(folders, id: \.self) { folderRow($0) }
                            } header: { sectionLabel("Folders", folders.count) }
                        }
                        if !files.isEmpty {
                            Section {
                                ForEach(files, id: \.self) { fileRow($0) }
                            } header: { sectionLabel("Files", files.count) }
                        }
                    }
                    .padding(8)
                }
            }
        }
        .frame(width: 380, height: 460)
        .background(Theme.base)
    }

    private func sectionLabel(_ title: String, _ count: Int) -> some View {
        HStack {
            Text("\(title) · \(count)")
                .font(.mono(10)).textCase(.uppercase).tracking(1).foregroundStyle(Theme.textMuted)
            Spacer()
        }
        .padding(.horizontal, 6).padding(.vertical, 6)
        .background(Theme.base)
    }

    private func folderRow(_ url: URL) -> some View {
        Button { stack.append(url); query = "" } label: {
            HStack(spacing: 11) {
                Image(systemName: "folder.fill").foregroundStyle(Theme.accentInk).frame(width: 22)
                Text(url.lastPathComponent).font(.ui(14)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.textFaint)
            }
            .padding(.horizontal, 12).padding(.vertical, 9).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
    }

    private func fileRow(_ url: URL) -> some View {
        Button { onOpen(url) } label: {
            HStack(spacing: 11) {
                Text(url.pathExtension.uppercased())
                    .font(.mono(9, bold: true)).foregroundStyle(Theme.accentInk)
                    .frame(width: 30)
                    .padding(.vertical, 4)
                    .background(Theme.accentDim, in: RoundedRectangle(cornerRadius: 5))
                Text(url.deletingPathExtension().lastPathComponent)
                    .font(.ui(14)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                Spacer()
                Image(systemName: "arrow.up.forward.app").font(.caption).foregroundStyle(Theme.textFaint)
            }
            .padding(.horizontal, 12).padding(.vertical, 8).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
    }
}
