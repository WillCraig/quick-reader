import Foundation

/// Debounced, cancellable, cached search runner (issue #121).
///
/// Typed queries wait `delay` before `perform` runs off the main actor.
/// An identical query reuses the last result set. A newer query or
/// `cancel()` bumps the generation so a slower in-flight search cannot
/// apply after the query has already changed.
@MainActor
final class DebouncedSearchScheduler<Result: Sendable> {
    /// Default typing pause before a search runs.
    static var defaultDelay: Duration { .milliseconds(250) }

    let delay: Duration
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var cachedQuery: String?
    private var cachedResult: Result?

    init(delay: Duration = DebouncedSearchScheduler.defaultDelay) {
        self.delay = delay
    }

    /// Drops any pending debounce or in-flight search. Cached results stay.
    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
    }

    /// Forgets the cached query/result pair (for example after the index reloads).
    func invalidateCache() {
        cachedQuery = nil
        cachedResult = nil
    }

    /// Schedules `perform` for `query`. `immediate` skips the debounce
    /// (submit). Cache hits apply at once and do not recompute.
    func schedule(
        query: String,
        immediate: Bool = false,
        perform: @escaping @Sendable () async -> Result,
        apply: @escaping @MainActor (Result) -> Void
    ) {
        if cachedQuery == query, let cachedResult {
            cancel()
            apply(cachedResult)
            return
        }

        cancel()
        let token = generation
        let delay = self.delay
        task = Task { @MainActor in
            if !immediate, delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, token == self.generation else { return }

            let result = await Task.detached(priority: .userInitiated) {
                await perform()
            }.value

            guard !Task.isCancelled, token == self.generation else { return }
            self.cachedQuery = query
            self.cachedResult = result
            apply(result)
        }
    }
}
