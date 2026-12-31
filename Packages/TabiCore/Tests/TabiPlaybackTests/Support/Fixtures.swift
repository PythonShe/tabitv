import Foundation

/// Generated streams, made once per machine with the ffmpeg command line
/// tool. Real broadcasts never go into the repo.
enum Fixtures {
    static let directory: URL = {
        let url = FileManager.default.temporaryDirectory.appending(path: "tabitv-fixtures-3")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static let lock = NSLock()

    static func make(_ name: String, _ arguments: [String]) throws -> URL {
        let url = directory.appending(path: name)
        return try lock.withLock {
            if FileManager.default.fileExists(atPath: url.path) { return url }
            let partial = directory.appending(path: "partial-\(name)")
            let process = Process()
            process.executableURL = URL(filePath: ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/opt/homebrew/bin/ffmpeg")
            process.arguments = ["-y", "-v", "error"] + arguments + [partial.path]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
            try FileManager.default.moveItem(at: partial, to: url)
            return url
        }
    }

    private static func ts(size: String = "640x360", seconds: Int, offset: Double = 0, tone: Int = 440) -> [String] {
        ["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=30000/1001", "-f", "lavfi", "-i", "sine=frequency=\(tone):sample_rate=48000",
         "-t", "\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-g", "15", "-bf", "0", "-b:v", "2M", "-pix_fmt", "yuv420p",
         "-c:a", "aac", "-ac", "2", "-output_ts_offset", "\(offset)", "-f", "mpegts"]
    }

    /// Progressive H.264 with a keyframe every half second.
    static func live() throws -> Data { try Data(contentsOf: make("live.ts", ts(seconds: 40))) }
    /// The same encoder settings with timestamps from another day.
    static func later() throws -> Data { try Data(contentsOf: make("later.ts", ts(seconds: 10, offset: 50_000))) }
    static func large() throws -> Data { try Data(contentsOf: make("large.ts", ts(size: "1280x720", seconds: 10, offset: 5))) }
    static func small() throws -> Data { try Data(contentsOf: make("small.ts", ts(seconds: 5))) }

    static func movie() throws -> URL {
        try make("movie.mp4", ["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24", "-f", "lavfi", "-i", "sine=frequency=300:sample_rate=48000",
                               "-t", "30", "-c:v", "libx264", "-preset", "ultrafast", "-g", "48", "-pix_fmt", "yuv420p", "-c:a", "aac",
                               "-movflags", "+faststart"])
    }

    /// Eight seconds of sound before the first picture.
    static func latePicture() throws -> Data {
        try Data(contentsOf: make("late-picture.ts", ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-itsoffset", "8", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30000/1001",
                                                      "-map", "1:v", "-map", "0:a", "-t", "30", "-c:v", "libx264", "-preset", "ultrafast", "-g", "15", "-bf", "0", "-b:v", "1M", "-pix_fmt", "yuv420p",
                                                      "-c:a", "aac", "-b:a", "128k", "-f", "mpegts"]))
    }

    static func radio() throws -> Data {
        try Data(contentsOf: make("radio.ts", ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "20", "-c:a", "aac", "-ac", "2", "-f", "mpegts"]))
    }

    static func bilingualMovie() throws -> URL {
        try make("bilingual.mkv", ["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24", "-f", "lavfi", "-i", "sine=frequency=300:sample_rate=48000",
                                   "-f", "lavfi", "-i", "sine=frequency=600:sample_rate=48000", "-map", "0", "-map", "1", "-map", "2", "-t", "30",
                                   "-c:v", "libx264", "-preset", "ultrafast", "-g", "48", "-pix_fmt", "yuv420p", "-c:a", "pcm_s16le"])
    }

    /// Two-second segments of the live stream.
    static func segments() throws -> [Data] {
        let whole = try make("live.ts", ts(seconds: 40))
        let folder = directory.appending(path: "segments")
        if !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try make("segments.m3u8", ["-i", whole.path, "-c", "copy", "-f", "hls", "-hls_time", "2", "-hls_list_size", "0",
                                           "-hls_segment_filename", folder.appending(path: "%02d.ts").path])
        }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }.map { try Data(contentsOf: $0) }
    }

    static func film24() throws -> URL { try raw("film24.nv12", rate: "24000/1001", filter: "null", frames: 24) }
    static func filmTelecined() throws -> URL {
        try raw("film60i.nv12", rate: "24000/1001", filter: "telecine=first_field=top:pattern=23", frames: 30)
    }
    static func video60() throws -> URL { try raw("video60.nv12", rate: "60000/1001", filter: "null", frames: 32) }
    static func video60i() throws -> URL {
        try raw("video60i.nv12", rate: "60000/1001", filter: "tinterlace=mode=interleave_top:flags=0,setfield=tff", frames: 16)
    }

    private static func raw(_ name: String, rate: String, filter: String, frames: Int) throws -> URL {
        // A steady pan over fine detail, which is what combing shows on.
        let source = "testsrc2=size=1440x1080:rate=\(rate),crop=1400:1080:20*(1+sin(n/7)):0,scale=1440:1080:flags=bicubic,gblur=sigma=0.8"
        return try make(name, ["-f", "lavfi", "-i", source, "-vf", filter + ",format=nv12", "-frames:v", "\(frames)", "-f", "rawvideo"])
    }

    /// 60i MPEG-2 the way ISDB sends it, for the whole engine.
    static func broadcast() throws -> URL {
        try make("broadcast.ts", ["-f", "lavfi", "-i", "testsrc2=size=1440x1080:rate=60000/1001", "-f", "lavfi", "-i", "sine=frequency=500:sample_rate=48000",
                                  "-t", "8", "-vf", "tinterlace=mode=interleave_top,setfield=tff,setsar=4/3", "-c:v", "mpeg2video", "-b:v", "14M",
                                  "-maxrate", "18M", "-bufsize", "9M", "-flags", "+ildct+ilme", "-g", "15", "-bf", "2",
                                  "-pix_fmt", "yuv420p", "-c:a", "aac", "-f", "mpegts"])
    }
}
