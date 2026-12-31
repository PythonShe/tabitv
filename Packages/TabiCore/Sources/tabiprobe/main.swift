import Foundation
import TabiPlayback

// Plays a stream without a window and prints what the engine does. Addresses
// carry logins and arguments are visible to every process, so an address is
// read from standard input: its first line, then one `Header=value` per line.
// TABI_HEIGHT=2160 also draws the pictures as a window that tall would, and
// TABI_SMOOTH=1 turns smooth motion on.
let args = CommandLine.arguments
guard args.count >= 2, let seconds = Double(args[1]) else {
    print("usage: tabiprobe <seconds> [media-file] < address.txt")
    exit(2)
}
let request: StreamRequest
if args.count > 2 {
    guard !args[2].contains("://") else {
        print("pass an address on standard input")
        exit(2)
    }
    request = StreamRequest(url: URL(filePath: args[2]))
} else {
    var headers: [String: String] = [:]
    guard let line = readLine(), let url = URL(string: line, encodingInvalidCharacters: true) else { exit(2) }
    while let header = readLine() {
        if let i = header.firstIndex(of: "=") { headers[String(header[..<i])] = String(header[header.index(after: i)...]) }
    }
    request = StreamRequest(url: url, headers: headers)
}
let height = ProcessInfo.processInfo.environment["TABI_HEIGHT"].flatMap { Int($0) }
await HeadlessProbe.run(Player.Item(request), seconds: seconds, height: height,
                        smooth: ProcessInfo.processInfo.environment["TABI_SMOOTH"] != nil) { print($0) }
