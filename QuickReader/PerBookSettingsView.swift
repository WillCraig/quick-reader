import RsvpEngine
import SwiftData
import SwiftUI

/// Per-book settings sheet (SPEC §3 Book Sheet, §10–§11; #29): every
/// control is an override over the global Settings value — toggle off (or
/// Reset all) leaves the field nil, which means "use global default"
/// everywhere, including ReaderView's live resolution. Speed, chunk size,
/// preview trail, fonts sizes and themes bind straight to the existing
/// `BookSettings` fields; pacing (§23) binds the `pacingConfigJSON`
/// override added in RUN 2. Saved on Done (also synced with the book via
/// SwiftData/CloudKit, §9); ReaderView reads the result on next open/play.
struct PerBookSettingsView: View {
    let book: Book

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    // Global values (captions + starting points for a fresh override).
    @AppStorage(SettingsKeys.defaultWPM) private var globalDefaultWPM = SettingsDefaults.defaultWPM
    @AppStorage(SettingsKeys.chunkSize) private var globalChunkSize = SettingsDefaults.chunkSize
    @AppStorage(SettingsKeys.previewTrailLength) private var globalTrailLength = SettingsDefaults.previewTrailLength
    @AppStorage(SettingsKeys.pageFontSize) private var globalPageFontSize = SettingsDefaults.pageFontSize
    @AppStorage(SettingsKeys.stripFontSize) private var globalStripFontSize = SettingsDefaults.stripFontSize
    @AppStorage(SettingsKeys.pageTheme) private var globalPageTheme = SettingsDefaults.pageTheme
    @AppStorage(SettingsKeys.stripTheme) private var globalStripTheme = SettingsDefaults.stripTheme
    @AppStorage(SettingsKeys.perBookSpeedMemory) private var perBookSpeedMemory = SettingsDefaults.perBookSpeedMemory

    // Override state (nil = global). Seeded from the stored BookSettings.
    @State private var overrideWPM: Int?
    @State private var chunkSize: Int?
    @State private var trailLength: Int?
    @State private var pageTheme: String?
    @State private var stripTheme: String?
    @State private var pageFontSize: Double?
    @State private var stripFontSize: Double?
    @State private var pacingJSON: String?
    @State private var showsPacingEditor = false
    /// #93: shown (and the sheet stays open) when Done can't save.
    @State private var saveErrorMessage: String?

    init(book: Book) {
        self.book = book
        let settings = book.settings
        _overrideWPM = State(initialValue: settings?.overrideWPM)
        _chunkSize = State(initialValue: settings?.chunkSize)
        _trailLength = State(initialValue: settings?.previewTrailLength)
        _pageTheme = State(initialValue: settings?.pageThemeRaw)
        _stripTheme = State(initialValue: settings?.stripThemeRaw)
        _pageFontSize = State(initialValue: settings?.pageFontSize)
        _stripFontSize = State(initialValue: settings?.stripFontSize)
        _pacingJSON = State(initialValue: settings?.pacingConfigJSON)
    }

    var body: some View {
        Form {
            Section("Speed") {
                Toggle("Override speed for this book", isOn: customSpeed)
                if overrideWPM != nil {
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Speed")
                            Spacer()
                            Text("\(overrideWPM ?? globalDefaultWPM) wpm").foregroundStyle(.secondary)
                        }
                        Slider(value: speedBinding, in: 100...1000, step: 10)
                    }
                }
                Text(perBookSpeedMemory
                    ? "Global default is \(globalDefaultWPM) wpm. Changes while reading also land here when per-book speed memory is on."
                    : "Per-book speed memory is off in Settings, so a stored override speed is not used.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("RSVP") {
                Toggle("Override chunk size", isOn: customChunk)
                if chunkSize != nil {
                    Picker("Chunk size", selection: chunkBinding) {
                        Text("1 word").tag(1)
                        Text("2 words").tag(2)
                        Text("3 words").tag(3)
                    }
                }
                Toggle("Override preview trail", isOn: customTrail)
                if trailLength != nil {
                    Picker("Preview trail", selection: trailBinding) {
                        ForEach(0...6, id: \.self) { count in
                            Text(count == 0 ? "Off (classic single word)" : "\(count) words").tag(count)
                        }
                    }
                }
                Text("Global: \(globalChunkSize) word chunk, \(globalTrailLength)-word trail.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Pacing") {
                Toggle("Override pacing for this book", isOn: customPacing)
                if pacingJSON != nil {
                    if let config = PacingSettings.decode(pacingJSON) {
                        Text(config.smartPacing
                            ? "Smart Pacing on\(config.rampInEnabled ? ", ramp-in on" : "") — custom multipliers."
                            : "Smart Pacing off for this book (metronome).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button("Edit pacing for this book…") { showsPacingEditor = true }
                }
                Text("Off = the global Advanced Pacing values from Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Appearance") {
                Toggle("Override page font size", isOn: customPageFontSize)
                if pageFontSize != nil {
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Page font size")
                            Spacer()
                            Text("\(Int(pageFontSize ?? globalPageFontSize)) pt").foregroundStyle(.secondary)
                        }
                        Slider(value: pageFontSizeBinding, in: 12...28, step: 1)
                    }
                }
                Toggle("Override strip font size", isOn: customStripFontSize)
                if stripFontSize != nil {
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Strip font size")
                            Spacer()
                            Text("\(Int(stripFontSize ?? globalStripFontSize)) pt").foregroundStyle(.secondary)
                        }
                        Slider(value: stripFontSizeBinding, in: 20...64, step: 1)
                    }
                }
                Toggle("Override page theme", isOn: customPageTheme)
                if pageTheme != nil {
                    Picker("Page theme", selection: pageThemeBinding) {
                        ForEach(ThemePalette.allThemes, id: \.self) { theme in
                            Text(Self.themeLabel(theme)).tag(theme)
                        }
                    }
                }
                Toggle("Override strip theme", isOn: customStripTheme)
                if stripTheme != nil {
                    Picker("Strip theme", selection: stripThemeBinding) {
                        ForEach(ThemePalette.allThemes, id: \.self) { theme in
                            Text(Self.themeLabel(theme)).tag(theme)
                        }
                    }
                }
                Text("Global: page \(globalPageTheme), strip \(globalStripTheme), page \(Int(globalPageFontSize)) pt, strip \(Int(globalStripFontSize)) pt.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Button("Reset all overrides to global defaults", role: .destructive) {
                    overrideWPM = nil
                    chunkSize = nil
                    trailLength = nil
                    pageTheme = nil
                    stripTheme = nil
                    pageFontSize = nil
                    stripFontSize = nil
                    pacingJSON = nil
                }
                Text("Reset takes effect when you tap Done.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Book Settings")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Couldn't save", isPresented: Binding(
            get: { saveErrorMessage != nil },
            set: { if !$0 { saveErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { saveErrorMessage = nil }
        } message: {
            Text(saveErrorMessage ?? "")
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    if apply() {
                        dismiss()
                    } else {
                        saveErrorMessage = "Your settings couldn't be saved. Please try again."
                    }
                }
            }
        }
        .sheet(isPresented: $showsPacingEditor) {
            PacingEditorView(config: pacingBinding)
        }
    }

    /// Writes the override state onto the book's `BookSettings` (created
    /// only when something is actually overridden). All-nil clears every
    /// field back to "use global". Returns whether the save succeeded
    /// (#93; `true` when there was nothing to write).
    private func apply() -> Bool {
        let hasOverrides = overrideWPM != nil || chunkSize != nil || trailLength != nil
            || pageTheme != nil || stripTheme != nil || pageFontSize != nil
            || stripFontSize != nil || pacingJSON != nil
        guard hasOverrides || book.settings != nil else { return true }
        let settings = book.settings ?? {
            let created = BookSettings()
            created.book = book
            book.settings = created
            modelContext.insert(created)
            return created
        }()
        settings.overrideWPM = overrideWPM
        settings.chunkSize = chunkSize
        settings.previewTrailLength = trailLength
        settings.pageThemeRaw = pageTheme
        settings.stripThemeRaw = stripTheme
        settings.pageFontSize = pageFontSize
        settings.stripFontSize = stripFontSize
        settings.pacingConfigJSON = pacingJSON
        return modelContext.saveOrLog("save per-book settings")
    }

    // MARK: - Bindings (override toggles seed from the current global value)

    private var customSpeed: Binding<Bool> {
        Binding(get: { overrideWPM != nil }, set: { overrideWPM = $0 ? globalDefaultWPM : nil })
    }
    private var speedBinding: Binding<Double> {
        Binding(get: { Double(overrideWPM ?? globalDefaultWPM) }, set: { overrideWPM = Int($0) })
    }

    private var customChunk: Binding<Bool> {
        Binding(get: { chunkSize != nil }, set: { chunkSize = $0 ? globalChunkSize : nil })
    }
    private var chunkBinding: Binding<Int> {
        Binding(get: { chunkSize ?? globalChunkSize }, set: { chunkSize = $0 })
    }

    private var customTrail: Binding<Bool> {
        Binding(get: { trailLength != nil }, set: { trailLength = $0 ? globalTrailLength : nil })
    }
    private var trailBinding: Binding<Int> {
        Binding(get: { trailLength ?? globalTrailLength }, set: { trailLength = $0 })
    }

    private var customPacing: Binding<Bool> {
        Binding(
            get: { pacingJSON != nil },
            set: { pacingJSON = $0 ? PacingSettings.encode(PacingSettings.globalConfig()) : nil }
        )
    }
    private var pacingBinding: Binding<PacingConfig> {
        Binding(
            get: { PacingSettings.decode(pacingJSON) ?? PacingSettings.globalConfig() },
            set: { pacingJSON = PacingSettings.encode($0) }
        )
    }

    private var customPageFontSize: Binding<Bool> {
        Binding(get: { pageFontSize != nil }, set: { pageFontSize = $0 ? globalPageFontSize : nil })
    }
    private var pageFontSizeBinding: Binding<Double> {
        Binding(get: { pageFontSize ?? globalPageFontSize }, set: { pageFontSize = $0 })
    }

    private var customStripFontSize: Binding<Bool> {
        Binding(get: { stripFontSize != nil }, set: { stripFontSize = $0 ? globalStripFontSize : nil })
    }
    private var stripFontSizeBinding: Binding<Double> {
        Binding(get: { stripFontSize ?? globalStripFontSize }, set: { stripFontSize = $0 })
    }

    /// Display label for a `ThemePalette.allThemes` tag (#145: both
    /// pickers are driven by `allThemes` so a new theme — Pure White
    /// was missing from the strip picker — can never be dropped).
    private static func themeLabel(_ theme: String) -> String {
        switch theme {
        case "pureWhite": "Pure White"
        case "sepia": "Sepia"
        case "dim": "Dim"
        case "oledBlack": "OLED Black"
        default: "Paper"
        }
    }

    private var customPageTheme: Binding<Bool> {
        Binding(get: { pageTheme != nil }, set: { pageTheme = $0 ? globalPageTheme : nil })
    }
    private var pageThemeBinding: Binding<String> {
        Binding(get: { pageTheme ?? globalPageTheme }, set: { pageTheme = $0 })
    }

    private var customStripTheme: Binding<Bool> {
        Binding(get: { stripTheme != nil }, set: { stripTheme = $0 ? globalStripTheme : nil })
    }
    private var stripThemeBinding: Binding<String> {
        Binding(get: { stripTheme ?? globalStripTheme }, set: { stripTheme = $0 })
    }
}
