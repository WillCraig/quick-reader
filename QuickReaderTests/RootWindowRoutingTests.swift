import CoreGraphics
import Testing
@testable import QuickReader

// Issue #115: strip-window "Back to Library" cannot use dismiss() because
// RootView hosts ReaderPlaceholderView inline. These tests pin the routing
// and back-action seams the fix uses.

@Suite("Root window routing (#115)")
struct RootWindowRoutingTests {
    private let stripHeight = StripLayout.maxHeight - 1
    private let fullHeight = StripLayout.maxHeight

    @Test("Strip with a readable book shows the strip reader")
    func stripReadableBookShowsReader() {
        let destination = RootWindowRouting.destination(
            windowHeight: stripHeight,
            returnedToLibrary: false,
            stripShowsLibrary: false,
            hasLastBook: true,
            lastBookIsPdfPageMode: false
        )
        #expect(destination == .stripReader)
    }

    @Test("Strip with a scanned PDF shows the placeholder")
    func stripScannedPDFShowsPlaceholder() {
        let destination = RootWindowRouting.destination(
            windowHeight: stripHeight,
            returnedToLibrary: false,
            stripShowsLibrary: false,
            hasLastBook: true,
            lastBookIsPdfPageMode: true
        )
        #expect(destination == .stripPlaceholder)
    }

    @Test("Strip with no book shows the placeholder")
    func stripNoBookShowsPlaceholder() {
        let destination = RootWindowRouting.destination(
            windowHeight: stripHeight,
            returnedToLibrary: false,
            stripShowsLibrary: false,
            hasLastBook: false,
            lastBookIsPdfPageMode: false
        )
        #expect(destination == .stripPlaceholder)
    }

    @Test("Strip launch still ignores the persisted Library flag")
    func stripLaunchIgnoresPersistedReturnedToLibrary() {
        let destination = RootWindowRouting.destination(
            windowHeight: stripHeight,
            returnedToLibrary: true,
            stripShowsLibrary: false,
            hasLastBook: true,
            lastBookIsPdfPageMode: false
        )
        #expect(destination == .stripReader)
    }

    @Test("Opening a file in the strip routes to Library so the import is visible (#245)")
    func stripFileOpenShowsLibrary() {
        let flags = RootWindowRouting.fileOpenFlags()
        let destination = RootWindowRouting.destination(
            windowHeight: stripHeight,
            returnedToLibrary: flags.returnedToLibrary,
            stripShowsLibrary: flags.stripShowsLibrary,
            hasLastBook: true,
            lastBookIsPdfPageMode: false
        )
        #expect(destination == .library)
    }

    @Test("Back to Library from the strip placeholder shows Library")
    func stripBackToLibraryShowsLibrary() {
        let destination = RootWindowRouting.destination(
            windowHeight: stripHeight,
            returnedToLibrary: true,
            stripShowsLibrary: true,
            hasLastBook: false,
            lastBookIsPdfPageMode: false
        )
        #expect(destination == .library)
    }

    @Test("Back to Library from a strip scanned-PDF placeholder shows Library")
    func stripScannedBackToLibraryShowsLibrary() {
        let destination = RootWindowRouting.destination(
            windowHeight: stripHeight,
            returnedToLibrary: true,
            stripShowsLibrary: true,
            hasLastBook: true,
            lastBookIsPdfPageMode: true
        )
        #expect(destination == .library)
    }

    @Test("Full window resumes the last book unless the user returned to Library")
    func fullWindowResumeRule() {
        let resume = RootWindowRouting.destination(
            windowHeight: fullHeight,
            returnedToLibrary: false,
            stripShowsLibrary: false,
            hasLastBook: true,
            lastBookIsPdfPageMode: false
        )
        #expect(resume == .resumedReader)

        let library = RootWindowRouting.destination(
            windowHeight: fullHeight,
            returnedToLibrary: true,
            stripShowsLibrary: false,
            hasLastBook: true,
            lastBookIsPdfPageMode: false
        )
        #expect(library == .library)
    }

    @Test("Full window with no last book shows Library")
    func fullWindowNoBookShowsLibrary() {
        let destination = RootWindowRouting.destination(
            windowHeight: fullHeight,
            returnedToLibrary: false,
            stripShowsLibrary: false,
            hasLastBook: false,
            lastBookIsPdfPageMode: false
        )
        #expect(destination == .library)
    }
}

@Suite("Reader placeholder Back to Library (#115)")
struct ReaderPlaceholderBackTests {
    @Test("Inline strip placeholder uses the explicit Library callback")
    func inlinePlaceholderUsesCallback() {
        var callbackCount = 0
        var dismissCount = 0
        ReaderPlaceholderBack.perform(
            onBackToLibrary: { callbackCount += 1 },
            dismiss: { dismissCount += 1 }
        )
        #expect(callbackCount == 1)
        #expect(dismissCount == 0)
    }

    @Test("Presented placeholder still dismisses when no callback is provided")
    func presentedPlaceholderUsesDismiss() {
        var dismissCount = 0
        ReaderPlaceholderBack.perform(
            onBackToLibrary: nil,
            dismiss: { dismissCount += 1 }
        )
        #expect(dismissCount == 1)
    }
}
