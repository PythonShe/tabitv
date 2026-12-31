import AppKit
import Testing
@testable import TabiCatalog

/// Measures the main thread with a list as big as they come. Off by default:
/// `TABI_STRESS=1 apps/macos/test.sh`.
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TABI_STRESS"] == "1")) struct ScrollLab {
    /// One step of scrolling per 120 Hz frame, and how long each kept the main
    /// thread. Gaps between steps show what else held it up.
    private func scroll(_ name: String, _ stand: Stand, _ view: NSScrollView, by step: CGPoint, frames: Int, while condition: () -> Bool = { true }) async -> (worst: Double, late: Int) {
        var work: [Double] = [], gaps: [Double] = [], origin = view.contentView.bounds.origin, last = ProcessInfo.processInfo.systemUptime
        let low = origin
        var direction: CGFloat = 1
        while work.count < frames, condition() {
            try? await Task.sleep(for: .microseconds(7000))
            let start = ProcessInfo.processInfo.systemUptime
            gaps.append(start - last)
            origin.x += step.x * direction
            origin.y += step.y * direction
            let limit = (view.documentView?.frame.size).map { CGPoint(x: $0.width - view.contentSize.width, y: $0.height - view.contentSize.height) } ?? .zero
            if origin.x > limit.x && step.x > 0 || origin.y > limit.y && step.y > 0 || origin.x < low.x || origin.y < low.y { direction = -direction }
            view.contentView.scroll(to: origin)
            view.reflectScrolledClipView(view.contentView)
            stand.window.window?.layoutIfNeeded()
            stand.window.window?.displayIfNeeded()
            CATransaction.flush()
            last = ProcessInfo.processInfo.systemUptime
            work.append(last - start)
        }
        work.sort()
        gaps.sort()
        let late = work.count { $0 > 1 / 120.0 }
        let text = String(format: "%@: %d frames, median %.2f ms, 99%% %.2f, worst %.2f, over 8.3 ms: %d, longest gap %.1f ms", name, work.count, work[work.count / 2] * 1000, work[work.count * 99 / 100] * 1000, work.last! * 1000, late, gaps.last! * 1000)
        FileHandle.standardError.write(Data(("✔ LAB " + text + "\n").utf8))
        return (work.last!, late)
    }

    @Test func fiftyThousandChannels() async throws {
        let stand = try await Stand(), root = stand.server.root
        var text = "#EXTM3U url-tvg=\"\(root.absoluteString)/guide.xml\"\n"
        for i in 0 ..< 50_000 { text += "#EXTINF:-1 tvg-id=\"c\(i % 16)\" tvg-chno=\"\(i + 1)\" tvg-logo=\"\(root.absoluteString)/logo/\(i % 16).png?\(i)\" group-title=\"Group \(i / 500)\",チャンネル \(i)\nhttp://127.0.0.1:9/\(i).ts\n" }
        let list = text, guide = Provider.guide()
        let logo = Provider.image("テ", CGSize(width: 320, height: 180), hue: 0.4)
        stand.server.answer { path, _ in
            switch path {
            case "/big.m3u": .init(list)
            case "/guide.xml": .init(guide)
            default: .init(data: logo)
            }
        }
        let session = stand.session
        let source = try await session.catalog.add(Source(kind: .playlist, name: "Big", url: root.absoluteString + "/big.m3u"))
        try await session.refresher.refresh(source.id)
        #expect(await stand.wait(20) { session.channels.count == 50_000 })
        await stand.settle(1)
        let table = try #require(stand.list.flatMap { stand.find(NSTableView.self, in: $0.view) }), view = try #require(table.enclosingScrollView)
        _ = await scroll("list, slow", stand, view, by: CGPoint(x: 0, y: 12), frames: 600)
        _ = await scroll("list, fast", stand, view, by: CGPoint(x: 0, y: 700), frames: 600)
        var isDone = false
        Task { try? await session.refresher.refresh(source.id); isDone = true }
        _ = await scroll("list, fast, during an import", stand, view, by: CGPoint(x: 0, y: 700), frames: 6000) { !isDone }

        session.show(.guide)
        await stand.settle(2)
        let grid = try #require(stand.find(GuideGridView.self)), guideView = try #require(grid.enclosingScrollView)
        _ = await scroll("guide, across", stand, guideView, by: CGPoint(x: 40, y: 0), frames: 600)
        _ = await scroll("guide, across, fast", stand, guideView, by: CGPoint(x: 900, y: 0), frames: 600)
        _ = await scroll("guide, down", stand, guideView, by: CGPoint(x: 0, y: 30), frames: 600)
        await stand.close()
    }
}
