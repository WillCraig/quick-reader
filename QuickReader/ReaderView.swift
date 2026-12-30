import Combine
import EpubKit
import PdfIngestion
import RsvpEngine
import SwiftData
import SwiftUI
import UIKit
import WidgetKit // --- Resume Widget (#17) delimited import ---

// Reader (SPEC §3 segmented RSVP ⇄ Full Page ⇄ Teleprompter, one shared
// (chapter, token) position §4.2; §4.4 controls; §4.5 Peek; §4.6 session
// behavior; §5 Full Page; §6 Teleprompter). SwiftUI shell, UIKit strip core.

enum ReaderMode: String, CaseIterable, Identifiable {
    case rsvp, fullPage, teleprompter
    var id: String { rawValue }
    var label: String {
        switch self {
        case .rsvp: return "RSVP"
        case .fullPage: return "Full Page"
        case .teleprompter: return "Teleprompter"
        }
    }
    init(storageValue: String) {
        switch storageValue {
        case "fullPage": self = .fullPage
        case "teleprompter": self = .teleprompter
        default: self = .rsvp
        }
    }
}

/// Cached §4.3 pacing the reader uses for RSVP and Teleprompter (#113).
/// `refresh` re-reads the persisted global config and optional per-book
/// JSON so in-reader edits are not stuck until the book is reopened.
struct ReaderPacingCache: Equatable {
    private(set) var config: PacingConfig

    init(config: PacingConfig = PacingConfig()) {
        self.config = config
    }

    static func resolved(
        perBookJSON: String?,
        defaults: UserDefaults = .standard
    ) -> PacingConfig {
        PacingSettings.effectiveConfig(
            global: PacingSettings.globalConfig(defaults: defaults),
            perBookJSON: perBookJSON
        )
    }

    mutating func refresh(
        perBookJSON: String?,
        defaults: UserDefaults = .standard
    ) {
        config = Self.resolved(perBookJSON: perBookJSON, defaults: defaults)
    }
}

struct ReaderView: View {
    let book: Book

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion // [a11y #36] §12
    /// §2 window size from the app root — the shape/resize authority. When
    /// absent (previews/tests) the reader falls back to its own geometry.
    @Environment(\.qrWindowSize) private var qrWindowSize

    // Settings (§11) via @AppStorage, same keys as SettingsView.
    @AppStorage(SettingsKeys.defaultWPM) private var defaultWPM = SettingsDefaults.defaultWPM
    @AppStorage(SettingsKeys.chunkSize) private var chunkSizeSetting = SettingsDefaults.chunkSize
    @AppStorage(SettingsKeys.previewTrailLength) private var previewTrailLength = SettingsDefaults.previewTrailLength
    @AppStorage(SettingsKeys.orpColorHex) private var orpColorHex = SettingsDefaults.orpColorHex
    @AppStorage(SettingsKeys.orpBold) private var orpBold = SettingsDefaults.orpBold
    @AppStorage(SettingsKeys.orpUnderline) private var orpUnderline = SettingsDefaults.orpUnderline
    @AppStorage(SettingsKeys.smartPacing) private var smartPacing = SettingsDefaults.smartPacing
    @AppStorage(SettingsKeys.rampIn) private var rampIn = SettingsDefaults.rampIn
    @AppStorage(SettingsKeys.pauseAtChapterEnd) private var pauseAtChapterEnd = SettingsDefaults.pauseAtChapterEnd
    @AppStorage(SettingsKeys.titleCardDuration) private var titleCardDuration = SettingsDefaults.titleCardDuration
    @AppStorage(SettingsKeys.stripFontSize) private var stripFontSize = SettingsDefaults.stripFontSize
    @AppStorage(SettingsKeys.pageFontSize) private var pageFontSize = SettingsDefaults.pageFontSize
    @AppStorage(SettingsKeys.perBookSpeedMemory) private var perBookSpeedMemory = SettingsDefaults.perBookSpeedMemory
    @AppStorage(PushToReadSetting.key) private var pushToRead = PushToReadSetting.defaultEnabled
    @AppStorage(SettingsKeys.pageFont) private var pageFont = SettingsDefaults.pageFont
    @AppStorage(SettingsKeys.stripFont) private var stripFont = SettingsDefaults.stripFont
    @AppStorage(SettingsKeys.pageTheme) private var pageTheme = SettingsDefaults.pageTheme
    @AppStorage(SettingsKeys.stripTheme) private var stripTheme = SettingsDefaults.stripTheme
    @AppStorage(SettingsKeys.autoSwitchDark) private var autoSwitchDark = SettingsDefaults.autoSwitchDark
    @AppStorage(SettingsKeys.keepScreenAwake) private var keepScreenAwake = SettingsDefaults.keepScreenAwake
    @AppStorage(SettingsKeys.sessionRecap) private var sessionRecap = SettingsDefaults.sessionRecap
    @AppStorage(SettingsKeys.finishedThreshold) private var finishedThreshold = SettingsDefaults.finishedThreshold
    @AppStorage(SettingsKeys.paginationMode) private var paginationMode = SettingsDefaults.paginationMode
    @AppStorage(SettingsKeys.lastReaderMode) private var lastReaderMode = SettingsDefaults.lastReaderMode
    @AppStorage(SettingsKeys.lastBookID) private var lastBookID = SettingsDefaults.lastBookID
    @AppStorage(SettingsKeys.returnedToLibrary) private var returnedToLibrary = SettingsDefaults.returnedToLibrary

    @State private var chapters: [[Token]] = []
    @State private var chapterTitles: [String] = []
    @State private var footnotes: [FootnoteRef] = []
    @State private var tableRefs: [TokenCacheFile.TableMarker] = []
    // §5 Full Page assets (issues #19/#21; additive wiring only).
    @State private var imagePlacements: [TokenCacheFile.ImagePlacementData] = []
    @State private var verseBlocks: [TokenCacheFile.VerseBlockData] = []
    @State private var showsVerseChoice = false
    @State private var loaded = false
    @State private var loadError: String?

    @State private var position: BookPosition
    /// Path B scanned-PDF page (#237). Restored on open; page turns persist it.
    @State private var pdfPageIndex = 0
    @State private var mode: ReaderMode
    @State private var isPlaying = false
    @State private var pushToReadController = PushToReadController()
    @State private var pacer = SessionPacer(wpm: 450)
    @State private var frameDuration: Double = 60.0 / 450
    /// §4.3 2026-12 revision: blank (word-hidden) tail of the current RSVP
    /// frame — the rendered portion of the sentence/paragraph beat. Always
    /// `frameDuration − dwell`.
    @State private var frameBlankTail: Double = 0
    @State private var showsTitleCard = false
    // #20 remainder (§5): chapter-end table card awaiting its dwell+advance.
    @State private var pendingEndTableCard: TokenCacheFile.TableMarker?
    @State private var showsPeek = false
    @State private var showsControls = true
    @State private var speedFlash: String?
    @State private var highlightToken: Int?
    @State private var teleSession = TeleprompterSessionState()
    @State private var firstVisibleToken: Int = 0
    @State private var searchResults: [BookPosition] = []
    /// #121: debounce Full Page queries, search off the main actor, and
    /// drop stale in-flight results when the query changes.
    @State private var fullPageSearch = DebouncedSearchScheduler<FullPageSearchSnapshot>()
    // #24: search-in-book sheet + lazily loaded persisted index (nil until first search).
    @State private var showsSearchInBook = false
    @State private var showsContents = false
    @State private var showsSpeedSlider = false
    @State private var showsBookSettings = false
    /// Prefix word offsets per chapter (progress line + time-left math
    /// without re-summing the chapter list on every frame).
    @State private var chapterStartOffsets: [Int] = []
    @State private var totalWordCount = 0
    @State private var searchIndex: FullTextIndex?
    // Session counters live in a reference box, NOT @State: mutating
    // them on every word advance used to invalidate the entire
    // ReaderView body (top bar, mode pane, controls) at playback rate.
    // They are only read at save/pause/recap boundaries. RSVP and
    // Teleprompter share this box (#114).
    @State private var counters = ReaderSessionCounters()
    private var playingSeconds: Double { counters.playingSeconds }
    /// Teleprompter owns its own play/pause; this mirrors it so pause
    /// flushes stats and the 5 s save runs during teleprompter playback (#114).
    @State private var teleprompterPlaying = false
    /// #117: pending debounced persists for the speed slider/stepper and
    /// pinch font-size ticks. Held in a reference box (like the session
    /// counters) so scheduling a save never invalidates the view body.
    private final class DebouncedSaveBox {
        var task: Task<Void, Never>?
        func cancel() { task?.cancel(); task = nil }
    }
    @State private var wpmSaveBox = DebouncedSaveBox()
    @State private var stripFontSaveBox = DebouncedSaveBox()
    /// §9 crash-safe local position file, batched writes (§4.6). Owned here
    /// so the pause path flushes it and `advanceFrame` schedules periodic
    /// writes through the same writer.
    @State private var positionFileWriter = BatchedPositionWriter(store: PositionFileStore())
    // --- Resume Widget (#17) delimited: one-shot exact position from a
    // widget tap, consumed by the first apply(cache:) below. ---
    @State private var resumePositionOverride: BookPosition?
    // --- End Resume Widget (#17) delimited block ---
    private var wordsThisSession: Int { counters.words }
    // [stats #32] Reading-stats recorder (SPEC §8/§9): turns the two counters
    // above into ReadingSession records at pause/background/disappear ends.
    @State private var statsRecorder = StatsRecorder()
    @State private var isMakingReadable = false
    @State private var wasPlayingBeforeResize = false
    @State private var resizeSettleCounter = 0
    @State private var lastPinchScale: CGFloat = 1
    @State private var showsRecap = false

    // --- Resume Widget (#17) delimited init parameters: a widget tap
    // (quickreader://resume) passes the exact linked position/mode;
    // every existing caller keeps the book-position/last-mode default. ---
    init(book: Book, resumePosition: BookPosition? = nil, resumeModeRaw: String? = nil) {
        self.book = book
        _resumePositionOverride = State(initialValue: resumePosition)
        // --- End Resume Widget (#17) delimited block ---
        _position = State(initialValue: resumePosition ?? book.bookPosition)
        _pdfPageIndex = State(initialValue: PdfPagePositionPolicy.clamped(
            pageIndex: book.position?.pdfPageIndex ?? PdfPagePositionPolicy.defaultPageIndex,
            pageCount: book.pdfPageCount
        ))
        // §11 default mode applies until a "last mode" exists; after any
        // session the §3 resume rule (last mode) takes precedence — once.
        let storedMode = UserDefaults.standard.string(forKey: SettingsKeys.lastReaderMode)
            ?? UserDefaults.standard.string(forKey: SettingsKeys.defaultReadingMode)
            ?? SettingsDefaults.defaultReadingMode
        // [a11y #36] §12: RTL books open in Full Page (RSVP RTL is v2);
        // --- Resume Widget (#17): linked mode beats stored (non-RTL). ---
        let linkedMode = resumeModeRaw.map { ReaderMode(storageValue: $0) }
        let initialMode = BookLanguagePolicy.isRTLLanguage(book.language)
            ? ReaderMode.fullPage : (linkedMode ?? ReaderMode(storageValue: storedMode))
        _mode = State(initialValue: initialMode)
        // --- End Resume Widget (#17) delimited block ---
    }

    // MARK: Derived

    // Effective settings (§29): BookSettings override wins, nil → global
    // @AppStorage. Recomputed on access, so per-book edits apply live.
    private var chunkSize: Int {
        Chunker.normalizedChunkSize(SettingsResolver.resolve(book.settings?.chunkSize, chunkSizeSetting))
    }
    private var effectiveTrailLength: Int {
        SettingsResolver.resolve(book.settings?.previewTrailLength, previewTrailLength)
    }
    private var effectivePageFontSize: Double {
        SettingsResolver.resolve(book.settings?.pageFontSize, pageFontSize)
    }
    private var effectiveStripFontSize: Double {
        SettingsResolver.resolve(book.settings?.stripFontSize, stripFontSize)
    }
    private var effectivePageTheme: String {
        ThemePalette.effectiveTheme(
            SettingsResolver.resolve(book.settings?.pageThemeRaw, pageTheme),
            autoSwitchDark: autoSwitchDark, systemDark: colorScheme == .dark
        )
    }
    private var effectiveStripTheme: String {
        ThemePalette.effectiveTheme(
            SettingsResolver.resolve(book.settings?.stripThemeRaw, stripTheme),
            autoSwitchDark: autoSwitchDark, systemDark: colorScheme == .dark
        )
    }
    /// Opening speed for this book (§11 memory toggle honored both ways).
    private var effectiveInitialWPM: Int {
        SettingsResolver.speed(
            memoryEnabled: perBookSpeedMemory,
            overrideWPM: book.settings?.overrideWPM,
            globalWPM: defaultWPM
        )
    }
    /// Effective §4.3 config (§23/#29): the book's pacing override JSON
    /// when set, else the persisted global config (`PacingSettings`).
    /// Cached in state so playback does not re-read 15 UserDefaults keys
    /// and JSON-decode the per-book override on every access. Refresh
    /// after load, toggle changes, in-reader per-book edits, Advanced
    /// Pacing saves, and scene activation so RSVP and Teleprompter pick
    /// up new values without reopening the book (#113, §11).
    @State private var cachedPacingConfig = PacingConfig()
    private var pacingConfig: PacingConfig { cachedPacingConfig }

    private func refreshPacingConfig() {
        cachedPacingConfig = ReaderPacingCache.resolved(
            perBookJSON: book.settings?.pacingConfigJSON
        )
    }

    /// Re-read persisted pacing and retime the current RSVP frame when
    /// the effective config actually changed. Teleprompter receives the
    /// updated `pacingConfig` on the next body pass.
    private func applyLivePacingRefresh() {
        let next = ReaderPacingCache.resolved(
            perBookJSON: book.settings?.pacingConfigJSON
        )
        guard next != cachedPacingConfig else { return }
        cachedPacingConfig = next
        setFrameTiming(at: position)
    }

    // §5/issue #21: one-time explain-and-remember verse choice, per book.
    private var verseChoiceKey: String { "verseStepChoice-\(book.id.uuidString)" }
    private var verseChoiceStored: String? { UserDefaults.standard.string(forKey: verseChoiceKey) }
    private var verseStepEnabled: Bool { verseChoiceStored == "line" }
    private func storeVerseChoice(_ value: String) {
        UserDefaults.standard.set(value, forKey: verseChoiceKey)
    }
    private var currentChapterTokens: [Token] {
        chapters.indices.contains(position.chapterIndex) ? chapters[position.chapterIndex] : []
    }
    private var currentChunkTokens: [Token] {
        let ch = currentChapterTokens
        guard ch.indices.contains(position.tokenIndex) else { return [] }
        let end = min(ch.count, position.tokenIndex + chunkSize)
        return Array(ch[position.tokenIndex..<end])
    }
    private var currentText: String {
        currentChunkTokens.map(\.text).joined(separator: " ")
    }
    private var peekModel: SentencePeekModel? {
        SentencePeekModel.peek(in: currentChapterTokens, around: position.tokenIndex)
    }
    // #20 remainder (§5): table insertion at the current token, else the
    // chapter-end table whose dwell is pending (see `advanceFrame`).
    private var currentTableMarker: TokenCacheFile.TableMarker? {
        pendingEndTableCard ?? RsvpTableCardPolicy.marker(at: position, in: tableRefs)
    }
    private var stripStyle: RsvpStripStyle {
        let palette = ThemePalette.palette(for: effectiveStripTheme)
        return RsvpStripStyle(
            fontSize: CGFloat(effectiveStripFontSize), fontName: stripFont,
            orpColorHex: orpColorHex, orpBold: orpBold, orpUnderline: orpUnderline,
            trailLength: effectiveTrailLength, textColorHex: palette.textHex,
            backgroundHex: palette.backgroundHex
        )
    }

    /// Whole-book progress for the top progress line (§8-style stats
    /// without a library round-trip).
    private var bookProgress: Double {
        guard totalWordCount > 0, chapterStartOffsets.indices.contains(position.chapterIndex) else { return 0 }
        return Double(chapterStartOffsets[position.chapterIndex] + position.tokenIndex) / Double(totalWordCount)
    }

    private func cursorAt(_ pos: BookPosition) -> RsvpCursor {
        RsvpCursor(chapters: chapters, position: pos, chunkSize: chunkSize)
    }

    /// Trail context for the strip: previous/next word texts plus, for each
    /// next word, whether it begins a new sentence or paragraph (the trail
    /// renders a wider gap there — a quiet parse cue, §4.1).
    private struct TrailContext {
        var prev: [String] = []
        var next: [String] = []
        var nextSentenceStarts: [Bool] = []
    }

    private func tokensAroundCurrent() -> TrailContext {
        var cursor = cursorAt(position)
        var result = TrailContext()
        var back = cursor
        for _ in 0..<2 {
            if back.retreat(), let t = back.currentToken { result.prev.append(t.text) }
        }
        var fwd = cursor
        var previous = cursor.currentToken
        for _ in 0..<6 {
            if fwd.advance(), let t = fwd.currentToken {
                result.next.append(t.text)
                let startsSentence = t.isParagraphStart
                    || previous?.punctuationClass == .sentenceEnd
                    || previous?.punctuationClass == .paragraphEnd
                result.nextSentenceStarts.append(startsSentence)
                previous = t
            }
        }
        return result
    }

    // MARK: Body

    var body: some View {
        GeometryReader { resizeProxy in
            // §2: window shape and §4.6 resize detection use the app-root
            // window size when available. The reader's own GeometryReader is
            // a fallback only: its size includes the reader's own toolbar
            // collapsing (chrome auto-hide), which must never trip the §4.6
            // resize auto-pause (the every-~3s pause/resume loop).
            readerRoot(size: qrWindowSize ?? resizeProxy.size)
        }
    }

    /// Strip-shape layout, navigation, and the progress line. Split from
    /// `body` so the compiler type-checks each piece on its own.
    private func readerRoot(size: CGSize) -> some View {
        // Strip shape (§2): a ~90-260pt tall window gets NO nav bar and
        // a transport-only capsule — the word is the whole interface.
        // Everywhere else the system nav bar (Library / chapter /
        // Contents / Search) and Full Page's own bottom toolbar appear
        // only when chrome is showing; during playback both collapse
        // away entirely (conditional toolbar = no bar, no reserved
        // height), which also gives Full Page a NavigationStack to
        // render its toolbar in on every presentation path.
        ZStack(alignment: .top) {
            NavigationStack {
                readerPresented(size: size)
            }
            readingProgressBar
        }
    }

    private func readerIsStripShape(for size: CGSize) -> Bool {
        size.height < StripLayout.maxHeight
    }

    private func chromeVisible(isStripShape: Bool) -> Bool {
        !isStripShape && (mode == .fullPage || showsControls || !isPlaying)
    }

    private var chromeTextColor: Color {
        mode == .fullPage
            ? Color(uiColor: uiColor(hex: ThemePalette.palette(for: effectivePageTheme).textHex, fallback: .label))
            : Color(uiColor: uiColor(hex: ThemePalette.palette(for: effectiveStripTheme).textHex, fallback: .white))
    }

    private var currentChapterTitle: String {
        chapterTitles.indices.contains(position.chapterIndex)
            ? chapterTitles[position.chapterIndex]
            : "Chapter \(position.chapterIndex + 1)"
    }

    /// Load error / PDF page pane / spinner / mode pane. Split from the
    /// modifier chain so the compiler type-checks each piece on its own.
    @ViewBuilder
    private func readerColumn(isStripShape: Bool) -> some View {
        VStack(spacing: 0) {
            if PdfPageModeLoadErrorPolicy.showsFullScreenError(
                loadError: loadError,
                chaptersEmpty: chapters.isEmpty,
                isPdfPageMode: book.isPdfPageMode
            ), let loadError {
                ContentUnavailableView {
                    Label("Couldn't open this book", systemImage: "book.closed")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Back to Library") { dismiss() }
                }
                .frame(maxHeight: .infinity)
            } else if book.isPdfPageMode {
                pdfPageModePane
            } else if !loaded {
                ProgressView("Opening book…").frame(maxHeight: .infinity)
            } else {
                readerLoadedPane(isStripShape: isStripShape)
            }
        }
    }

    /// Path B pane waits until `loadBook` restores the saved page (#237).
    @ViewBuilder
    private var pdfPageModePane: some View {
        if loaded {
            PdfPagePane(
                book: book,
                pageIndex: $pdfPageIndex,
                isMakingReadable: $isMakingReadable,
                ocrError: PdfPageModeLoadErrorPolicy.paneMessage(
                    loadError: loadError,
                    isPdfPageMode: book.isPdfPageMode
                )
            ) {
                Task { await makeReadable() }
            }
            .frame(maxHeight: .infinity)
        } else {
            ProgressView("Opening book…").frame(maxHeight: .infinity)
        }
    }

    private func readerLoadedPane(isStripShape: Bool) -> some View {
        modePane
            .frame(maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if mode != .fullPage, showsControls || !isPlaying {
                    readerChrome(isStripShape: isStripShape)
                }
            }
            .overlay(alignment: .top) {
                if let speedFlash {
                    Text(speedFlash)
                        .font(.headline.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 10)
                        .transition(.opacity)
                }
            }
    }

    @ToolbarContentBuilder
    private func readerToolbar(isStripShape: Bool) -> some ToolbarContent {
        if chromeVisible(isStripShape: isStripShape) {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    savePosition(); returnedToLibrary = true; dismiss()
                } label: {
                    Label("Library", systemImage: "chevron.left")
                        .foregroundStyle(chromeTextColor)
                }
                .accessibilityHint("Back to your books") // [a11y #36]
            }
            ToolbarItem(placement: .principal) {
                Text(currentChapterTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(chromeTextColor)
                    .lineLimit(1)
            }
            if mode != .fullPage {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { showsContents = true } label: {
                        Label("Contents", systemImage: "list.bullet")
                            .foregroundStyle(chromeTextColor)
                    }
                    .accessibilityHint("Open the chapter list")
                    Button { showsSearchInBook = true } label: {
                        Label("Search", systemImage: "magnifyingglass")
                            .foregroundStyle(chromeTextColor)
                    }
                    .accessibilityHint("Search this book's text")
                }
            }
        }
    }

    private func readerChromeSurface(size: CGSize) -> some View {
        let isStripShape = readerIsStripShape(for: size)
        return readerColumn(isStripShape: isStripShape)
            .background(Color(uiColor: .systemBackground))
            .toolbar {
                readerToolbar(isStripShape: isStripShape)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbarBackgroundVisibility(
                chromeVisible(isStripShape: isStripShape) ? .visible : .hidden,
                for: .navigationBar
            )
    }

    private func readerResizeHandling(size: CGSize) -> some View {
        readerChromeSurface(size: size)
            // §2/§4.6: resize pauses playback; resume once the size settles.
            .onChange(of: size) { old, new in
                guard old != .zero, old != new else { return }
                if isPlaying { wasPlayingBeforeResize = true; isPlaying = false }
                resizeSettleCounter += 1
            }
            .task(id: resizeSettleCounter) {
                guard resizeSettleCounter > 0 else { return }
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                guard wasPlayingBeforeResize else { return }
                wasPlayingBeforeResize = false
                // #112: resume only the resize pause itself. A play/pause (or
                // peek) during the settle window clears the flag at its call
                // site, and !isPlaying keeps a user-started playback from
                // being double-started here.
                if !isPlaying, !showsPeek { isPlaying = true }
            }
    }

    private func readerSessionLifecycle(size: CGSize) -> some View {
        readerResizeHandling(size: size)
            .task { await loadBook() }
            .onDisappear {
                // [stats #32] Flush even mid-play (isPlaying may still be true here).
                // Pending debounced speed/font saves are moot: savePosition()
                // below saves the whole context, override values included.
                wpmSaveBox.cancel()
                stripFontSaveBox.cancel()
                fullPageSearch.cancel()
                pushToReadController.reset()
                _ = statsRecorder.flush(book: book, context: modelContext,
                                        currentWords: wordsThisSession, currentSeconds: playingSeconds,
                                        endPosition: position)
                savePosition()
                UIApplication.shared.isIdleTimerDisabled = false
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    pushToReadController.reset()
                    wasPlayingBeforeResize = false // #112: no auto-resume after backgrounding
                    if isPlaying { isPlaying = false }
                    // Teleprompter pauses itself on background; clear the mirror
                    // so this save flushes even if the child handler runs later.
                    teleprompterPlaying = false
                    savePosition()
                } else {
                    // Settings may have changed in another scene or via inbound
                    // sync while the reader was inactive (#113).
                    applyLivePacingRefresh()
                }
            }
            .onChange(of: pdfPageIndex) { _, _ in
                persistPdfPageIfNeeded()
            }
    }

    private func readerPlaybackObservers(size: CGSize) -> some View {
        readerSessionLifecycle(size: size)
            .onChange(of: isPlaying) { _, playing in
                if !playing { pushToReadController.reset() }
                UIApplication.shared.isIdleTimerDisabled = playing && keepScreenAwake
                if playing {
                    // [stats #32] Open a stats segment at the resume position.
                    statsRecorder.beginSegmentIfNeeded(position: position, at: Date())
                    scheduleControlsAutoHide()
                }
                else { showsControls = true; savePosition() }
            }
            .onChange(of: pushToRead) { _, _ in pushToReadController.reset() }
            // §11 live effect: pacing edits re-time the current frame immediately.
            .onChange(of: smartPacing) { _, _ in applyLivePacingRefresh() }
            .onChange(of: rampIn) { _, _ in applyLivePacingRefresh() }
            .onChange(of: book.settings?.pacingConfigJSON) { _, _ in applyLivePacingRefresh() }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
                applyLivePacingRefresh()
            }
    }

    private func readerModeObservers(size: CGSize) -> some View {
        readerPlaybackObservers(size: size)
            .onChange(of: mode) { old, new in
                if pushToReadController.isHolding {
                    pushToReadController.reset()
                    wasPlayingBeforeResize = false // #112
                    if isPlaying { isPlaying = false }
                }
                lastReaderMode = new.rawValue
                if new == .fullPage && old == .rsvp {
                    highlightToken = position.tokenIndex
                }
                if new == .rsvp && old == .fullPage {
                    // §5 sync: RSVP resumes at the Full Page visible word approx.
                    if firstVisibleToken != position.tokenIndex {
                        setPosition(BookPosition(chapterIndex: position.chapterIndex, tokenIndex: firstVisibleToken))
                    }
                }
                if new == .teleprompter {
                    if old == .fullPage {
                        // #246: Full Page's live token is not in `position`
                        // yet; commit it before Teleprompter starts there.
                        setPosition(ReaderPositionCommitPolicy.positionToSave(
                            position: position,
                            mode: .fullPage,
                            fullPageVisibleToken: firstVisibleToken
                        ), fromTeleprompter: true)
                    }
                    // #247: fresh Teleprompter identity at the committed
                    // token (including a chapter change into Teleprompter).
                    teleSession.open(at: position)
                    // RSVP isPlaying must not stay true under Teleprompter:
                    // savePosition only flushes stats when playback is paused.
                    if isPlaying { isPlaying = false }
                }
                if old == .teleprompter { teleprompterPlaying = false }
            }
            .onChange(of: showsPeek) { _, peek in
                if peek { wasPlayingBeforeResize = false; isPlaying = false } // #112
            }
            .onChange(of: position) { _, newPosition in
                // §5/#21: first entry into a verse/code block asks once per
                // book how RSVP should step through preserved lines.
                guard verseChoiceStored == nil, !verseBlocks.isEmpty,
                      VerseLineStepper.verseBlock(containing: newPosition.tokenIndex, chapterIndex: newPosition.chapterIndex, in: verseBlocks) != nil
                else { return }
                wasPlayingBeforeResize = false; isPlaying = false // #112
                showsVerseChoice = true
            }
            .alert("Poetry or code detected", isPresented: $showsVerseChoice) {
                Button("Step line by line") { storeVerseChoice("line") }
                Button("Read as words") { storeVerseChoice("words") }
            } message: {
                Text("This book has verse or code with preserved line breaks. RSVP can step one line at a time instead of reflowing it into prose words. Your choice is remembered for this book.")
            }
    }

    private func readerKeyboard(size: CGSize) -> some View {
        readerModeObservers(size: size)
            .focusable()
            .onKeyPress(phases: [.down, .repeat, .up]) { press in handleKey(press) }
    }

    /// §4.6 batched saves every 5s while playing. Isolated so the save
    /// loop is not type-checked as part of the rest of the reader tree.
    private func readerSaveLoop(size: CGSize) -> some View {
        readerKeyboard(size: size)
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    if isPlaying || teleprompterPlaying { savePosition() }
                }
            }
    }

    private func readerPresentations(size: CGSize) -> some View {
        readerSaveLoop(size: size)
            .alert("Session recap", isPresented: $showsRecap) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(recapText)
            }
            .sheet(isPresented: compactPeekBinding) {
                if let peekModel {
                    NavigationStack {
                        SentencePeekView(model: peekModel, chapterIndex: position.chapterIndex) { pos in
                            setPosition(pos); showsPeek = false
                        } onResume: { showsPeek = false }
                        .navigationTitle("Sentence Peek")
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Resume") { showsPeek = false } } }
                    }
                    .presentationDetents([.medium, .large])
                }
            }
            // #24 hook: search-in-book sheet over the persisted index. A tap
            // sets the shared §4.2 position, so it jumps in RSVP and Full
            // Page alike; highlighting applies when Full Page is showing.
            .sheet(isPresented: $showsSearchInBook) {
                SearchInBookView(
                    chapterTitles: chapterTitles,
                    tokenCacheFileName: book.tokenCacheFileName,
                    isPdfPageMode: book.isPdfPageMode,
                    preloadedChapters: chapters.isEmpty ? nil : chapters
                ) { pos in
                    wasPlayingBeforeResize = false; isPlaying = false // #112
                    setPosition(pos)
                    highlightToken = pos.tokenIndex
                }
            }
            .sheet(isPresented: $showsContents) {
                ReaderContentsView(
                    chapterTitles: chapterTitles.isEmpty ? chapters.indices.map { "Chapter \($0 + 1)" } : chapterTitles,
                    chapterWordCounts: chapters.map(\.count),
                    currentChapter: position.chapterIndex,
                    currentToken: position.tokenIndex,
                    wpm: pacer.wpm,
                    onSelectChapter: { index in
                        showsContents = false
                        setPosition(BookPosition(chapterIndex: index, tokenIndex: 0))
                    },
                    onShowBookSettings: {
                        showsContents = false
                        showsBookSettings = true
                    })
            }
            .sheet(isPresented: $showsBookSettings) {
                NavigationStack {
                    PerBookSettingsView(book: book)
                }
            }
            .onChange(of: showsBookSettings) { _, showing in
                if !showing { applyLivePacingRefresh() }
            }
    }

    private func readerPresented(size: CGSize) -> some View {
        readerPresentations(size: size)
    }

    private var compactPeekBinding: Binding<Bool> {
        Binding(
            get: { showsPeek && horizontalSizeClass != .regular },
            set: { if horizontalSizeClass != .regular { showsPeek = $0 } }
        )
    }

    @ViewBuilder
    private var modePane: some View {
        if chapters.isEmpty {
            ContentUnavailableView("No readable text yet", systemImage: "doc.text.magnifyingglass",
                                   description: Text("This book has no readable text yet. Re-import it, or use “Make readable” for scanned PDFs."))
        } else {
            switch mode {
            case .rsvp:
                ZStack(alignment: .bottom) {
                    rsvpStrip
                    if showsPeek, horizontalSizeClass == .regular, let peekModel {
                        SentencePeekView(model: peekModel, chapterIndex: position.chapterIndex) { pos in
                            setPosition(pos); showsPeek = false
                        } onResume: { showsPeek = false }
                        .frame(maxHeight: 320)
                        .background(Color(uiColor: .secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .padding()
                        .shadow(radius: 12)
                    }
                }
                // 2026-12 readability revision: the word zone's geometry is
                // identical whether the glass toolbar is showing or collapsed
                // (the bar draws *over* the black surface instead of pushing
                // the content down). The focal point never moves except on a
                // real window resize — the old layout hopped the word ~27 pt
                // every time chrome appeared or auto-hid.
                .ignoresSafeArea(edges: .top)
            case .fullPage:
                FullPageReaderView(
                    content: FullPageContent.build(chapterTokens: currentChapterTokens, footnotes: footnotes,
                                                   tableMarkers: tableRefs, chapterIndex: position.chapterIndex,
                                                   imagePlacements: imagePlacements, verseBlocks: verseBlocks),
                    chapterTitles: chapterTitles.isEmpty ? chapters.indices.map { "Chapter \($0 + 1)" } : chapterTitles,
                    chapterIndex: position.chapterIndex,
                    fontSize: CGFloat(effectivePageFontSize),
                    fontName: pageFont,
                    backgroundHex: ThemePalette.palette(for: effectivePageTheme).backgroundHex,
                    textColorHex: ThemePalette.palette(for: effectivePageTheme).textHex,
                    isPaginated: paginationMode == "paginated",
                    highlightToken: highlightToken,
                    initialToken: position.tokenIndex,
                    onPositionChange: { token in firstVisibleToken = token },
                    onJumpToRSVP: { token in
                        setPosition(BookPosition(chapterIndex: position.chapterIndex, tokenIndex: token))
                        pacer.restart(); wasPlayingBeforeResize = false; isPlaying = false; mode = .rsvp // #112
                    },
                    onSelectChapter: { idx in
                        setPosition(BookPosition(chapterIndex: idx, tokenIndex: 0))
                        highlightToken = 0
                    },
                    searchResults: searchResults,
                    onSearch: { query in
                        scheduleFullPageSearch(query, immediate: false)
                    },
                    onSearchSubmit: { query in
                        scheduleFullPageSearch(query, immediate: true)
                    },
                    onJumpToPosition: { pos in
                        setPosition(pos); highlightToken = pos.tokenIndex
                    }
                )
                .onAppear { firstVisibleToken = position.tokenIndex }
            case .teleprompter:
                TeleprompterView(
                    tokens: currentChapterTokens,
                    chapterIndex: position.chapterIndex,
                    startTokenIndex: teleSession.startToken,
                    wpm: pacer.wpm,
                    fontSize: CGFloat(effectivePageFontSize) + 4,
                    onPositionApprox: { pos in
                        // #247: ignore any in-flight report from a replaced
                        // view whose chapter is no longer the reader's.
                        guard pos.chapterIndex == position.chapterIndex else { return }
                        setPosition(pos, fromTeleprompter: true)
                    },
                    // #106: same effective config RSVP uses (advanced
                    // multipliers + per-book override), not toggle-only.
                    pacingConfig: pacingConfig,
                    // #107: stable book/cache id for the teleprompter's
                    // cheap rebuild signature (changes on rebuild/OCR).
                    signatureHint: "\(book.id.uuidString)|\(book.tokenCacheFileName ?? "")",
                    onPlaybackConsumed: { words, seconds in
                        counters.recordPlayback(words: words, seconds: seconds)
                        if PositionRestorePolicy.shouldSavePeriodic(
                            elapsedSinceLastSave: counters.playingSeconds - counters.playingSecondsAtLastPeriodicSave
                        ) {
                            counters.playingSecondsAtLastPeriodicSave = counters.playingSeconds
                            persistPositionToFile(position, flush: false)
                        }
                    },
                    onPlayingChange: { playing in
                        teleprompterPlaying = playing
                        UIApplication.shared.isIdleTimerDisabled = playing && keepScreenAwake
                        if playing {
                            statsRecorder.beginSegmentIfNeeded(position: position, at: Date())
                        } else {
                            savePosition()
                        }
                    }
                )
                .id("tele-\(position.chapterIndex)-\(teleSession.viewID)")
            }
        }
    }

    private var rsvpStrip: some View {
        let around = tokensAroundCurrent()
        return RsvpStripView(
            style: stripStyle,
            currentText: currentText,
            // §4.3 chunk mode: ORP anchors on the middle word of the chunk.
            currentORPIndex: chunkSize > 1 ? Chunk(tokens: currentChunkTokens).orpIndexInChunkText : -1,
            previousTexts: around.prev,
            nextTexts: around.next,
            nextSentenceGaps: around.nextSentenceStarts,
            chapterTitle: chapterTitles.indices.contains(position.chapterIndex) ? chapterTitles[position.chapterIndex] : "Chapter \(position.chapterIndex + 1)",
            isPlaying: isPlaying && !showsPeek,
            frameDurationSeconds: frameDuration,
            blankTailSeconds: frameBlankTail,
            titleCardDurationSeconds: titleCardDuration,
            reduceMotionEnabled: reduceMotion, // [a11y #36] §12
            showsTitleCard: showsTitleCard,
            // #20 remainder (§5): strip shows the tappable table card while
            // playback is at an insertion point; tap switches like double-tap.
            tableCardCaption: currentTableMarker.map { $0.caption ?? "" },
            tableCardID: currentTableMarker.map(RsvpTableCardPolicy.cardID(for:)) ?? "",
            onTableCardTap: { openTableCard() },
            onAdvance: { advanceFrame() },
            onTapPlayPause: { togglePlay() },
            onDoubleTap: {
                highlightToken = position.tokenIndex
                mode = .fullPage
            },
            onLongPressPeek: { showsPeek = true },
            onSpeedSwipe: { up in changeSpeed(by: up ? 10 : -10) },
            onEdgeTap: { left in
                move(byWords: left ? -10 : 10)
                showsControls = true
            },
            onPinchFont: { delta in
                let next = min(72, max(16, CGFloat(effectiveStripFontSize) * delta))
                setStripFontSize(next, persistDebounced: true)
            },
            onShowControls: {
                showsControls = true
                if isPlaying { scheduleControlsAutoHide() }
            },
            onPrepareAhead: {
                var fwd = cursorAt(position)
                var texts: [String] = []
                for _ in 0..<4 {
                    if fwd.advance(), let t = fwd.currentToken { texts.append(t.text) }
                }
                return texts
            }
        )
        .background(Color.black)
    }

    /// Bottom reader chrome (RSVP + Teleprompter): transport row on
    /// top, labeled reader actions below — the speed pill expands its
    /// slider inline instead of demanding a trip to Settings. Floating
    /// capsule, shown when paused (or briefly after a tap while
    /// playing); the strip window shape keeps transport only.
    /// Teleprompter owns its own play/pause (tap the text), so its row
    /// is chapter jumps + actions, no transport.
    private func readerChrome(isStripShape: Bool) -> some View {
        VStack(spacing: 8) {
            if showsSpeedSlider { speedSliderRow }
            if mode == .rsvp {
                transportRow
            } else if mode == .teleprompter {
                HStack(spacing: 26) { chapterJumpButtons }
            }
            if !isStripShape { actionsRow }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
    }

    private var transportRow: some View {
        HStack(spacing: 26) {
            Button { move(byWords: -10) } label: {
                Image(systemName: "gobackward.10").font(.system(size: 20, weight: .semibold))
            }
                .accessibilityLabel("Back 10 words")
                .accessibilityHint("Move back 10 words") // [a11y #36]
            Button { togglePlay() } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill").font(.title2)
            }
            .accessibilityLabel(isPlaying ? "Pause" : "Play")
            .accessibilityHint(isPlaying ? "Pause RSVP playback" : "Play RSVP at \(pacer.wpm) words per minute") // [a11y #36]
            Button { move(byWords: 10) } label: {
                Image(systemName: "goforward.10").font(.system(size: 20, weight: .semibold))
            }
                .accessibilityLabel("Forward 10 words")
                .accessibilityHint("Move forward 10 words") // [a11y #36]
            chapterJumpButtons
        }
    }

    private var chapterJumpButtons: some View {
        Group {
            Button { jumpChapter(by: -1) } label: {
                Image(systemName: "backward.end.fill").font(.system(size: 18, weight: .semibold))
            }
                .accessibilityLabel("Previous chapter")
                .accessibilityHint("Go to the start of the previous chapter") // [a11y #36]
            Button { jumpChapter(by: 1) } label: {
                Image(systemName: "forward.end.fill").font(.system(size: 18, weight: .semibold))
            }
                .accessibilityLabel("Next chapter")
                .accessibilityHint("Go to the start of the next chapter") // [a11y #36]
        }
    }

    private var actionsRow: some View {
        HStack(spacing: 4) {
            Button {
                if reduceMotion {
                    showsSpeedSlider.toggle()
                } else {
                    withAnimation(.easeInOut(duration: 0.2)) { showsSpeedSlider.toggle() }
                }
            } label: {
                pillLabel("\(pacer.wpm) wpm", systemImage: showsSpeedSlider ? "chevron.down" : "chevron.up")
            }
            .accessibilityLabel("Reading speed")
            .accessibilityValue("\(pacer.wpm) words per minute")
            .accessibilityHint("Show or hide the speed slider") // [a11y #36]

            if mode == .rsvp {
                Button { peekButtonTapped() } label: {
                    pillLabel("Sentence", systemImage: "text.magnifyingglass")
                }
                .accessibilityLabel("Peek sentence")
                .accessibilityHint("Show the current sentence; tap a word to move there") // [a11y #36]
            }

            if mode == .rsvp {
                Button { highlightToken = position.tokenIndex; mode = .fullPage } label: {
                    pillLabel("Page", systemImage: "doc.text")
                }
                .accessibilityLabel("Open Full Page at this word")
            } else if mode == .teleprompter {
                Button { mode = .rsvp } label: {
                    pillLabel("RSVP", systemImage: "play.rectangle")
                }
                .accessibilityLabel("Switch to RSVP")
            }

            Menu {
                Button { mode = .rsvp } label: {
                    Label("RSVP Strip", systemImage: mode == .rsvp ? "checkmark" : "play.rectangle")
                }
                Button { highlightToken = position.tokenIndex; mode = .fullPage } label: {
                    Label("Full Page", systemImage: mode == .fullPage ? "checkmark" : "doc.text")
                }
                Button { mode = .teleprompter } label: {
                    Label("Teleprompter", systemImage: mode == .teleprompter ? "checkmark" : "text.alignleft")
                }
            } label: {
                pillLabel("View", systemImage: "eye")
            }
            .accessibilityLabel("View mode")
            .accessibilityValue(mode.label)
        }
    }

    private func pillLabel(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
            Text(title)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .font(.footnote.weight(.semibold))
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Color.secondary.opacity(0.15), in: Capsule())
    }

    private var speedSliderRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "tortoise")
                .accessibilityHidden(true) // [a11y #36] decorative; the slider names the value
            Slider(value: Binding(
                get: { Double(pacer.wpm) },
                set: { setWpm(Int($0), flash: false, persistDebounced: true) }
            ), in: 100...1000, step: 10)
            .accessibilityLabel("Speed") // [a11y #36]
            .accessibilityValue("\(pacer.wpm) words per minute")
            .accessibilityHint("Reading speed in words per minute") // [a11y #36]
            Image(systemName: "hare")
                .accessibilityHidden(true) // [a11y #36]
            Text("\(pacer.wpm) wpm").font(.caption.weight(.semibold)).monospacedDigit()
                .frame(width: 72, alignment: .leading)
                .accessibilityHidden(true) // [a11y #36] slider value announces it
            // [a11y #36] Touch-only duplicate of the slider above;
            // hidden from VoiceOver so speed is one adjustable element.
            Stepper("", value: Binding(get: { pacer.wpm }, set: { setWpm($0, persistDebounced: true) }),
                    in: 100...1000, step: 10)
                .labelsHidden()
                .accessibilityHidden(true)
        }
    }

    /// Thin always-visible book-progress line at the very top edge.
    private var readingProgressBar: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.primary.opacity(0.08))
                Rectangle().fill(Color.accentColor)
                    .frame(width: proxy.size.width * bookProgress)
            }
        }
        .frame(height: 3)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Indexed search (#24 hook, SPEC §5/§7.1 step 6)

    /// Full Page search (#121): keep the ≥2 character minimum for typed
    /// queries, search immediately on submit, and run index load + lookup
    /// off the main actor. Short queries cancel in-flight work so a
    /// previous ≥2 result cannot land after the field shrinks.
    private func scheduleFullPageSearch(_ query: String, immediate: Bool) {
        guard immediate || query.count >= 2 else {
            fullPageSearch.cancel()
            return
        }
        let loadedIndex = searchIndex
        let fileName = book.tokenCacheFileName
        let chapterSnapshot = chapters
        fullPageSearch.schedule(query: query, immediate: immediate, perform: {
            let index = loadedIndex
                ?? BookImporter.loadSearchIndex(tokenCacheFileName: fileName)
                ?? FullTextIndex(tokenChapters: chapterSnapshot)
            return FullPageSearchSnapshot(index: index, results: index.search(query))
        }, apply: { snapshot in
            if searchIndex == nil {
                searchIndex = snapshot.index
            }
            searchResults = snapshot.results
        })
    }

    // MARK: - Loading

    private func loadBook() async {
        refreshPacingConfig()
        if loaded { return }
        // Opening a book is a reading session (§3 resume rule): until
        // the user explicitly goes back to Library, relaunch resumes
        // here. savePosition() must not touch this (see there).
        returnedToLibrary = false
        pacer = SessionPacer(wpm: effectiveInitialWPM, config: pacingConfig)
        if book.isPdfPageMode {
            pdfPageIndex = PdfPagePositionStore.restoredPageIndex(
                book: book,
                fileStore: positionFileWriter.store
            )
            loaded = true
            return
        }
        // Decode off the main actor: a novel-sized cache is megabytes
        // of JSON, and decoding it synchronously here froze the UI for
        // seconds on open (the spinner never even got to spin).
        if let fileName = book.tokenCacheFileName {
            let cache = await Task.detached(priority: .userInitiated) {
                TokenCacheStore.load(fileName: fileName)
            }.value
            if let cache, !cache.chapters.isEmpty {
                apply(cache: cache)
                loaded = true
                return
            }
        }
        // Regenerate from stored source (§9 caches are regenerable).
        // — delimited #33 edit (steering 2 item 7): a book that just
        // synced down may have its source present (possibly an iCloud
        // placeholder) while its cache never synced — rebuild and proceed
        // below. If the source itself isn't on this device yet, say so
        // plainly instead of the bare "no token stream".
        if book.sourceFileName != nil {
            guard TokenCacheStore.existingSourceURL(for: book) != nil else {
                loadError = "This book's file isn't on this device yet — it may still be syncing from iCloud."
                loaded = true
                return
            }
            do {
                // #96/#234: rebuild from source, copy page-mode / OCR flags
                // back onto the Book, save, then delete the superseded cache.
                let previousTokenCacheFileName = book.tokenCacheFileName
                let prepared = try await BookCacheRebuild.rebuildAndApply(book: book)
                BookImporter.scheduleSearchIndexPersist(for: prepared)
                if modelContext.saveOrLog("save rebuilt token cache"),
                   previousTokenCacheFileName != prepared.tokenCacheFileName {
                    BookImporter.removeTokenCacheFiles(
                        tokenCacheFileName: previousTokenCacheFileName)
                }
                if book.isPdfPageMode {
                    pdfPageIndex = PdfPagePositionStore.restoredPageIndex(
                        book: book,
                        fileStore: positionFileWriter.store
                    )
                    loaded = true
                    return
                }
                apply(cache: prepared.tokenCache())
                loaded = true
                return
            } catch {
                loadError = "This book's text cache is missing and couldn't be rebuilt from its file. \(error.localizedDescription)"
            }
        }
        if book.sourceFileName == nil {
            // #116: demo text is only for previews/tests. Production books
            // with no stored source file must show a real error so data
            // loss or a bad import is not hidden behind a fake chapter.
            switch ReaderMissingSourcePolicy.action(
                sourceFileName: book.sourceFileName,
                allowsDemoStream: ReaderMissingSourcePolicy.allowsDemoStream
            ) {
            case .synthesizeDemo:
                apply(cache: Self.demoCache(chapterCount: max(1, book.chapterCount)))
                loaded = true
                return
            case .reportMissingFile:
                loadError = ReaderMissingSourcePolicy.missingFileMessage
                loaded = true
                return
            }
        }
        loaded = true
    }

    private func apply(cache: TokenCacheFile) {
        searchIndex = nil // chapters changed: reload/rebuild lazily on next search (#24)
        chapters = cache.chapters
        chapterTitles = cache.chapterTitles
        var offsets: [Int] = []
        var runningTotal = 0
        for chapter in cache.chapters {
            offsets.append(runningTotal)
            runningTotal += chapter.count
        }
        chapterStartOffsets = offsets
        totalWordCount = runningTotal
        footnotes = cache.footnotes
        tableRefs = cache.tableRefs
        imagePlacements = cache.imagePlacements
        verseBlocks = cache.verseBlocks
        // §9 restore (book-open / launch path): when both the crash-safe
        // local file and the SwiftData store-of-record position exist,
        // resolve them through PositionConflictResolver via the pure
        // PositionRestorePolicy seam (candidates are validated/clamped
        // before the resolver sees them). SwiftData remains the store of
        // record; the file is the crash-safe mirror + conflict input. The
        // resolved position is not written back here — the next
        // savePosition() persists it to both stores, and re-resolving on a
        // later open is stable.
        let storedSnapshot = book.position.map {
            PositionSnapshot(
                position: $0.bookPosition,
                updatedAt: $0.updatedAt,
                lastSessionSeconds: $0.lastSessionSeconds
            )
        }
        let filePosition = positionFileWriter.store.load(bookID: book.id)
        if let restored = PositionRestorePolicy.resolvedPosition(
            stored: storedSnapshot,
            file: filePosition,
            chapterTokenCounts: cache.chapters.map(\.count)
        ) {
            position = restored
        }
        // --- Resume Widget (#17) delimited block: a widget tap's exact
        // position wins over the §9-resolved position, exactly once.
        // Consuming it here means a later apply() (OCR rebuild) cannot
        // resurrect it; normalization below still clamps it in-book. ---
        if let resumePositionOverride {
            position = resumePositionOverride
            self.resumePositionOverride = nil
        }
        // --- End Resume Widget (#17) delimited block ---
        let normalized = cursorAt(position).position
        position = normalized
        firstVisibleToken = normalized.tokenIndex
        teleSession.adoptRestoredToken(normalized.tokenIndex)
        pacer = SessionPacer(wpm: pacer.wpm == 0 ? effectiveInitialWPM : pacer.wpm, config: pacingConfig)
        setFrameTiming(at: normalized)
    }

    private static func demoCache(chapterCount: Int) -> TokenCacheFile {
        let paragraph = "The quick reader shows one word at a time at a fixed focal point. Preview words trail to the right while the red letter holds still. Long press opens Sentence Peek and double tap opens the full page. Position is shared exactly between every mode."
        var allChapters: [[Token]] = []
        var titles: [String] = []
        for chapter in 0..<chapterCount {
            titles.append("Chapter \(chapter + 1)")
            var tokens: [Token] = []
            let words = paragraph.split(separator: " ")
            for repeatIndex in 0..<3 {
                for (i, word) in words.enumerated() {
                    let isEnd = word.hasSuffix(".") || word.hasSuffix("!")
                    tokens.append(Token(
                        text: String(word),
                        chapterIndex: chapter,
                        tokenIndex: tokens.count,
                        characterOffset: tokens.count * 6,
                        isParagraphStart: i == 0 && repeatIndex == 0,
                        punctuationClass: isEnd ? .sentenceEnd : .none
                    ))
                }
            }
            allChapters.append(tokens)
        }
        return TokenCacheFile(chapters: allChapters, chapterTitles: titles)
    }

    private func makeReadable() async {
        guard let source = book.sourceFileName else { return }
        loadError = nil
        isMakingReadable = true
        defer { isMakingReadable = false }
        do {
            let prepared = try await BookImporter().makeReadable(sourceFileName: source)
            book.isPdfPageMode = false
            book.isOCR = true
            book.ingestionDescription = prepared.ingestionDescription
            // #96: capture the superseded cache before overwriting, then
            // delete it (+ its index) once the new record has saved.
            let previousTokenCacheFileName = book.tokenCacheFileName
            book.tokenCacheFileName = prepared.tokenCacheFileName
            book.syncChapterRecords(from: prepared)
            book.position = PositionRecord(chapterIndex: 0, tokenIndex: 0)
            if modelContext.saveOrLog("save OCR text"),
               previousTokenCacheFileName != prepared.tokenCacheFileName {
                BookImporter.removeTokenCacheFiles(
                    tokenCacheFileName: previousTokenCacheFileName)
            }
            BookImporter.scheduleSearchIndexPersist(for: prepared)
            apply(cache: prepared.tokenCache())
        } catch {
            loadError = "OCR couldn't finish. \(error.localizedDescription)"
        }
    }

    // MARK: - Playback / position

    private func computeDuration(at pos: BookPosition) -> Double {
        computeFrame(at: pos).total
    }

    /// Total + dwell timing for the frame at `pos` (§4.3 2026-12 revision:
    /// sentence/paragraph-end frames split into visible dwell + blank
    /// tail). Advances the session pacer by the frame's word count, like
    /// the old `computeDuration` did.
    private func computeFrame(at pos: BookPosition) -> (total: Double, dwell: Double) {
        guard chapters.indices.contains(pos.chapterIndex), !chapters[pos.chapterIndex].isEmpty else {
            return (60.0 / Double(max(1, pacer.wpm)), 60.0 / Double(max(1, pacer.wpm)))
        }
        var p = pacer
        p.config = pacingConfig
        p.wpm = pacer.wpm
        let frame: (total: Double, dwell: Double)
        if chunkSize > 1 {
            let chunkTokens = Array(chapters[pos.chapterIndex].dropFirst(pos.tokenIndex).prefix(chunkSize))
            frame = p.chunkFrame(for: Chunk(tokens: chunkTokens))
        } else if chapters[pos.chapterIndex].indices.contains(pos.tokenIndex) {
            frame = p.frame(for: chapters[pos.chapterIndex][pos.tokenIndex])
        } else {
            // Milliseconds, matching what `p.frame` returns (base word time).
            let fallback = 60_000.0 / Double(max(1, pacer.wpm))
            frame = (fallback, fallback)
        }
        pacer = p
        return (max(0.02, frame.total / 1000.0), max(0.0, min(frame.total / 1000.0, frame.dwell / 1000.0)))
    }

    /// Sets the current frame's total duration and blank tail together —
    /// every place that re-times the current frame must keep the two in
    /// lockstep (`blankTail = total − dwell`).
    private func setFrameTiming(at pos: BookPosition) {
        let frame = computeFrame(at: pos)
        frameDuration = frame.total
        frameBlankTail = max(0, frame.total - frame.dwell)
    }

    private func setPosition(_ newPosition: BookPosition, fromTeleprompter: Bool = false) {
        guard !chapters.isEmpty else { position = newPosition; return }
        // #20 remainder: any explicit move cancels a pending chapter-end
        // table dwell (`advanceFrame` clears it itself before setPosition).
        pendingEndTableCard = nil
        let normalized = cursorAt(newPosition).position
        let old = position
        position = normalized
        firstVisibleToken = normalized.tokenIndex
        if mode == .teleprompter && !fromTeleprompter {
            // #247: Contents/search/keyboard navigation restarts the
            // Teleprompter view at the new token instead of clamping the
            // previous view's token into the new chapter.
            teleSession.jumpExternally(to: normalized)
        }
        if normalized != old {
            let chapterChanged = normalized.chapterIndex != old.chapterIndex
            showsTitleCard = chapterChanged && normalized.tokenIndex == 0
            setFrameTiming(at: normalized)
        }
    }

    private func advanceFrame() {
        let usedDuration = frameDuration
        // #20 remainder (§5): a pending chapter-end table card has dwelled
        // (the strip gates onAdvance until its hold expires); consume it
        // and fall through to exactly one normal advance — the card never
        // moves position itself, so no word is double-skipped.
        let consumedEndTableCard = pendingEndTableCard != nil
        pendingEndTableCard = nil
        // §5/#21 line-step: inside a verse/code block with the per-book
        // "line" choice, one frame moves to the next line start (and
        // past the last line exits the block) instead of one word.
        if verseStepEnabled {
            if let next = VerseLineStepper.nextLineStart(after: position.tokenIndex, chapterIndex: position.chapterIndex, in: verseBlocks) {
                counters.recordPlayback(words: max(1, next - position.tokenIndex), seconds: usedDuration)
                setPosition(BookPosition(chapterIndex: position.chapterIndex, tokenIndex: next))
                return
            }
            if let block = VerseLineStepper.verseBlock(containing: position.tokenIndex, chapterIndex: position.chapterIndex, in: verseBlocks),
               let last = block.lines.last, last.end > position.tokenIndex {
                counters.recordPlayback(words: last.end - position.tokenIndex, seconds: usedDuration)
                setPosition(BookPosition(chapterIndex: position.chapterIndex, tokenIndex: last.end))
                return
            }
        }
        // #20 remainder (§5): last token of a chapter with a table inserted
        // at its end — dwell the card here instead of advancing; the next
        // advanceFrame (after the strip's hold) clears it above and moves on.
        if !consumedEndTableCard,
           let endMarker = RsvpTableCardPolicy.endOfChapterMarker(at: position, chapterTokenCount: currentChapterTokens.count, in: tableRefs) {
            pendingEndTableCard = endMarker
            return
        }
        var cursor = cursorAt(position)
        let oldChapter = position.chapterIndex
        let advanced = cursor.advanceByChunk()
        guard advanced != 0 else {
            isPlaying = false
            finishBook()
            return
        }
        // Actual tokens advanced (a partial chunk at chapter/book end moves
        // fewer than `chunkSize`); never credit words never shown.
        counters.recordPlayback(words: advanced, seconds: usedDuration)
        setPosition(cursor.position)
        // §4.6/§9 periodic save: schedule a batched crash-safe file write
        // every ~5 s of playback so a crash mid-playback loses at most the
        // current batch window, not the whole session.
        if PositionRestorePolicy.shouldSavePeriodic(
            elapsedSinceLastSave: counters.playingSeconds - counters.playingSecondsAtLastPeriodicSave
        ) {
            counters.playingSecondsAtLastPeriodicSave = counters.playingSeconds
            persistPositionToFile(position, flush: false)
        }
        if cursor.position.chapterIndex != oldChapter, pauseAtChapterEnd {
            isPlaying = false
        }
    }

    private func finishBook() {
        book.progressFraction = 1
        book.shelf = .finished
        savePosition()
        // §11 session recap toggle gates the end-of-book recap (§4.6).
        if sessionRecap { showsRecap = true }
    }

    private var recapText: String {
        let minutes = Int(playingSeconds / 60)
        let averageWPM = playingSeconds > 0
            ? Int(Double(wordsThisSession) / (playingSeconds / 60))
            : pacer.wpm
        return "\(wordsThisSession) words · \(minutes) min · avg \(averageWPM) wpm"
    }

    private func move(byWords words: Int) {
        var cursor = cursorAt(position)
        _ = cursor.advance(byWords: words)
        setPosition(cursor.position)
    }

    private func jumpChapter(by delta: Int) {
        var cursor = cursorAt(position)
        let moved = delta > 0 ? cursor.goToNextChapter() : cursor.goToPreviousChapter()
        if moved { setPosition(cursor.position) }
    }

    /// #20 remainder (§5): the strip's table card opens Full Page at the
    /// table via the same mode switch as double-tap (highlight + mode).
    /// Chapter-end markers highlight the chapter's last token (positions
    /// clamp there; the table block follows it in Full Page).
    private func openTableCard() {
        guard let marker = currentTableMarker else { return }
        pendingEndTableCard = nil
        let lastToken = max(0, currentChapterTokens.count - 1)
        highlightToken = min(max(marker.tokenIndex, 0), lastToken)
        mode = .fullPage
    }

    private func beginPlayback() {
        guard !isPlaying, !showsPeek, !chapters.isEmpty else { return }
        wasPlayingBeforeResize = false // #112: user play takes ownership; cancel pending resize resume
        pacer.resume()
        // Recompute current frame under the resume ramp (§4.3).
        setFrameTiming(at: position)
        showsTitleCard = position.tokenIndex == 0 && wordsThisSession == 0
        isPlaying = true
    }

    private func pausePlayback() {
        // #112: a user pause always cancels a pending resize auto-resume,
        // even when playback is already paused by the resize itself.
        wasPlayingBeforeResize = false
        guard isPlaying else { return }
        isPlaying = false
    }

    private func togglePlay() {
        if isPlaying { pausePlayback() } else { beginPlayback() }
    }

    private func peekButtonTapped() {
        isPlaying = false
        showsPeek = true
    }

    /// Applies a speed change. Discrete actions (swipe, keyboard) persist
    /// immediately; continuous ones (slider ticks, stepper presses — #117)
    /// only update in memory and debounce the SwiftData save, so a drag
    /// across the slider no longer saves (and mirrors to CloudKit) per tick.
    /// The pending value is also flushed by the next `savePosition()`
    /// (pause/background/disappear), which saves the whole context.
    private func setWpm(_ value: Int, flash: Bool = true, persistDebounced: Bool = false) {
        let snapped = Pacing.snappedWpm(value)
        pacer.wpm = snapped
        // §11 per-book speed memory: persist the chosen speed on this book
        // (and only then — the toggle off means global default always wins).
        if perBookSpeedMemory {
            ensureBookSettings().overrideWPM = snapped
            if persistDebounced {
                scheduleWpmSave()
            } else {
                _ = modelContext.saveOrLog("save reading speed")
            }
        }
        if flash { flashSpeed(snapped) }
    }

    /// #117: (re)arms the debounced speed save; each new tick cancels the
    /// previous timer, so only the settled value is written.
    private func scheduleWpmSave() {
        wpmSaveBox.cancel()
        wpmSaveBox.task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, perBookSpeedMemory else { return }
            ensureBookSettings().overrideWPM = pacer.wpm
            _ = modelContext.saveOrLog("save reading speed")
        }
    }

    /// The book's settings record, created on first write (§29).
    private func ensureBookSettings() -> BookSettings {
        if let existing = book.settings { return existing }
        let created = BookSettings()
        created.book = book
        book.settings = created
        modelContext.insert(created)
        return created
    }

    /// Pinch / ⌘± strip size (§4.4): writes the per-book override when one
    /// is in effect, otherwise the global strip size as before. Pinch is a
    /// continuous gesture, so its writes debounce like the speed slider
    /// (#117); ⌘± keyboard steps persist immediately.
    private func setStripFontSize(_ points: CGFloat, persistDebounced: Bool = false) {
        let value = Double(points.rounded())
        if book.settings?.stripFontSize != nil {
            ensureBookSettings().stripFontSize = value
            if persistDebounced {
                stripFontSaveBox.cancel()
                stripFontSaveBox.task = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                    _ = modelContext.saveOrLog("save strip font size")
                }
            } else {
                _ = modelContext.saveOrLog("save strip font size")
            }
        } else {
            stripFontSize = value
        }
    }

    private func changeSpeed(by delta: Int) {
        setWpm(pacer.wpm + delta)
    }

    private func flashSpeed(_ wpmValue: Int) {
        speedFlash = "\(wpmValue) wpm"
        Task {
            try? await Task.sleep(for: .milliseconds(800))
            if speedFlash == "\(wpmValue) wpm" { speedFlash = nil }
        }
    }

    private func scheduleControlsAutoHide() {
        showsControls = true
        Task {
            try? await Task.sleep(for: .milliseconds(2500))
            if isPlaying { showsControls = false }
        }
    }

    // MARK: - Persistence (§4.6, §9)

    private func persistPdfPageIfNeeded() {
        guard book.isPdfPageMode, loaded else { return }
        try? PdfPagePositionStore.save(
            book: book,
            pageIndex: pdfPageIndex,
            context: modelContext,
            fileStore: positionFileWriter.store,
            sessionSeconds: playingSeconds
        )
        lastBookID = book.id.uuidString
    }

    private func savePosition() {
        guard loaded || !chapters.isEmpty else { return }
        if book.isPdfPageMode {
            persistPdfPageIfNeeded()
        }
        // #246: Full Page keeps its live token in `firstVisibleToken`;
        // commit it for this save so leave/background records the page
        // the reader is actually on.
        let savedPosition = ReaderPositionCommitPolicy.positionToSave(
            position: position,
            mode: mode,
            fullPageVisibleToken: firstVisibleToken
        )
        let record = book.position ?? PositionRecord(chapterIndex: 0, tokenIndex: 0)
        if book.position == nil { book.position = record }
        record.chapterIndex = savedPosition.chapterIndex
        record.tokenIndex = savedPosition.tokenIndex
        if book.isPdfPageMode {
            record.pdfPageIndex = PdfPagePositionPolicy.clamped(
                pageIndex: pdfPageIndex,
                pageCount: book.pdfPageCount
            )
        }
        record.updatedAt = Date()
        record.lastSessionSeconds = playingSeconds
        book.lastReadAt = Date()
        if book.progressFraction < 1 {
            let total = chapters.reduce(0) { $0 + $1.count }
            if total > 0 {
                var read = savedPosition.tokenIndex
                for i in 0..<savedPosition.chapterIndex where chapters.indices.contains(i) { read += chapters[i].count }
                book.progressFraction = min(1, Double(read) / Double(total))
            }
            // §11 auto-mark Finished at the threshold (default ≥98%),
            // not only at the literal last word.
            book.shelf = (finishedThreshold > 0 && book.progressFraction >= finishedThreshold)
                ? .finished : .currentlyReading
        }
        // [stats #32] Record a ReadingSession at real session ends. The 5 s
        // batched save above only runs while playing, so the paused guard
        // keeps this to pause/background/finish boundaries; repeat calls
        // are no-ops (recorder baselines already advanced). Teleprompter
        // playback is tracked separately from RSVP `isPlaying` (#114).
        if !isPlaying && !teleprompterPlaying {
            _ = statsRecorder.flush(book: book, context: modelContext,
                                    currentWords: wordsThisSession, currentSeconds: playingSeconds,
                                    endPosition: savedPosition)
        }
        modelContext.saveOrLog("save reading position")
        // §9/§4.6: every save (pause, disappear, background, finish —
        // plus the periodic task above) also writes the crash-safe local
        // position file, flushed immediately so no batch window loses it.
        persistPositionToFile(savedPosition, flush: true)
        lastBookID = book.id.uuidString
        lastReaderMode = mode.rawValue
        // NOTE: returnedToLibrary is deliberately NOT reset here.
        // savePosition() also runs from onDisappear — resetting the
        // flag here meant "Library" (set true, then disappear saves)
        // flipped straight back to the reader: you could never leave.
        // The flag is cleared when a session opens (loadBook).
        // --- Resume Widget delimited block (#17, SPEC §4.6): publish the
        // small last-book snapshot to the App Group store the widget
        // reads. Best-effort (SwiftData + position file above remain
        // the truth); timeline reload only at pause/background ends —
        // periodic mid-playback saves update the snapshot silently. ---
        let widgetChapterTitle = chapterTitles.indices.contains(savedPosition.chapterIndex)
            ? chapterTitles[savedPosition.chapterIndex] : nil
        let widgetCurrentWord = chapters.indices.contains(savedPosition.chapterIndex)
            && chapters[savedPosition.chapterIndex].indices.contains(savedPosition.tokenIndex)
            ? chapters[savedPosition.chapterIndex][savedPosition.tokenIndex].text : nil
        _ = ResumeSnapshotStore.save(ResumeSnapshot(
            bookID: book.id,
            bookTitle: book.title,
            author: book.author,
            chapterIndex: savedPosition.chapterIndex,
            chapterTitle: widgetChapterTitle,
            tokenIndex: savedPosition.tokenIndex,
            currentWord: widgetCurrentWord,
            progressFraction: book.progressFraction,
            modeRaw: mode.rawValue
        ), to: ResumeSnapshotStore.sharedDefaults())
        if !isPlaying && !teleprompterPlaying { WidgetCenter.shared.reloadAllTimelines() }
        // --- End Resume Widget delimited block (#17) ---
    }

    /// Write the current position through the batched crash-safe file
    /// writer. `flush: true` on the pause/background path (SPEC §9 "on
    /// every pause"); `flush: false` for the periodic mid-playback path,
    /// where the writer's batch window coalesces the write.
    private func persistPositionToFile(_ persistedPosition: BookPosition, flush: Bool) {
        positionFileWriter.schedule(
            bookID: book.id,
            position: persistedPosition,
            sessionSeconds: playingSeconds,
            pdfPageIndex: book.isPdfPageMode
                ? PdfPagePositionPolicy.clamped(
                    pageIndex: pdfPageIndex,
                    pageCount: book.pdfPageCount
                )
                : nil
        )
        if flush { positionFileWriter.flush() }
    }

    // MARK: - Keyboard (§4.4)

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        if press.key == .space {
            let phase: PushToReadPhase
            if press.phase == .down { phase = .down }
            else if press.phase == .up { phase = .up }
            else { phase = .repeated }
            let action = pushToReadController.handle(
                phase,
                modeEnabled: pushToRead,
                activeInCurrentMode: mode == .rsvp && !showsPeek,
                isPlaying: isPlaying
            )
            switch action {
            case .startPlayback: beginPlayback()
            case .stopPlayback: pausePlayback()
            case .togglePlayback: togglePlay()
            case .none: break
            }
            return .handled
        }
        // Every other shortcut fires on press/auto-repeat only; key-up
        // events are consumed here so arrows/speed never double-step.
        guard press.phase != .up else { return .handled }
        if press.key == .escape {
            if showsPeek { showsPeek = false } else { showsControls = false }
            return .handled
        }
        if press.key == .return {
            highlightToken = position.tokenIndex
            mode = .fullPage
            return .handled
        }
        if press.key == KeyEquivalent("p"), !press.modifiers.contains(.command) {
            peekButtonTapped(); return .handled
        }
        if press.key == KeyEquivalent("+"), press.modifiers.contains(.command) {
            setStripFontSize(min(72, CGFloat(effectiveStripFontSize) + 2)); return .handled
        }
        if press.key == KeyEquivalent("-"), press.modifiers.contains(.command) {
            setStripFontSize(max(16, CGFloat(effectiveStripFontSize) - 2)); return .handled
        }
        switch press.key {
        case .upArrow:
            changeSpeed(by: press.modifiers.contains(.shift) ? 50 : 10); return .handled
        case .downArrow:
            changeSpeed(by: press.modifiers.contains(.shift) ? -50 : -10); return .handled
        case .leftArrow:
            if press.modifiers.contains(.option) { jumpChapter(by: -1) } else { move(byWords: -10) }
            return .handled
        case .rightArrow:
            if press.modifiers.contains(.option) { jumpChapter(by: 1) } else { move(byWords: 10) }
            return .handled
        default:
            return .ignored
        }
    }
}

// MARK: - PDF page-mode load/OCR error visibility (#111)

/// PDF page mode skips ReaderView's full-screen load-error view so the
/// scanned pages stay on screen. OCR failures still set `loadError`,
/// so the page pane must surface that message separately from the
/// page-render error (#110).
enum PdfPageModeLoadErrorPolicy {
    /// Message to show in the page pane while scanned pages stay usable.
    /// Nil when the book is not in page mode or there is no load/OCR error.
    static func paneMessage(loadError: String?, isPdfPageMode: Bool) -> String? {
        guard isPdfPageMode, let loadError, !loadError.isEmpty else { return nil }
        return loadError
    }

    /// Full-screen "Couldn't open this book" is only for non-page-mode books.
    static func showsFullScreenError(
        loadError: String?,
        chaptersEmpty: Bool,
        isPdfPageMode: Bool
    ) -> Bool {
        loadError != nil && chaptersEmpty && !isPdfPageMode
    }
}

// MARK: - PDF Path B pane (§7.2: page view + manual OCR)

struct PdfPagePane: View {
    let book: Book
    @Binding var pageIndex: Int
    @Binding var isMakingReadable: Bool
    /// ReaderView `loadError` from a failed Make readable / OCR pass (#111).
    /// Distinct from this pane's own page-render `loadError` (#110).
    var ocrError: String? = nil
    var onMakeReadable: () -> Void

    @State private var pageImage: UIImage?
    @State private var loadError: String?
    @State private var loadRequestID = 0
    @State private var retryCount = 0
    /// One opened PDF for sequential page display of this book (#122).
    @State private var renderSession: PdfPageRenderSession?
    @State private var renderSessionSourceURL: URL?

    var body: some View {
        VStack(spacing: 12) {
            if let pageImage {
                Image(uiImage: pageImage)
                    .resizable().scaledToFit()
                    .frame(maxHeight: .infinity)
                    .padding()
                    // [a11y #36] Scanned page as one named image element.
                    .accessibilityLabel("PDF page \(pageIndex + 1) of \(max(1, book.pdfPageCount))")
                    .accessibilityAddTraits(.isImage)
            } else if let loadError {
                ContentUnavailableView {
                    Label("Couldn't render this page", systemImage: "doc.richtext")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Retry") { retryCount += 1 }
                }
                .frame(maxHeight: .infinity)
            } else {
                ProgressView("Rendering page…").frame(maxHeight: .infinity)
            }
            HStack {
                Button("Previous page") { pageIndex = max(0, pageIndex - 1) }
                    .disabled(pageIndex == 0)
                    .accessibilityHint("Show the previous scanned page") // [a11y #36]
                Text("Page \(pageIndex + 1) of \(max(1, book.pdfPageCount))")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityElement(children: .combine) // [a11y #36]
                Button("Next page") { pageIndex = min(max(0, book.pdfPageCount - 1), pageIndex + 1) }
                    .disabled(book.pdfPageCount == 0 || pageIndex >= book.pdfPageCount - 1)
                    .accessibilityHint("Show the next scanned page") // [a11y #36]
            }
            if let description = book.ingestionDescription {
                Text(description).font(.caption).foregroundStyle(.secondary)
            }
            if let ocrError {
                Label(ocrError, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                    .accessibilityLabel(ocrError)
            }
            Button {
                onMakeReadable()
            } label: {
                if isMakingReadable {
                    ProgressView().padding(.trailing, 6)
                    Text("Reading pages as text…")
                } else {
                    Label("Make readable", systemImage: "text.viewfinder")
                }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityHint("Runs on-device OCR to make this PDF readable as text") // [a11y #36]
            Text("OCR runs on-device only when you tap — never automatically.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .task(id: PdfPageLoadTaskID(pageIndex: pageIndex, retryCount: retryCount)) {
            await loadPage()
        }
    }

    private func loadPage() async {
        loadRequestID += 1
        let requestID = loadRequestID
        let idx = pageIndex
        pageImage = nil
        loadError = nil

        guard let url = TokenCacheStore.sourceURL(for: book) else {
            guard shouldApply(requestID) else { return }
            loadError = PdfPagePaneLoadPolicy.message(for: .missingSource)
            return
        }
        // Open once per source file, then reuse that session while paging
        // (#122). Actor isolation keeps PDFKit off the main actor and
        // serializes overlapping renders (#110 cancellation still applies).
        let session: PdfPageRenderSession
        do {
            session = try await pageRenderSession(for: url)
        } catch {
            guard shouldApply(requestID) else { return }
            loadError = PdfPagePaneLoadPolicy.message(for: .renderFailed)
            return
        }
        guard shouldApply(requestID) else { return }
        let image = await renderPdfPageOffMain(session: session, pageIndex: idx)
        guard shouldApply(requestID) else { return }
        if let image {
            pageImage = image
        } else {
            loadError = PdfPagePaneLoadPolicy.message(for: .renderFailed)
        }
    }

    /// Returns the cached session for `url`, opening the PDF only when
    /// this pane has not already opened that source.
    private func pageRenderSession(for url: URL) async throws -> PdfPageRenderSession {
        if let renderSession, renderSessionSourceURL == url {
            return renderSession
        }
        let opened = try await PdfPageRenderSession(pdf: url)
        if let renderSession, renderSessionSourceURL == url {
            return renderSession
        }
        renderSession = opened
        renderSessionSourceURL = url
        return opened
    }

    private func shouldApply(_ requestID: Int) -> Bool {
        PdfPagePaneLoadPolicy.shouldApplyResult(
            requestID: requestID,
            currentRequestID: loadRequestID,
            isCancelled: Task.isCancelled
        )
    }
}

private struct PdfPageLoadTaskID: Equatable {
    var pageIndex: Int
    var retryCount: Int
}

/// Full Page search payload: the lazily loaded index plus postings (#121).
private struct FullPageSearchSnapshot: Sendable {
    var index: FullTextIndex
    var results: [BookPosition]
}

/// Renders one PDF page off the main actor without `Task.detached`, so
/// the caller's cancellation still applies when the raster returns.
/// The session actor serializes PDFKit access for this document (#122).
nonisolated private func renderPdfPageOffMain(
    session: PdfPageRenderSession,
    pageIndex: Int
) async -> UIImage? {
    guard let cg = try? await session.renderPage(pageIndex: pageIndex, scale: 2) else { return nil }
    return UIImage(cgImage: cg)
}
