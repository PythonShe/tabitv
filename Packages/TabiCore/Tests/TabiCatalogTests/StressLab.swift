import Foundation
import GRDB
import Testing
@testable import TabiCatalog

/// Measures the catalog on real lists. Runs only when asked:
/// `TABI_STRESS=playlist:guide[:guide] swift test --filter StressLab`
@Suite(.enabled(if: ProcessInfo.processInfo.environment["TABI_STRESS"] != nil)) struct StressLab {
    @Test func measure() async throws {
        let files = ProcessInfo.processInfo.environment["TABI_STRESS"]!.split(separator: ":").map { URL(filePath: String($0)) }
        let box = try Box(), catalog = box.catalog, clock = ContinuousClock()
        let source = try await catalog.add(Source(kind: .playlist, name: "s", url: files[0].absoluteString))
        func time<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
            let begin = clock.now
            defer { print("\(name): \((clock.now - begin) / .milliseconds(1)) ms") }
            return try await body()
        }
        let importing = Importer(catalog: catalog, source: source)
        let data = try Data(contentsOf: files[0])
        try await time("playlist") { try await importing.playlist(data) }
        for file in files.dropFirst() {
            let data = try Data(contentsOf: file)
            let current = try #require(try await catalog.source(source.id))
            do { try await time("guide \(file.lastPathComponent)") { try await Importer(catalog: catalog, source: current).guide(data) } } catch { print("guide failed: \(error)") }
        }
        let all = try await time("all channels") { try await catalog.channels(in: .all) }
        let counts = try await catalog.pool.read { db in
            try ["guideChannel", "programme", "movie", "series"].map { "\($0) \(try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? 0)" }
        }
        print("channels \(all.count), with guide \(all.filter(\.hasGuide).count), \(counts.joined(separator: ", "))")
        _ = try await time("groups") { try await catalog.groups() }
        let guided = Array(all.filter(\.hasGuide).prefix(20).map(\.id))
        let on = try await time("now and next, 20 rows") { try await catalog.nowAndNext(guided) }
        for channel in all.filter(\.hasGuide).prefix(12) { print("  \(channel.name) | \(on[channel.id]?.now?.title ?? "-") | \(on[channel.id]?.next?.title ?? "-")") }
        _ = try await time("a day, 20 channels") { try await catalog.programmes(guided, from: .now.addingTimeInterval(-43200), to: .now.addingTimeInterval(43200)) }
        for text in ["n", "nhk", "ニュース", "zzzz"] {
            let r = try await time("search \(text)") { try await catalog.search(text) }
            print("  \(r.channels.count) channels, \(r.broadcasts.count) broadcasts")
        }
        print("without guide:", all.filter { !$0.hasGuide }.prefix(15).map(\.name))
    }
}
