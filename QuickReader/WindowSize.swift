import SwiftUI

// §2 window-shape authority: the size of the app **window**, measured at the
// root (`RootView`'s `GeometryReader`, outside every `NavigationStack`) and
// injected into the environment for `ReaderView`.
//
// Why: the reader's own `GeometryReader` measures its *content* geometry,
// which changes when the reader's own toolbar collapses (controls auto-hide
// while playing) — on full-height windows that tripped the §4.6 resize
// auto-pause every ~3 s: auto-hide → toolbar collapse → content-size change
// → auto-pause → toolbar returns → settle auto-resume → loop. The reader now
// reacts only to the *window* resizing (Stage Manager drag, rotation), which
// only the root can measure. A reader presented outside the app root
// (previews/tests) sees `nil` and falls back to its own geometry.

private struct QRWindowSizeKey: EnvironmentKey {
    static let defaultValue: CGSize? = nil
}

extension EnvironmentValues {
    var qrWindowSize: CGSize? {
        get { self[QRWindowSizeKey.self] }
        set { self[QRWindowSizeKey.self] = newValue }
    }
}
