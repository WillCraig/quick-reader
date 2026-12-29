import RsvpEngine
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Global Settings (SPEC §11), grouped RSVP / Reading / Appearance /
/// Library / Data. Controls bind to @AppStorage (UserDefaults, the live
/// per-device source ReaderView reads). Matching fields mirror onto the
/// unique synced GlobalSettings record (§9, see PacingSettings); inbound
/// CloudKit values are copied back into those keys on appear (#99).
/// Every setting takes effect live — no restart (§11).
struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    // RSVP
    @AppStorage(SettingsKeys.defaultWPM) private var defaultWPM = SettingsDefaults.defaultWPM
    @AppStorage(SettingsKeys.perBookSpeedMemory) private var perBookSpeedMemory = SettingsDefaults.perBookSpeedMemory
    @AppStorage(SettingsKeys.chunkSize) private var chunkSize = SettingsDefaults.chunkSize
    @AppStorage(SettingsKeys.previewTrailLength) private var previewTrailLength = SettingsDefaults.previewTrailLength
    @AppStorage(SettingsKeys.orpColorHex) private var orpColorHex = SettingsDefaults.orpColorHex
    @AppStorage(SettingsKeys.orpBold) private var orpBold = SettingsDefaults.orpBold
    @AppStorage(SettingsKeys.orpUnderline) private var orpUnderline = SettingsDefaults.orpUnderline
    @AppStorage(SettingsKeys.smartPacing) private var smartPacing = SettingsDefaults.smartPacing
    @AppStorage(SettingsKeys.rampIn) private var rampIn = SettingsDefaults.rampIn
    @AppStorage(SettingsKeys.pauseAtChapterEnd) private var pauseAtChapterEnd = SettingsDefaults.pauseAtChapterEnd
    @AppStorage(SettingsKeys.titleCardDuration) private var titleCardDuration = SettingsDefaults.titleCardDuration

    // Reading
    @AppStorage(SettingsKeys.defaultReadingMode) private var defaultReadingMode = SettingsDefaults.defaultReadingMode
    @AppStorage(SettingsKeys.paginationMode) private var paginationMode = SettingsDefaults.paginationMode
    @AppStorage(SettingsKeys.keepScreenAwake) private var keepScreenAwake = SettingsDefaults.keepScreenAwake
    @AppStorage(SettingsKeys.sessionRecap) private var sessionRecap = SettingsDefaults.sessionRecap
    @AppStorage(PushToReadSetting.key) private var pushToRead = PushToReadSetting.defaultEnabled

    // Appearance
    @AppStorage(SettingsKeys.pageFont) private var pageFont = SettingsDefaults.pageFont
    @AppStorage(SettingsKeys.stripFont) private var stripFont = SettingsDefaults.stripFont
    @AppStorage(SettingsKeys.pageFontSize) private var pageFontSize = SettingsDefaults.pageFontSize
    @AppStorage(SettingsKeys.stripFontSize) private var stripFontSize = SettingsDefaults.stripFontSize
    @AppStorage(SettingsKeys.pageTheme) private var pageTheme = SettingsDefaults.pageTheme
    @AppStorage(SettingsKeys.stripTheme) private var stripTheme = SettingsDefaults.stripTheme
    @AppStorage(SettingsKeys.autoSwitchDark) private var autoSwitchDark = SettingsDefaults.autoSwitchDark

    // Library
    @AppStorage(SettingsKeys.iCloudEnabled) private var iCloudEnabled = SettingsDefaults.iCloudEnabled
    @AppStorage(SettingsKeys.finishedThreshold) private var finishedThreshold = SettingsDefaults.finishedThreshold
    @AppStorage(SettingsKeys.duplicateBehavior) private var duplicateBehavior = SettingsDefaults.duplicateBehavior

    @Query(sort: \Book.title) private var books: [Book]

    @State private var showsAdvancedPacing = false
    @State private var showsDataAlert = false
    @State private var dataAlertMessage = ""
    @State private var storageUsedText = "—"
    @State private var isRebuildingCaches = false
    @State private var showsDeleteConfirm = false
    // §10 imported fonts (#30): PostScript names already in the Fonts
    // directory (re-registered at launch by QuickReaderApp).
    @State private var showsFontImporter = false
    @State private var importedFontNames: [String] = ImportedFontStore.availablePostScriptNames()

    private var defaultWPMBinding: Binding<Double> {
        Binding(
            get: { Double(defaultWPM) },
            set: { defaultWPM = Int($0) }
        )
    }

    var body: some View {
        settingsLaunchTask
    }

    /// Form sections. Split from the modifier chain so the compiler
    /// type-checks each piece on its own.
    private var settingsForm: some View {
        Form {
            rsvpSection
            readingSection
            appearanceSection
            librarySection
            dataSection
        }
        .navigationTitle("Settings")
    }

    private var settingsPresentations: some View {
        settingsForm
            .sheet(isPresented: $showsAdvancedPacing) {
                AdvancedPacingView()
            }
            // §10 imported fonts (#30): .ttf/.otf via the Files picker.
            .fileImporter(isPresented: $showsFontImporter, allowedContentTypes: [.font]) { result in
                handleFontImport(result)
            }
            .alert("Quick Reader", isPresented: $showsDataAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(dataAlertMessage)
            }
    }

    // Live @AppStorage edits mirror onto the unique GlobalSettings
    // record so CloudKit has the same values (#99).
    private var settingsRSVPMirrors: some View {
        settingsPresentations
            .onChange(of: defaultWPM) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: perBookSpeedMemory) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: chunkSize) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: previewTrailLength) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: orpColorHex) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: smartPacing) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: rampIn) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: pauseAtChapterEnd) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: titleCardDuration) { _, _ in syncLiveSettingsMirror() }
    }

    private var settingsReadingMirrors: some View {
        settingsRSVPMirrors
            .onChange(of: defaultReadingMode) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: paginationMode) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: keepScreenAwake) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: sessionRecap) { _, _ in syncLiveSettingsMirror() }
    }

    private var settingsLibraryMirrors: some View {
        settingsReadingMirrors
            .onChange(of: iCloudEnabled) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: finishedThreshold) { _, _ in syncLiveSettingsMirror() }
            .onChange(of: duplicateBehavior) { _, _ in syncLiveSettingsMirror() }
    }

    private var settingsLaunchTask: some View {
        settingsLibraryMirrors
            .task {
                GlobalSettings.reconcileLiveSettings(in: modelContext)
                refreshStorageUsed()
                importedFontNames = ImportedFontStore.availablePostScriptNames()
            }
    }

    private func syncLiveSettingsMirror() {
        GlobalSettings.mirrorLiveSettings(in: modelContext)
    }

    // MARK: Data helpers (§11 Data, #35)

    private func refreshStorageUsed() {
        storageUsedText = Self.byteCountText(Self.storageUsedBytes())
    }

    /// Total bytes of stored book files + token caches (§9 container dir).
    private static func storageUsedBytes() -> Int64 {
        let directory = BookImporter.containerDirectory()
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
        ) else { return 0 }
        return contents.reduce(Int64(0)) { total, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            return total + Int64(size)
        }
    }

    private static func byteCountText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var highlightCount: Int {
        books.reduce(0) { $0 + ($1.highlights?.count ?? 0) }
    }

    /// All highlights as Markdown (§9 export) for the share sheet.
    private var highlightsMarkdown: String {
        var markdown = "# Quick Reader highlights\n"
        for book in books {
            let highlights = (book.highlights ?? []).sorted { $0.createdAt < $1.createdAt }
            guard !highlights.isEmpty else { continue }
            markdown += "\n## \(book.title) — \(book.author)\n"
            for highlight in highlights {
                markdown += "\n> \(highlight.text)\n"
                if let note = highlight.note, !note.isEmpty {
                    markdown += "\nNote: \(note)\n"
                }
            }
        }
        return markdown
    }

    /// Whole-library JSON backup payload (§9): positions + highlights.
    /// Original book files are not bundled (they are large; storage-used
    /// plus per-book source names point at them on this device).
    private var backupJSON: String {
        struct BookEntry: Codable {
            var title: String
            var author: String
            var progressFraction: Double
            var chapterIndex: Int
            var tokenIndex: Int
            var sourceFileName: String?
            var highlights: [String]
        }
        struct Backup: Codable { var books: [BookEntry] }
        let backup = Backup(books: books.map { book in
            BookEntry(
                title: book.title,
                author: book.author,
                progressFraction: book.progressFraction,
                chapterIndex: book.bookPosition.chapterIndex,
                tokenIndex: book.bookPosition.tokenIndex,
                sourceFileName: book.sourceFileName,
                highlights: (book.highlights ?? []).sorted { $0.createdAt < $1.createdAt }.map(\.text)
            )
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(backup), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    private func rebuildCaches() {
        isRebuildingCaches = true
        Task {
            defer { isRebuildingCaches = false }
            var rebuilt = 0
            var failed = 0
            // #96: superseded cache names, deleted only after the batch
            // save succeeds (a failed save keeps the old files usable).
            var supersededCacheNames: [(old: String, new: String)] = []
            for book in books where book.sourceFileName != nil {
                do {
                    // §9: token caches are regenerable from the stored source.
                    let prepared = try await BookImporter().rebuild(sourceFileName: book.sourceFileName ?? "")
                    let previousTokenCacheFileName = book.tokenCacheFileName
                    book.tokenCacheFileName = prepared.tokenCacheFileName
                    book.fileHash = prepared.fileHash
                    // #96: refresh the persisted chapter records too, so
                    // the Book Sheet chapter list/titles match the new cache.
                    book.syncChapterRecords(from: prepared)
                    if let previousTokenCacheFileName {
                        supersededCacheNames.append((old: previousTokenCacheFileName, new: prepared.tokenCacheFileName))
                    }
                    BookImporter.scheduleSearchIndexPersist(for: prepared)
                    rebuilt += 1
                } catch {
                    failed += 1
                }
            }
            let saved = modelContext.saveOrLog("save rebuilt token caches")
            if saved {
                for entry in supersededCacheNames where entry.old != entry.new {
                    BookImporter.removeTokenCacheFiles(tokenCacheFileName: entry.old)
                }
            }
            refreshStorageUsed()
            dataAlertMessage = "Rebuilt \(rebuilt) token cache\(rebuilt == 1 ? "" : "s")"
                + (failed > 0 ? "; \(failed) couldn't be rebuilt from their source files." : ".")
                + (saved ? "" : " The rebuilt caches couldn't be saved to your library.")
            showsDataAlert = true
        }
    }

    private func deleteAllData() {
        let count = books.count
        // #95: the shared routine removes records + source/cache/index
        // in BOTH storage locations, position files, the widget
        // snapshot, and per-book/global defaults (lastBookID,
        // local-only registry). Nothing is removed if the save fails.
        if BookDeleter.deleteAll(books, in: modelContext) {
            refreshStorageUsed()
            dataAlertMessage = "Deleted \(count) book\(count == 1 ? "" : "s") and their stored files."
        } else {
            dataAlertMessage = "Your library changes couldn't be saved, so nothing was deleted. Please try again."
        }
        showsDataAlert = true
    }

    // MARK: Sections (§11 RSTP)

    private var rsvpSection: some View {
        Section("RSVP") {
            VStack(alignment: .leading) {
                HStack {
                    Text("Default speed")
                    Spacer()
                    Text("\(defaultWPM) wpm").foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine) // [a11y #36]
                Slider(value: defaultWPMBinding, in: 100...1000, step: 10)
                    .accessibilityLabel("Default speed") // [a11y #36]
                    .accessibilityValue("\(defaultWPM) words per minute")
            }
            Toggle("Remember speed per book", isOn: $perBookSpeedMemory)

            Picker("Chunk size", selection: $chunkSize) {
                Text("1 word").tag(1)
                Text("2 words").tag(2)
                Text("3 words").tag(3)
            }

            Picker("Preview trail", selection: $previewTrailLength) {
                ForEach(0...6, id: \.self) { count in
                    Text(count == 0 ? "Off (classic single word)" : "\(count) words").tag(count)
                }
            }

            Picker("ORP color", selection: $orpColorHex) {
                Text("System red").tag("#FF3B30")
                Text("Orange").tag("#FF9500")
                Text("Yellow").tag("#FFCC00")
                Text("Green").tag("#34C759")
                Text("Blue").tag("#0A84FF")
                Text("None").tag("")
            }

            Toggle("ORP bold (color-blind aid)", isOn: $orpBold)
            Toggle("ORP underline (color-blind aid)", isOn: $orpUnderline)

            Toggle("Smart Pacing", isOn: $smartPacing)
            Button("Advanced pacing…") { showsAdvancedPacing = true }
                .accessibilityHint("Adjust every pacing multiplier") // [a11y #36]
                .disabled(!smartPacing)
            Toggle("Ramp-in", isOn: $rampIn)
            Toggle("Pause at chapter end", isOn: $pauseAtChapterEnd)

            VStack(alignment: .leading) {
                HStack {
                    Text("Title-card duration")
                    Spacer()
                    Text("\(titleCardDuration, specifier: "%.1f") s").foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine) // [a11y #36]
                Slider(value: $titleCardDuration, in: 0.4...3.0, step: 0.2)
                    .accessibilityLabel("Title-card duration") // [a11y #36]
                    .accessibilityValue("\(titleCardDuration, specifier: "%.1f") seconds")
                // [a11y #36] §12 Reduce Motion behavior, stated where it lands.
                Text("With Reduce Motion on (system Settings → Accessibility → Motion), the preview trail is static — no fading — and title cards shorten. Animations elsewhere are reduced too.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var readingSection: some View {
        Section("Reading") {
            Picker("Default mode", selection: $defaultReadingMode) {
                Text("RSVP").tag("rsvp")
                Text("Teleprompter").tag("teleprompter")
                Text("Full Page").tag("fullPage")
            }
            Picker("Full Page", selection: $paginationMode) {
                Text("Paginated").tag("paginated")
                Text("Continuous scroll").tag("scroll")
            }
            Toggle("Keep screen awake while playing", isOn: $keepScreenAwake)
            Toggle("Session recap", isOn: $sessionRecap)
            Toggle("Push-to-Read (hold Space)", isOn: $pushToRead)
                .accessibilityHint("Hold Space in the RSVP strip to read while held; release to pause")
            Text("With an external keyboard in the RSVP strip, holding Space advances while held and releasing pauses instantly. Off: Space toggles play/pause. On-screen controls keep tapping to toggle.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // §10 imported fonts (#30): copy + register a Files-picked font.
    private func handleFontImport(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            do {
                let tag = try ImportedFontStore.importFont(from: url)
                if !importedFontNames.contains(tag) { importedFontNames.append(tag) }
                importedFontNames.sort()
                dataAlertMessage = "Imported font “\(tag)” — it's now in the Page and Strip font pickers."
            } catch {
                dataAlertMessage = "That font couldn't be imported: \(error.localizedDescription)"
            }
            showsDataAlert = true
        case .failure:
            break // user cancelled the Files picker
        }
    }

    private func removeImportedFont(_ tag: String) {
        ImportedFontStore.removeFont(pickerTag: tag)
        importedFontNames.removeAll { $0 == tag }
        if pageFont == tag { pageFont = "New York" }
        if stripFont == tag { stripFont = "SF Pro" }
    }

    private var appearanceSection: some View {
        Section("Appearance") {
            Picker("Page font", selection: $pageFont) {
                Text("New York").tag("New York")
                Text("SF Pro").tag("SF Pro")
                Text("Charter").tag("Charter")
                Text("Georgia").tag("Georgia")
                Text("OpenDyslexic").tag("OpenDyslexic")
                if !importedFontNames.isEmpty {
                    Section("Imported") {
                        ForEach(importedFontNames, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                }
            }
            Picker("Strip font", selection: $stripFont) {
                Text("SF Pro").tag("SF Pro")
                Text("New York").tag("New York")
                Text("Monospaced").tag("Monospaced")
                Text("OpenDyslexic").tag("OpenDyslexic")
                if !importedFontNames.isEmpty {
                    Section("Imported") {
                        ForEach(importedFontNames, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                }
            }
            Button {
                showsFontImporter = true
            } label: {
                Label("Import font from Files…", systemImage: "textformat")
            }
            Text("Imports a .ttf or .otf into the app and adds it to both font pickers. OpenDyslexic is not bundled or downloaded — import your own copy to use it; until then that choice falls back to the system font.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(importedFontNames, id: \.self) { name in
                HStack {
                    Text(name)
                    Spacer()
                    Button(role: .destructive) { removeImportedFont(name) } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("Remove imported font \(name)")
                }
            }

            VStack(alignment: .leading) {
                HStack {
                    Text("Page font size")
                    Spacer()
                    Text("\(Int(pageFontSize)) pt").foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine) // [a11y #36]
                Slider(value: $pageFontSize, in: 12...28, step: 1)
                    .accessibilityLabel("Page font size") // [a11y #36]
                    .accessibilityValue("\(Int(pageFontSize)) points")
            }

            VStack(alignment: .leading) {
                HStack {
                    Text("Strip font size")
                    Spacer()
                    Text("\(Int(stripFontSize)) pt").foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine) // [a11y #36]
                Slider(value: $stripFontSize, in: 20...64, step: 1)
                    .accessibilityLabel("Strip font size") // [a11y #36]
                    .accessibilityValue("\(Int(stripFontSize)) points")
                // [a11y #36] §12 settings note: the RSVP word size is
                // user-set by design and exempt from Dynamic Type; all
                // chrome text follows Dynamic Type.
                Text("The RSVP word size is set here and does not follow Dynamic Type, by design. All other text in the app does.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Picker("Page theme", selection: $pageTheme) {
                Text("Paper").tag("paper")
                Text("Pure White").tag("pureWhite")
                Text("Sepia").tag("sepia")
                Text("Dim").tag("dim")
                Text("OLED Black").tag("oledBlack")
            }
            Picker("Strip theme", selection: $stripTheme) {
                Text("OLED Black").tag("oledBlack")
                Text("Paper").tag("paper")
                Text("Pure White").tag("pureWhite")
                Text("Sepia").tag("sepia")
                Text("Dim").tag("dim")
            }
            Toggle("Auto-switch with system dark mode", isOn: $autoSwitchDark)
        }
    }

    private var librarySection: some View {
        Section {
            Toggle("iCloud sync", isOn: $iCloudEnabled)
            Text("On = your library syncs via iCloud when available, with a safe local fallback. The choice is made when the app launches, so this applies on next launch; it needs a signed build with iCloud provisioned.")
                .font(.caption)
                .foregroundStyle(.secondary)
            // #102: the toggle is the requested gate; this is what launch
            // actually built, so a CloudKit fallback is visible.
            Text(EffectiveSyncState.settingsCaption(for: EffectiveSyncState.current()))
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading) {
                HStack {
                    Text("Auto-mark Finished at")
                    Spacer()
                    Text("\(Int(finishedThreshold * 100))%").foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine) // [a11y #36]
                Slider(value: $finishedThreshold, in: 0.9...1.0, step: 0.01)
                    .accessibilityLabel("Auto-mark Finished at") // [a11y #36]
                    .accessibilityValue("\(Int(finishedThreshold * 100)) percent")
            }

            Picker("Duplicate imports", selection: $duplicateBehavior) {
                Text("Ask").tag("ask")
                Text("Replace").tag("replace")
            }
        } header: {
            Text("Library")
        }
    }

    private var dataSection: some View {
        Section("Data") {
            LabeledContent("Storage used", value: storageUsedText)
            Button {
                rebuildCaches()
            } label: {
                if isRebuildingCaches {
                    ProgressView().padding(.trailing, 6)
                    Text("Rebuilding caches…")
                } else {
                    Text("Rebuild token caches")
                }
            }
            .disabled(isRebuildingCaches || books.allSatisfy { $0.sourceFileName == nil })
            ShareLink(item: highlightsMarkdown) {
                Label("Export highlights (all books)…", systemImage: "square.and.arrow.up")
            }
            .disabled(highlightCount == 0)
            ShareLink(item: backupJSON) {
                Label("Back up library (JSON)…", systemImage: "externaldrive.badge.icloud")
            }
            .disabled(books.isEmpty)
            Text("Backup JSON carries titles, positions and highlights; original EPUB/PDF files stay in app storage (see Storage used above).")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Delete all data", role: .destructive) {
                showsDeleteConfirm = true
            }
            // [stats #32] Reading stats page entry point (SPEC §8).
            NavigationLink("Reading Stats") { ReadingStatsView() }
            .disabled(books.isEmpty)
        }
        .confirmationDialog(
            "Delete everything?",
            isPresented: $showsDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete all books and files", role: .destructive) { deleteAllData() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes all \(books.count) books with their highlights and positions, plus the stored book files on this device. This cannot be undone.")
        }
    }
}

/// Advanced Pacing sheet (SPEC §4.3, §11; #23): every multiplier in
/// `PacingConfig` is individually adjustable, with Smart Pacing + ramp-in
/// toggles and a Reset to the exact spec defaults. The global instance
/// below binds the `pacing.*` @AppStorage keys (via `PacingSettings`) and
/// mirrors each save to the synced `GlobalSettings` record; edits reach
/// `SessionPacer` on the next frame computation in ReaderView — live, no
/// restart (§11).
struct AdvancedPacingView: View {
    @Environment(\.modelContext) private var modelContext

    /// #117: edits land in this local draft first; persisting (all
    /// UserDefaults keys + the SwiftData/CloudKit mirror) is debounced
    /// and flushed on disappear, instead of fetching/saving the synced
    /// record on every slider tick. The sheet is recreated on each
    /// presentation, so the draft seeds fresh from the stored config.
    @State private var draft: PacingConfig = PacingSettings.globalConfig()
    @State private var lastPersisted: PacingConfig = PacingSettings.globalConfig()
    @State private var persistBox = PacingPersistBox()

    private final class PacingPersistBox {
        var task: Task<Void, Never>?
        func cancel() { task?.cancel(); task = nil }
    }

    var body: some View {
        PacingEditorView(config: $draft)
            .onChange(of: draft) { _, newValue in
                schedulePersist(newValue)
            }
            .onDisappear {
                persistBox.cancel()
                flushPersist()
            }
    }

    /// Debounced persist: each tick cancels the previous timer, so only
    /// the settled value writes defaults + mirrors to GlobalSettings.
    private func schedulePersist(_ config: PacingConfig) {
        persistBox.cancel()
        persistBox.task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            persist(config)
        }
    }

    private func flushPersist() {
        if draft != lastPersisted { persist(draft) }
    }

    private func persist(_ config: PacingConfig) {
        PacingSettings.saveGlobal(config)
        GlobalSettings.mirrorLiveSettings(in: modelContext)
        lastPersisted = config
    }
}

/// Shared §4.3 editor used by the global sheet above and by the per-book
/// sheet (#29, binding a book's JSON override). `onReset` defaults to
/// writing the spec defaults through the same binding.
struct PacingEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var config: PacingConfig
    var onReset: (() -> Void)?

    var body: some View {
        NavigationStack {
            Form {
                Section("Smart Pacing") {
                    Toggle("Smart Pacing", isOn: $config.smartPacing)
                    Toggle("Ramp-in (first 10 words)", isOn: $config.rampInEnabled)
                    Text("Smart Pacing off = metronome-constant speed; ramp-in still applies on its own toggle.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Multipliers") {
                    multiplierRow("Word length 9–12 chars", $config.length9To12Multiplier, specDefault: PacingConfig.defaultLength9To12Multiplier)
                    multiplierRow("Word length 13+ chars", $config.length13PlusMultiplier, specDefault: PacingConfig.defaultLength13PlusMultiplier)
                    multiplierRow("Comma", $config.commaMultiplier, specDefault: PacingConfig.defaultCommaMultiplier)
                    multiplierRow("Semicolon / colon", $config.semicolonColonMultiplier, specDefault: PacingConfig.defaultSemicolonColonMultiplier)
                    multiplierRow("End of sentence (. ! ?)", $config.sentenceEndMultiplier, specDefault: PacingConfig.defaultSentenceEndMultiplier)
                    multiplierRow("End of paragraph", $config.paragraphEndMultiplier, specDefault: PacingConfig.defaultParagraphEndMultiplier)
                    multiplierRow("Number token", $config.numberMultiplier, specDefault: PacingConfig.defaultNumberMultiplier)
                    multiplierRow("All-caps / acronym (3+ caps)", $config.allCapsMultiplier, specDefault: PacingConfig.defaultAllCapsMultiplier)
                    multiplierRow("Paragraph's first word", $config.paragraphFirstMultiplier, specDefault: PacingConfig.defaultParagraphFirstMultiplier)
                    multiplierRow("URL / email token", $config.urlEmailMultiplier, specDefault: PacingConfig.defaultUrlEmailMultiplier)
                    blankBeatRow
                }
                .disabled(!config.smartPacing)

                Section {
                    Button("Reset pacing to defaults") {
                        if let onReset { onReset() } else { config = PacingConfig() }
                    }
                    Text("Defaults are the standard pacing table (blank beat 250 ms). Reset applies immediately, no restart.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Advanced Pacing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func multiplierRow(_ title: String, _ value: Binding<Double>, specDefault: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text("\(value.wrappedValue, specifier: "%.2f")×")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .accessibilityElement(children: .combine) // [a11y #36]
            Slider(value: value, in: 0...PacingSettings.maxMultiplier, step: 0.05)
                .accessibilityLabel(title) // [a11y #36]
                .accessibilityValue(String(format: "%.2f times, default %.1f times", value.wrappedValue, specDefault))
            Text("Default \(specDefault, specifier: "%.1f")×")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private var blankBeatRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Paragraph blank beat")
                Spacer()
                Text("\(Int(config.paragraphBlankBeatMs)) ms")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .accessibilityElement(children: .combine) // [a11y #36]
            Slider(value: $config.paragraphBlankBeatMs, in: 0...1000, step: 25)
                .accessibilityLabel("Paragraph blank beat") // [a11y #36]
                .accessibilityValue("\(Int(config.paragraphBlankBeatMs)) milliseconds")
            Text("Default 250 ms — brief blank pause after a paragraph-end word.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        SettingsView()
    }
    .modelContainer(PreviewSample.makeContainer())
}
#endif
