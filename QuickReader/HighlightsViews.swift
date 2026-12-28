import Foundation
import PhotosUI
import SwiftData
import SwiftUI
import UIKit
import RsvpEngine

// Highlights, bookmarks & metadata editing (SPEC §3 Book Sheet, §5 highlight
// actions, §7.5 metadata editing, §8 lists).
//
// The `Highlight` / `Bookmark` @Model types and their storage already exist
// in Models.swift and are registered in `QuickReaderModelContainer.schema`
// (used by ModelContainerFactory for local + CloudKit mirroring), so this
// file adds behavior + views only — no schema change.
//
// Deliberate scope call (see PR): creation happens here on the Book Sheet
// ("add at current position"). Long-press-drag selection inside Full Page
// and creation from Sentence Peek need hooks in FullPageReaderView /
// ReaderView / SentencePeekView, which are owned by parallel workstreams;
// `AnnotationFactory` below is the pure layer those hooks can call later
// (it only needs a `[[Token]]` stream + a BookPosition).

// MARK: - Navigation targets (§4.2 exact position)

extension Highlight {
    /// Exact §4.2 position this highlight starts at.
    public var targetPosition: BookPosition {
        BookPosition(chapterIndex: chapterIndex, tokenIndex: tokenIndex)
    }
}

extension Bookmark {
    /// Exact §4.2 position this bookmark points at.
    public var targetPosition: BookPosition {
        BookPosition(chapterIndex: chapterIndex, tokenIndex: tokenIndex)
    }
}

// MARK: - Pure annotation factory (token stream -> @Model values)

public enum AnnotationFactory {

    /// Joined text for a token range (exclusive upper bound) in one chapter,
    /// or nil when the chapter/range is out of bounds. Range is clamped to
    /// the chapter so a stale position can never crash creation.
    public static func quoteText(
        chapters: [[Token]],
        chapterIndex: Int,
        tokenRange: Range<Int>
    ) -> String? {
        guard chapters.indices.contains(chapterIndex) else { return nil }
        let chapter = chapters[chapterIndex]
        let lower = max(0, tokenRange.lowerBound)
        let upper = min(chapter.count, tokenRange.upperBound)
        guard lower < upper else { return nil }
        return chapter[lower..<upper].map(\.text).joined(separator: " ")
    }

    /// Highlight covering the whole sentence that contains `position`
    /// (§4.5 sentence splitting). `endTokenIndex` on the model is the
    /// inclusive last token index. Nil when there is no token stream.
    public static func sentenceHighlight(
        in chapters: [[Token]],
        at position: BookPosition,
        note: String? = nil
    ) -> Highlight? {
        guard chapters.indices.contains(position.chapterIndex) else { return nil }
        let chapter = chapters[position.chapterIndex]
        guard let peek = SentencePeekModel.peek(in: chapter, around: position.tokenIndex) else { return nil }
        let range = peek.current.tokenRange
        guard !range.isEmpty else { return nil }
        return Highlight(
            chapterIndex: position.chapterIndex,
            tokenIndex: range.lowerBound,
            endTokenIndex: range.upperBound - 1,
            text: peek.current.text,
            note: normalizedNote(note)
        )
    }

    /// Highlight from an explicit token range (what a future Full Page
    /// selection hook will call). `endTokenIndex` is inclusive; values
    /// before the start clamp up to the start.
    public static func makeHighlight(
        chapterIndex: Int,
        tokenIndex: Int,
        endTokenIndex: Int?,
        text: String,
        note: String? = nil
    ) -> Highlight {
        let start = max(0, tokenIndex)
        let end = endTokenIndex.map { max(start, $0) }
        return Highlight(
            chapterIndex: max(0, chapterIndex),
            tokenIndex: start,
            endTokenIndex: end,
            text: text,
            note: normalizedNote(note)
        )
    }

    public static func makeBookmark(at position: BookPosition, label: String? = nil) -> Bookmark {
        Bookmark(
            chapterIndex: max(0, position.chapterIndex),
            tokenIndex: max(0, position.tokenIndex),
            label: normalizedNote(label)
        )
    }

    /// True when an identical highlight (same chapter, start and inclusive
    /// end) already exists — the create sheet uses it to avoid duplicates.
    public static func containsHighlight(
        _ highlights: [Highlight],
        chapterIndex: Int,
        tokenIndex: Int,
        endTokenIndex: Int?
    ) -> Bool {
        highlights.contains {
            $0.chapterIndex == chapterIndex
                && $0.tokenIndex == tokenIndex
                && $0.endTokenIndex == endTokenIndex
        }
    }

    static func normalizedNote(_ note: String?) -> String? {
        guard let note else { return nil }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Grouping by chapter (Book Sheet lists)

/// One chapter's annotations, in reading order (SPEC §8 lists).
public struct ChapterAnnotationGroup<Item: PersistentModel>: Identifiable {
    public var chapterIndex: Int
    public var chapterTitle: String
    public var items: [Item]
    public var id: Int { chapterIndex }

    public init(chapterIndex: Int, chapterTitle: String, items: [Item]) {
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.items = items
    }
}

public enum AnnotationGrouping {
    public static func groupHighlights(
        _ highlights: [Highlight],
        chapterTitle: (Int) -> String
    ) -> [ChapterAnnotationGroup<Highlight>] {
        group(highlights, chapterTitle: chapterTitle) { ($0.chapterIndex, $0.tokenIndex, $0.createdAt) }
    }

    public static func groupBookmarks(
        _ bookmarks: [Bookmark],
        chapterTitle: (Int) -> String
    ) -> [ChapterAnnotationGroup<Bookmark>] {
        group(bookmarks, chapterTitle: chapterTitle) { ($0.chapterIndex, $0.tokenIndex, $0.createdAt) }
    }

    private static func group<Item: PersistentModel>(
        _ items: [Item],
        chapterTitle: (Int) -> String,
        sortKey: (Item) -> (Int, Int, Date)
    ) -> [ChapterAnnotationGroup<Item>] {
        let sorted = items.sorted { sortKey($0) < sortKey($1) }
        var groups: [ChapterAnnotationGroup<Item>] = []
        for item in sorted {
            let key = sortKey(item)
            if let last = groups.last, last.chapterIndex == key.0 {
                groups[groups.count - 1].items.append(item)
            } else {
                groups.append(ChapterAnnotationGroup(
                    chapterIndex: key.0,
                    chapterTitle: chapterTitle(key.0),
                    items: [item]
                ))
            }
        }
        return groups
    }
}

// MARK: - Metadata editing (§7.5)

/// Editable draft of a Book's §7.5 fields, with pure normalization so the
/// rules are unit-testable without a view or a store.
public struct BookMetadataDraft: Equatable {
    public var title: String
    public var author: String
    public var seriesName: String
    public var seriesIndexText: String
    public var language: String

    public init(book: Book) {
        title = book.title
        author = book.author
        seriesName = book.seriesName ?? ""
        seriesIndexText = Self.seriesIndexText(book.seriesIndex)
        language = book.language ?? ""
    }

    public init(title: String, author: String, seriesName: String, seriesIndexText: String, language: String) {
        self.title = title
        self.author = author
        self.seriesName = seriesName
        self.seriesIndexText = seriesIndexText
        self.language = language
    }

    /// Sane range for a series number (#91): fractional books (2.5)
    /// are fine, but a series position is a small non-negative count —
    /// anything outside this (or non-finite: "inf"/"nan" parse as
    /// Doubles) is rejected before it can trap `Int(value)` or persist.
    public static let seriesIndexRange: ClosedRange<Double> = 0...10_000

    private static func isAcceptableSeriesIndex(_ value: Double) -> Bool {
        value.isFinite && seriesIndexRange.contains(value)
    }

    public static func seriesIndexText(_ value: Double?) -> String {
        guard let value, isAcceptableSeriesIndex(value) else { return "" }
        return value == value.rounded() ? String(Int(value)) : String(value)
    }

    private func trimmed(_ string: String) -> String {
        string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Title is required by the Library/Book Sheet UI (§3); empty never saves.
    public var isTitleValid: Bool { !trimmed(title).isEmpty }

    /// Series number is optional; empty is fine, non-empty must parse
    /// to a finite value in `seriesIndexRange` (#91: `Double("inf")`
    /// succeeds, so a bare `!= nil` check let "inf" through to a trap).
    public var isSeriesIndexValid: Bool {
        let text = trimmed(seriesIndexText)
        guard !text.isEmpty else { return true }
        guard let value = Double(text) else { return false }
        return Self.isAcceptableSeriesIndex(value)
    }

    public var parsedSeriesIndex: Double? {
        let text = trimmed(seriesIndexText)
        guard !text.isEmpty, let value = Double(text),
              Self.isAcceptableSeriesIndex(value) else { return nil }
        return value
    }

    public var canSave: Bool { isTitleValid && isSeriesIndexValid }

    /// Applies normalized values to the model. Empty optionals become nil.
    /// Caller saves the context (SwiftData + CloudKit mirroring then sync
    /// the edit, §7.5 "edits sync").
    public func apply(to book: Book) {
        if isTitleValid { book.title = trimmed(title) }
        book.author = trimmed(author)
        let series = trimmed(seriesName)
        book.seriesName = series.isEmpty ? nil : series
        book.seriesIndex = parsedSeriesIndex
        let lang = trimmed(language)
        book.language = lang.isEmpty ? nil : lang
    }
}

/// Photo-picker cover prep: downscale before it lands in SwiftData
/// (external storage + CloudKit mirroring, §9) so a 12 MP photo does not
/// become a multi-MB cover record.
public enum CoverImagePreparer {
    public static func jpegData(from data: Data, maxDimension: CGFloat = 1200) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        return jpegData(from: image, maxDimension: maxDimension)
    }

    public static func jpegData(from image: UIImage, maxDimension: CGFloat = 1200) -> Data? {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let scale = min(1, maxDimension / longest)
        guard scale < 1 else { return image.jpegData(compressionQuality: 0.85) }
        let target = CGSize(width: (image.size.width * scale).rounded(),
                            height: (image.size.height * scale).rounded())
        // Scale 1: the renderer otherwise defaults to the screen scale and
        // the JPEG ends up `scale`× the intended pixel size.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
        return resized.jpegData(compressionQuality: 0.85)
    }
}

// MARK: - Metadata editor sheet (§7.5)

struct BookMetadataEditorView: View {
    let book: Book
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    @State private var draft: BookMetadataDraft
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var pendingCoverData: Data?
    @State private var coverChanged = false
    /// #93: shown (and the sheet stays open) when a save fails.
    @State private var saveErrorMessage: String?
    // #27 remainder: cover-from-book-images picker (EPUB only).
    @State private var showsBookImagePicker = false

    init(book: Book) {
        self.book = book
        _draft = State(initialValue: BookMetadataDraft(book: book))
        _pendingCoverData = State(initialValue: book.coverData)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Details") {
                    TextField("Title", text: $draft.title)
                    TextField("Author", text: $draft.author)
                    TextField("Series", text: $draft.seriesName)
                    TextField("Series number", text: $draft.seriesIndexText)
                        .keyboardType(.decimalPad)
                    if !draft.isSeriesIndexValid {
                        Text("Series number must be a number (e.g. 2 or 2.5), or empty.")
                            .font(.caption).foregroundStyle(.red)
                    }
                    TextField("Language", text: $draft.language)
                }

                Section {
                    if let pendingCoverData, let uiImage = UIImage(data: pendingCoverData) {
                        Image(uiImage: uiImage)
                            .resizable().scaledToFit()
                            .frame(maxHeight: 180)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    PhotosPicker(selection: $selectedPhoto, matching: .images) {
                        Label(pendingCoverData == nil ? "Choose a cover photo" : "Choose a different photo",
                              systemImage: "photo")
                    }
                    // #27 remainder: pick from images inside the book
                    // (EPUB only; PDF keeps the photo path above).
                    if CoverImagePickerLogic.showsBookImagePicker(format: book.format) {
                        Button {
                            showsBookImagePicker = true
                        } label: {
                            Label("Choose from book images", systemImage: "photo.stack")
                        }
                    }
                    if pendingCoverData != nil {
                        Button(role: .destructive) {
                            pendingCoverData = nil
                            coverChanged = true
                        } label: {
                            Label("Remove cover", systemImage: "trash")
                        }
                    }
                } header: {
                    Text("Cover")
                } footer: {
                    if book.format == .epub {
                        Text("Or pick a cover from images already inside the book.")
                    } else {
                        Text("Photo covers only for PDF books.")
                    }
                }
            }
            .navigationTitle("Edit Details")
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
                    Button("Save") { save() }
                        .disabled(!draft.canSave)
                }
            }
            .onChange(of: selectedPhoto) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let prepared = CoverImagePreparer.jpegData(from: data) {
                        pendingCoverData = prepared
                        coverChanged = true
                    }
                }
            }
            // #27 remainder: stage the picked book image like a photo;
            // it lands on the book only when Save runs (save() below).
            .sheet(isPresented: $showsBookImagePicker) {
                BookCoverImagePickerView(book: book) { prepared in
                    // Staged only (lands on Save) — nothing to save yet.
                    pendingCoverData = prepared
                    coverChanged = true
                    return true
                }
            }
        }
    }

    private func save() {
        draft.apply(to: book)
        if coverChanged { book.coverData = pendingCoverData }
        if modelContext.saveOrLog("save book details") {
            dismiss()
        } else {
            saveErrorMessage = "Your changes couldn't be saved. Please try again."
        }
    }
}

// MARK: - Create highlight / bookmark at current position (§5, §8)

struct CreateHighlightView: View {
    let book: Book
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    @State private var cache: TokenCacheFile?
    @State private var finishedLoading = false
    @State private var manualText = ""
    @State private var note = ""
    /// #93: shown (and the sheet stays open) when a save fails.
    @State private var saveErrorMessage: String?

    private var position: BookPosition { book.bookPosition }

    private var sentenceHighlight: Highlight? {
        guard let cache else { return nil }
        return AnnotationFactory.sentenceHighlight(in: cache.chapters, at: position)
    }

    private var isDuplicate: Bool {
        guard let sentenceHighlight else { return false }
        return AnnotationFactory.containsHighlight(
            book.highlights ?? [],
            chapterIndex: sentenceHighlight.chapterIndex,
            tokenIndex: sentenceHighlight.tokenIndex,
            endTokenIndex: sentenceHighlight.endTokenIndex
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Position") {
                    Text(chapterTitle)
                    Text("Word \(position.tokenIndex + 1)")
                        .foregroundStyle(.secondary)
                }
                if let sentenceHighlight {
                    Section("Highlight") {
                        Text(sentenceHighlight.text)
                        if isDuplicate {
                            Text("This sentence is already highlighted.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Section("Note (optional)") {
                        TextEditor(text: $note).frame(minHeight: 72)
                    }
                } else if finishedLoading {
                    Section("Highlight") {
                        TextEditor(text: $manualText).frame(minHeight: 72)
                        Text("No readable text stream found for this book, so type the passage yourself — it is stored at the exact position above.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Section("Note (optional)") {
                        TextEditor(text: $note).frame(minHeight: 72)
                    }
                } else {
                    Section {
                        ProgressView("Opening book text…")
                    }
                }
            }
            .navigationTitle("Highlight Here")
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
                    Button("Save") { save() }
                        .disabled(!canSave)
                }
            }
            .task {
                let fileName = book.tokenCacheFileName
                cache = await Task.detached(priority: .userInitiated) {
                    TokenCacheStore.load(fileName: fileName)
                }.value
                finishedLoading = true
            }
        }
    }

    private var chapterTitle: String {
        (book.chapters ?? []).first { $0.chapterIndex == position.chapterIndex }?.title
            ?? "Chapter \(position.chapterIndex + 1)"
    }

    private var canSave: Bool {
        if sentenceHighlight != nil { return !isDuplicate }
        if finishedLoading {
            return !manualText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return false
    }

    private func save() {
        let highlight: Highlight
        if let sentenceHighlight {
            highlight = AnnotationFactory.makeHighlight(
                chapterIndex: sentenceHighlight.chapterIndex,
                tokenIndex: sentenceHighlight.tokenIndex,
                endTokenIndex: sentenceHighlight.endTokenIndex,
                text: sentenceHighlight.text,
                note: note
            )
        } else {
            highlight = AnnotationFactory.makeHighlight(
                chapterIndex: position.chapterIndex,
                tokenIndex: position.tokenIndex,
                endTokenIndex: position.tokenIndex,
                text: manualText.trimmingCharacters(in: .whitespacesAndNewlines),
                note: note
            )
        }
        highlight.book = book
        modelContext.insert(highlight)
        if modelContext.saveOrLog("save highlight") {
            dismiss()
        } else {
            saveErrorMessage = "The highlight couldn't be saved. Please try again."
        }
    }
}

struct CreateBookmarkView: View {
    let book: Book
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    @State private var label = ""
    /// #93: shown (and the sheet stays open) when a save fails.
    @State private var saveErrorMessage: String?

    private var position: BookPosition { book.bookPosition }

    var body: some View {
        NavigationStack {
            Form {
                Section("Position") {
                    Text(chapterTitle)
                    Text("Word \(position.tokenIndex + 1)")
                        .foregroundStyle(.secondary)
                }
                Section("Label (optional)") {
                    TextField("Why here?", text: $label)
                }
            }
            .navigationTitle("Bookmark Here")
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
                    Button("Save") { save() }
                }
            }
        }
    }

    private var chapterTitle: String {
        (book.chapters ?? []).first { $0.chapterIndex == position.chapterIndex }?.title
            ?? "Chapter \(position.chapterIndex + 1)"
    }

    private func save() {
        let bookmark = AnnotationFactory.makeBookmark(at: position, label: label)
        bookmark.book = book
        modelContext.insert(bookmark)
        if modelContext.saveOrLog("save bookmark") {
            dismiss()
        } else {
            saveErrorMessage = "The bookmark couldn't be saved. Please try again."
        }
    }
}

// MARK: - Edit note / label sheet

struct NoteEditorView: View {
    let title: String
    let prompt: String
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    /// Returns whether the edit saved; the sheet only dismisses on
    /// success (#93), so a failed save stays visible for a retry.
    var onSave: (String?) -> Bool

    init(title: String, prompt: String, initialText: String, onSave: @escaping (String?) -> Bool) {
        self.title = title
        self.prompt = prompt
        _text = State(initialValue: initialText)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text).frame(minHeight: 120)
                } footer: {
                    Text(prompt)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if onSave(AnnotationFactory.normalizedNote(text)) {
                            dismiss()
                        }
                    }
                }
            }
        }
    }
}
