import SwiftUI

/// Global Settings skeleton (SPEC §11), grouped RSVP / Reading / Appearance /
/// Library / Data. Trivial controls bind to @AppStorage; the synced
/// GlobalSettings SwiftData record (SPEC §9) is wired up by workstream F.
/// Every setting must eventually take effect live — no restart (§11).
struct SettingsView: View {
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
            // [stats #32] Reading stats page entry point (SPEC §8).
            NavigationLink("Reading Stats") { ReadingStatsView() }
        }
    }
}

/// Advanced pacing sheet stub (SPEC §4.3): Smart Pacing multipliers, each
/// individually adjustable in the RSVP workstream (E), with a Reset.
struct AdvancedPacingView: View {
    @Environment(\.dismiss) private var dismiss

    private static let rows: [(condition: String, multiplier: String)] = [
        ("Normal word", "1.0×"),
        ("Word length 9–12 chars", "1.2×"),
        ("Word length 13+ chars", "1.4×"),
        ("Comma, semicolon, colon", "1.5×"),
        ("End of sentence (. ! ?)", "2.0×"),
        ("End of paragraph", "2.5× + blank beat"),
        ("Number token", "1.5×"),
        ("All-caps / acronym (3+ caps)", "1.3×"),
        ("Paragraph's first word", "1.2×"),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("Smart Pacing multipliers (§4.3)") {
                    ForEach(Array(Self.rows.enumerated()), id: \.offset) { _, row in
                        HStack {
                            Text(row.condition)
                            Spacer()
                            Text(row.multiplier).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    Button("Reset pacing to defaults", role: .destructive) {}
                        .disabled(true)
                    Text("Per-multiplier editing lands with the RSVP engine (workstream E).")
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
}

#if DEBUG
#Preview {
    NavigationStack {
        SettingsView()
    }
}
#endif
