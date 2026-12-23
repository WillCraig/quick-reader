import RsvpEngine
import SwiftData
import SwiftUI

/// Global Settings (SPEC §11), grouped RSVP / Reading / Appearance /
/// Library / Data. Controls bind to @AppStorage (UserDefaults, the live
/// per-device source ReaderView reads); the pacing values additionally
/// mirror onto the synced GlobalSettings record (§9, see PacingSettings).
/// Every setting takes effect live — no restart (§11).
struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    // RSVP
    @AppStorage("defaultWPM") private var defaultWPM = 450
    @AppStorage("perBookSpeedMemory") private var perBookSpeedMemory = true
    @AppStorage("chunkSize") private var chunkSize = 1
    @AppStorage("previewTrailLength") private var previewTrailLength = 4
    @AppStorage("orpColorHex") private var orpColorHex = "#FF3B30"
    @AppStorage("orpBold") private var orpBold = false
    @AppStorage("orpUnderline") private var orpUnderline = false
    @AppStorage("smartPacing") private var smartPacing = true
    @AppStorage("rampIn") private var rampIn = true
    @AppStorage("pauseAtChapterEnd") private var pauseAtChapterEnd = false
    @AppStorage("titleCardDuration") private var titleCardDuration = 1.2

    // Reading
    @AppStorage("defaultReadingMode") private var defaultReadingMode = "rsvp"
    @AppStorage("paginationMode") private var paginationMode = "paginated"
    @AppStorage("keepScreenAwake") private var keepScreenAwake = true
    @AppStorage("sessionRecap") private var sessionRecap = true

    // Appearance
    @AppStorage("pageFont") private var pageFont = "New York"
    @AppStorage("stripFont") private var stripFont = "SF Pro"
    @AppStorage("pageFontSize") private var pageFontSize = 17.0
    @AppStorage("stripFontSize") private var stripFontSize = 34.0
    @AppStorage("pageTheme") private var pageTheme = "paper"
    @AppStorage("stripTheme") private var stripTheme = "oledBlack"
    @AppStorage("autoSwitchDark") private var autoSwitchDark = false

    // Library
    @AppStorage("iCloudEnabled") private var iCloudEnabled = false
    @AppStorage("finishedThreshold") private var finishedThreshold = 0.98
    @AppStorage("duplicateBehavior") private var duplicateBehavior = "ask"

    @State private var showsAdvancedPacing = false
    @State private var showsDataAlert = false
    @State private var dataAlertMessage = ""

    private var defaultWPMBinding: Binding<Double> {
        Binding(
            get: { Double(defaultWPM) },
            set: { defaultWPM = Int($0) }
        )
    }

    var body: some View {
        Form {
            rsvpSection
            readingSection
            appearanceSection
            librarySection
            dataSection
        }
        .navigationTitle("Settings")
        .sheet(isPresented: $showsAdvancedPacing) {
            AdvancedPacingView()
        }
        .alert("Quick Reader", isPresented: $showsDataAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(dataAlertMessage)
        }
        // Toggle edits here (vs. the Advanced sheet's sliders) also mirror
        // to the synced GlobalSettings record (§9/§23).
        .onChange(of: smartPacing) { _, _ in syncPacingMirror() }
        .onChange(of: rampIn) { _, _ in syncPacingMirror() }
    }

    private func syncPacingMirror() {
        PacingSettings.mirrorToGlobalSettings(PacingSettings.globalConfig(), context: modelContext)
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
                Slider(value: defaultWPMBinding, in: 100...1000, step: 10)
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

            Toggle("ORP bold (color-blind aid, §4.1)", isOn: $orpBold)
            Toggle("ORP underline (color-blind aid, §4.1)", isOn: $orpUnderline)

            Toggle("Smart Pacing", isOn: $smartPacing)
            Button("Advanced pacing…") { showsAdvancedPacing = true }
                .disabled(!smartPacing)
            Toggle("Ramp-in", isOn: $rampIn)
            Toggle("Pause at chapter end", isOn: $pauseAtChapterEnd)

            VStack(alignment: .leading) {
                HStack {
                    Text("Title-card duration")
                    Spacer()
                    Text("\(titleCardDuration, specifier: "%.1f") s").foregroundStyle(.secondary)
                }
                Slider(value: $titleCardDuration, in: 0.4...3.0, step: 0.2)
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
        }
    }

    private var appearanceSection: some View {
        Section("Appearance") {
            Picker("Page font", selection: $pageFont) {
                Text("New York").tag("New York")
                Text("SF Pro").tag("SF Pro")
                Text("Georgia").tag("Georgia")
                Text("OpenDyslexic").tag("OpenDyslexic")
            }
            Picker("Strip font", selection: $stripFont) {
                Text("SF Pro").tag("SF Pro")
                Text("New York").tag("New York")
                Text("Monospaced").tag("Monospaced")
            }

            VStack(alignment: .leading) {
                HStack {
                    Text("Page font size")
                    Spacer()
                    Text("\(Int(pageFontSize)) pt").foregroundStyle(.secondary)
                }
                Slider(value: $pageFontSize, in: 12...28, step: 1)
            }

            VStack(alignment: .leading) {
                HStack {
                    Text("Strip font size")
                    Spacer()
                    Text("\(Int(stripFontSize)) pt").foregroundStyle(.secondary)
                }
                Slider(value: $stripFontSize, in: 20...64, step: 1)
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
                Text("Sepia").tag("sepia")
                Text("Dim").tag("dim")
            }
            Toggle("Auto-switch with system dark mode", isOn: $autoSwitchDark)
        }
    }

    private var librarySection: some View {
        Section {
            Toggle("iCloud sync", isOn: $iCloudEnabled)
                .disabled(true)
            Text("Sync arrives with workstream F (SPEC §9). This build stores the library locally only.")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading) {
                HStack {
                    Text("Auto-mark Finished at")
                    Spacer()
                    Text("\(Int(finishedThreshold * 100))%").foregroundStyle(.secondary)
                }
                Slider(value: $finishedThreshold, in: 0.9...1.0, step: 0.01)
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
            LabeledContent("Storage used", value: "—")
            Button("Rebuild token caches") {
                dataAlertMessage = "Cache rebuild lands with ingestion (SPEC §7/§9)."
                showsDataAlert = true
            }
            Button("Export highlights (all books)…") {
                dataAlertMessage = "Highlight export lands with its workstream (SPEC §9)."
                showsDataAlert = true
            }
            Button("Back up library…") {
                dataAlertMessage = "Library backup lands with sync/export work (SPEC §9)."
                showsDataAlert = true
            }
            Button("Delete all data", role: .destructive) {
                dataAlertMessage = "Delete-all is not wired up in the scaffold."
                showsDataAlert = true
            }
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

    @AppStorage(PacingSettings.smartPacingKey) private var smartPacing = true
    @AppStorage(PacingSettings.rampInKey) private var rampIn = true
    @AppStorage(PacingSettings.length9To12Key) private var length9To12 = 1.2
    @AppStorage(PacingSettings.length13PlusKey) private var length13Plus = 1.4
    @AppStorage(PacingSettings.commaKey) private var comma = 1.5
    @AppStorage(PacingSettings.semicolonColonKey) private var semicolonColon = 1.5
    @AppStorage(PacingSettings.sentenceEndKey) private var sentenceEnd = 2.0
    @AppStorage(PacingSettings.paragraphEndKey) private var paragraphEnd = 2.5
    @AppStorage(PacingSettings.numberKey) private var number = 1.5
    @AppStorage(PacingSettings.allCapsKey) private var allCaps = 1.3
    @AppStorage(PacingSettings.paragraphFirstKey) private var paragraphFirst = 1.2
    @AppStorage(PacingSettings.urlEmailKey) private var urlEmail = 1.5
    @AppStorage(PacingSettings.paragraphBlankBeatKey) private var blankBeatMs = 250.0

    private var configBinding: Binding<PacingConfig> {
        Binding(
            get: {
                PacingConfig(
                    smartPacing: smartPacing,
                    rampInEnabled: rampIn,
                    length9To12Multiplier: length9To12,
                    length13PlusMultiplier: length13Plus,
                    commaMultiplier: comma,
                    semicolonColonMultiplier: semicolonColon,
                    sentenceEndMultiplier: sentenceEnd,
                    paragraphEndMultiplier: paragraphEnd,
                    numberMultiplier: number,
                    allCapsMultiplier: allCaps,
                    paragraphFirstMultiplier: paragraphFirst,
                    urlEmailMultiplier: urlEmail,
                    paragraphBlankBeatMs: blankBeatMs
                )
            },
            set: { newValue in
                PacingSettings.saveGlobal(newValue)
                PacingSettings.mirrorToGlobalSettings(newValue, context: modelContext)
            }
        )
    }

    var body: some View {
        PacingEditorView(config: configBinding)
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
                Section("Smart Pacing (§4.3)") {
                    Toggle("Smart Pacing", isOn: $config.smartPacing)
                    Toggle("Ramp-in (first 10 words, §4.3)", isOn: $config.rampInEnabled)
                    Text("Smart Pacing off = metronome-constant speed; ramp-in still applies on its own toggle (§11).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Multipliers") {
                    multiplierRow("Word length 9–12 chars", $config.length9To12Multiplier, specDefault: 1.2)
                    multiplierRow("Word length 13+ chars", $config.length13PlusMultiplier, specDefault: 1.4)
                    multiplierRow("Comma", $config.commaMultiplier, specDefault: 1.5)
                    multiplierRow("Semicolon / colon", $config.semicolonColonMultiplier, specDefault: 1.5)
                    multiplierRow("End of sentence (. ! ?)", $config.sentenceEndMultiplier, specDefault: 2.0)
                    multiplierRow("End of paragraph", $config.paragraphEndMultiplier, specDefault: 2.5)
                    multiplierRow("Number token", $config.numberMultiplier, specDefault: 1.5)
                    multiplierRow("All-caps / acronym (3+ caps)", $config.allCapsMultiplier, specDefault: 1.3)
                    multiplierRow("Paragraph's first word", $config.paragraphFirstMultiplier, specDefault: 1.2)
                    multiplierRow("URL / email token", $config.urlEmailMultiplier, specDefault: 1.5)
                    blankBeatRow
                }
                .disabled(!config.smartPacing)

                Section {
                    Button("Reset pacing to spec defaults") {
                        if let onReset { onReset() } else { config = PacingConfig() }
                    }
                    Text("Spec defaults are the §4.3 table (blank beat 250 ms). Reset applies immediately, no restart (§11).")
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
            Slider(value: value, in: 0...4, step: 0.05)
            Text("Spec default \(specDefault, specifier: "%.1f")×")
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
            Slider(value: $config.paragraphBlankBeatMs, in: 0...1000, step: 25)
            Text("Spec default 250 ms — brief blank pause after a paragraph-end word (§4.3).")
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
}
#endif
