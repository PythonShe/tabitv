import Foundation
import TabiPlayback

// Plays a stream without a window and prints what the engine does. For
// checking real sources: tabiprobe <seconds> <url-file-or-url>
let args = CommandLine.arguments
guard args.count >= 3, let seconds = Double(args[1]) else {
    print("usage: tabiprobe <seconds> <url> [header=value ...]")
    exit(2)
}
let url = URL(string: args[2]).flatMap { $0.scheme == nil ? nil : $0 } ?? URL(filePath: args[2])
let headers = Dictionary(args.dropFirst(3).compactMap { arg -> (String, String)? in
    guard let i = arg.firstIndex(of: "=") else { return nil }
    return (String(arg[..<i]), String(arg[arg.index(after: i)...]))
}, uniquingKeysWith: { $1 })
await HeadlessProbe.run(Player.Item(StreamRequest(url: url, headers: headers)), seconds: seconds) { print($0) }
