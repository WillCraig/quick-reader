import Foundation
import WidgetKit

/// Timeline entry rendered by the resume widget. Shared with the widget
/// unit-test target, which cannot link the `.appex` module (#155).
struct ResumeEntry: TimelineEntry {
    let date: Date
    let snapshot: ResumeSnapshot?
    let emptyState: ResumeWidgetEmptyState
}
