import RsvpEngine
import SwiftUI
import UIKit

// Teleprompter (SPEC §6): continuous smooth scroll, current line anchored,
// speed in wpm using the same pacing average (no per-word pauses), tap =
// pause. Position shared approximately (§6) via scroll fraction ->
// character offset -> token lookup.

struct TeleprompterView: View {
    var tokens: [Token]
    var chapterIndex: Int
    var startTokenIndex: Int
    var wpm: Int
    var fontSize: CGFloat
    var onPositionApprox: (BookPosition) -> Void

    @State private var isPlaying = false

    var body: some View {
        TeleprompterScrollView(
            tokens: tokens,
            startTokenIndex: startTokenIndex,
            wpm: wpm,
            fontSize: fontSize,
            isPlaying: isPlaying,
            onTapPause: { isPlaying.toggle() },
            onPositionApproxToken: { token in
                onPositionApprox(BookPosition(chapterIndex: chapterIndex, tokenIndex: token))
            }
        )
        .overlay(alignment: .top) {
            HStack {
                Text(isPlaying ? "▶ Teleprompter" : "❚❚ Paused — tap to play")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                Spacer()
                Text("\(wpm) wpm").font(.caption).foregroundStyle(.secondary)
            }
            .padding()
        }
        .onAppear { isPlaying = true }
        .onDisappear { notifyPosition() }
    }

    private func notifyPosition() {
        onPositionApprox(BookPosition(chapterIndex: chapterIndex, tokenIndex: startTokenIndex))
    }
}

private struct TeleprompterScrollView: UIViewRepresentable {
    var tokens: [Token]
    var startTokenIndex: Int
    var wpm: Int
    var fontSize: CGFloat
    var isPlaying: Bool
    var onTapPause: () -> Void
    var onPositionApproxToken: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.showsVerticalScrollIndicator = false
        let label = UILabel()
        label.numberOfLines = 0
        label.tag = 1001
        scroll.addSubview(label)
        context.coordinator.label = label
        context.coordinator.scrollView = scroll
        scroll.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        scroll.addGestureRecognizer(tap)
        apply(to: scroll, label: label, coordinator: context.coordinator)
        return scroll
    }

    static func dismantleUIView(_ scroll: UIScrollView, coordinator: Coordinator) {
        coordinator.stopDriver()
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.parent = self
        guard let label = scroll.viewWithTag(1001) as? UILabel else { return }
        apply(to: scroll, label: label, coordinator: context.coordinator)
    }

    private func apply(to scroll: UIScrollView, label: UILabel, coordinator: Coordinator) {
        let built = ChapterTextBuilder.build(tokens: tokens)
        let signature = "\(built.text.hashValue)|\(Int(fontSize))|\(tokens.count)"
        if coordinator.signature != signature {
            coordinator.signature = signature
            coordinator.built = built
            let font = UIFont.systemFont(ofSize: fontSize)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = fontSize * 0.3
            paragraph.paragraphSpacing = fontSize * 0.6
            let attributed = NSMutableAttributedString(string: built.text)
            attributed.addAttribute(.font, value: font, range: NSRange(location: 0, length: (built.text as NSString).length))
            attributed.addAttribute(.foregroundColor, value: UIColor.label, range: NSRange(location: 0, length: (built.text as NSString).length))
            attributed.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: (built.text as NSString).length))
            label.attributedText = attributed
            label.backgroundColor = .systemBackground
            scroll.backgroundColor = .systemBackground
            // Scroll to start token approx after layout.
            DispatchQueue.main.async {
                let frac = built.ranges.isEmpty ? 0 : CGFloat(startTokenIndex) / CGFloat(max(1, built.ranges.count - 1))
                let maxY = max(0, scroll.contentSize.height - scroll.bounds.height)
                scroll.setContentOffset(CGPoint(x: 0, y: frac * maxY), animated: false)
            }
        }
        coordinator.isPlaying = isPlaying
        coordinator.wpm = wpm
        coordinator.fontSize = fontSize
        if isPlaying { coordinator.startDriver() } else { coordinator.stopDriver(); coordinator.reportPosition() }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var parent: TeleprompterScrollView
        weak var label: UILabel?
        weak var scrollView: UIScrollView?
        var built: ChapterTextBuilder.Built?
        var signature: String?
        var isPlaying = false
        var wpm = 450
        var fontSize: CGFloat = 24
        private var link: CADisplayLink?
        private var lastTime: CFTimeInterval = 0

        init(parent: TeleprompterScrollView) { self.parent = parent }

        func startDriver() {
            guard link == nil else { return }
            lastTime = CACurrentMediaTime()
            let l = CADisplayLink(target: self, selector: #selector(tick))
            l.add(to: .main, forMode: .common)
            link = l
        }
        func stopDriver() { link?.invalidate(); link = nil }

        @objc func tick() {
            guard isPlaying, let scrollView else { return }
            let now = CACurrentMediaTime()
            let dt = min(0.05, now - lastTime)
            lastTime = now
            // Average pacer equivalent (§6): words/sec × avg word advance.
            // Avg advance ≈ 0.58 × fontSize per character × ~6 chars/word.
            let wordsPerSecond = Double(wpm) / 60.0
            let pointsPerSecond = wordsPerSecond * Double(fontSize) * 0.58 * 6.0
            var offset = scrollView.contentOffset
            offset.y += CGFloat(pointsPerSecond * dt)
            let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
            if offset.y >= maxY {
                offset.y = maxY
                stopDriver()
                reportPosition()
                return
            }
            scrollView.contentOffset = offset
        }

        @objc func handleTap() {
            stopDriver()
            reportPosition()
            parent.onTapPause()
        }

        func reportPosition() {
            guard let scrollView, let built, !built.ranges.isEmpty else { return }
            let maxY = max(1.0, scrollView.contentSize.height - scrollView.bounds.height)
            let frac = Double(scrollView.contentOffset.y / maxY)
            let charOffset = Int(frac * Double(built.text.count))
            if let token = ChapterTextBuilder.tokenIndex(forCharacterOffset: charOffset, in: built) {
                parent.onPositionApproxToken(token)
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { reportPosition() }
    }
}
