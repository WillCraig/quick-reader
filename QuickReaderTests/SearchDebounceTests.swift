import Foundation
import Testing
@testable import QuickReader

// Issue #121: typed in-book search must debounce, run off the main
// actor, reuse the last result set, and drop stale in-flight work.

@Suite("Debounced search scheduling (#121)")
struct SearchDebounceTests {
    @Test("Rapid queries only perform the settled query")
    @MainActor
    func debouncesToLastQuery() async {
        let scheduler = DebouncedSearchScheduler<String>(delay: .milliseconds(40))
        let performed = Counter()
        var applied: [String] = []

        scheduler.schedule(query: "q", perform: {
            performed.increment()
            return "q"
        }, apply: { applied.append($0) })
        scheduler.schedule(query: "qu", perform: {
            performed.increment()
            return "qu"
        }, apply: { applied.append($0) })
        scheduler.schedule(query: "qui", perform: {
            performed.increment()
            return "qui"
        }, apply: { applied.append($0) })

        await waitUntil { applied == ["qui"] }
        #expect(performed.value == 1)
        #expect(applied == ["qui"])
    }

    @Test("Identical query reuses the cached result set")
    @MainActor
    func cachesIdenticalQuery() async {
        let scheduler = DebouncedSearchScheduler<String>(delay: .milliseconds(20))
        let performed = Counter()
        var applied: [String] = []

        scheduler.schedule(query: "quick", immediate: true, perform: {
            performed.increment()
            return "hits-for-quick"
        }, apply: { applied.append($0) })
        await waitUntil { applied == ["hits-for-quick"] }
        #expect(performed.value == 1)

        scheduler.schedule(query: "quick", perform: {
            performed.increment()
            return "should-not-run"
        }, apply: { applied.append($0) })
        await waitUntil { applied.count == 2 }
        #expect(performed.value == 1)
        #expect(applied == ["hits-for-quick", "hits-for-quick"])
    }

    @Test("Cancel drops in-flight results so they cannot land")
    @MainActor
    func cancelDropsInFlightResults() async {
        let scheduler = DebouncedSearchScheduler<String>(delay: .zero)
        var applied: [String] = []

        scheduler.schedule(query: "slow", immediate: true, perform: {
            try? await Task.sleep(for: .milliseconds(80))
            return "slow"
        }, apply: { applied.append($0) })
        try? await Task.sleep(for: .milliseconds(10))
        scheduler.cancel()
        try? await Task.sleep(for: .milliseconds(120))
        #expect(applied.isEmpty)
    }

    @Test("A newer query wins over a slower in-flight search")
    @MainActor
    func newerQueryDropsStaleResults() async {
        let scheduler = DebouncedSearchScheduler<String>(delay: .zero)
        var applied: [String] = []

        scheduler.schedule(query: "old", immediate: true, perform: {
            try? await Task.sleep(for: .milliseconds(80))
            return "old"
        }, apply: { applied.append($0) })
        scheduler.schedule(query: "new", immediate: true, perform: {
            "new"
        }, apply: { applied.append($0) })

        await waitUntil { applied.contains("new") }
        try? await Task.sleep(for: .milliseconds(120))
        #expect(applied == ["new"])
    }

    @Test("Immediate schedule skips the debounce delay")
    @MainActor
    func immediateSkipsDebounce() async {
        let scheduler = DebouncedSearchScheduler<String>(delay: .milliseconds(400))
        var applied: String?

        scheduler.schedule(query: "go", immediate: true, perform: {
            "go"
        }, apply: { applied = $0 })

        await waitUntil(timeout: .milliseconds(150)) { applied == "go" }
        #expect(applied == "go")
    }

    @Test("Search work runs off the main thread")
    @MainActor
    func performRunsOffMainThread() async {
        let scheduler = DebouncedSearchScheduler<Bool>(delay: .zero)
        var ranOnMain: Bool?

        scheduler.schedule(query: "quick", immediate: true, perform: {
            currentlyOnMainThread()
        }, apply: { ranOnMain = $0 })

        await waitUntil { ranOnMain != nil }
        #expect(ranOnMain == false)
    }
}

/// `Thread.isMainThread` is unavailable from async contexts on this SDK.
private func currentlyOnMainThread() -> Bool {
    Thread.isMainThread
}

/// Mutable counter so `@Sendable` perform closures can record calls
/// without capturing a local `var` (Swift 6).
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }
    func increment() {
        lock.lock(); count += 1; lock.unlock()
    }
}

@MainActor
private func waitUntil(timeout: Duration = .seconds(1), _ condition: @escaping () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
}
