import AppKit
import Testing
@testable import TabiCatalog
@testable import TabiPlayback

/// Goes through a real list the way somebody looking for something to watch
/// would. Off by default: `TABI_LIST=<address> apps/macos/test.sh`.
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TABI_LIST"]?.isEmpty == false)) struct RealLab {
    private func say(_ text: String) { FileHandle.standardError.write(Data(("✔ LAB " + text + "\n").utf8)) }

    @Test func everyChannel() async throws {
        let environment = ProcessInfo.processInfo.environment
        let guide = environment["TABI_GUIDE"].flatMap { $0.isEmpty ? nil : $0 }
        let begin = ProcessInfo.processInfo.systemUptime
        let stand = try await Stand { _ in Source(kind: .playlist, name: "Real", url: environment["TABI_LIST"]!, customGuideURL: guide) }
        let session = stand.session
        say(String(format: "%d channels, %d groups, %d with a guide, %.1f s", session.channels.count, session.groups.count, session.channels.count { $0.hasGuide }, ProcessInfo.processInfo.systemUptime - begin))
        var played = 0
        for channel in session.channels.prefix(Int(environment["TABI_COUNT"] ?? "") ?? 40) {
            let start = ProcessInfo.processInfo.systemUptime
            session.play(channel, at: .now)
            _ = await stand.wait(12) { if case .failed = session.state { true } else { session.state == .playing } }
            let took = ProcessInfo.processInfo.systemUptime - start
            if session.state == .playing { played += 1; await stand.settle(3) }
            let s = session.player.stats
            say(String(format: "%@: %@ after %.1f s, %@ %dx%d%@ stalls %d %@", channel.name, "\(session.state)", took, "\(s.engine)", s.width, s.height, s.isInterlaced ? "i" : "p", s.stalls, session.programme?.title ?? "-"))
        }
        say("\(played) played")
        session.show(.guide)
        await stand.settle(2)
        await stand.shoot("real-guide")
        await stand.close()
    }
}
