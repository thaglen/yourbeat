import Foundation
import SwiftUI

/// The app's version, as shown at the bottom of the song list.
enum AppVersion {
    static var text: String {
        let i = Bundle.main.infoDictionary
        let v = i?["CFBundleShortVersionString"] as? String ?? "?"
        let b = i?["CFBundleVersion"] as? String ?? "?"
        return "Version \(v) (build \(b))"
    }
}

/// A plain-text log of the last split, written line by line so it survives iOS stopping the app.
enum SplitLog {
    static var url: URL { Paths.documents.appendingPathComponent("Last split log.txt") }
    private static let lock = NSLock()
    private static var t0 = Date()

    static func begin(_ lines: [String]) {
        lock.lock(); defer { lock.unlock() }
        t0 = Date()
        let head = lines.joined(separator: "\n") + "\n"
        try? head.data(using: .utf8)?.write(to: url)
    }

    /// Appends a line with the time since the start and the app's memory use.
    static func add(_ text: String) {
        let used = yb_memory_footprint() / 1_048_576
        let free = yb_available_memory() / 1_048_576
        lock.lock(); defer { lock.unlock() }
        let line = String(format: "%7.1f s  %5llu MB used  %5llu MB free  ", Date().timeIntervalSince(t0), used, free) + text + "\n"
        guard let data = line.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    static var text: String? { try? String(contentsOf: url, encoding: .utf8) }

    static var deviceModel: String {
        var u = utsname(); uname(&u)
        return withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
    }

    static func header(spec: ModelSpec, songName: String, seconds: Double) -> [String] {
        let p = ProcessInfo.processInfo
        return [
            "YourBeat split log",
            "\(AppVersion.text)",
            "Device \(deviceModel), iOS \(p.operatingSystemVersionString), \(p.physicalMemory / 1_048_576) MB RAM, \(p.activeProcessorCount) cores",
            "Started \(Date().formatted(date: .abbreviated, time: .standard))",
            "Song \"\(songName)\", \(formatTime(seconds))",
            "Model \(spec.file) (\(spec.label))",
            "",
        ]
    }
}

struct SplitLogView: View {
    @State private var text = SplitLog.text
    var body: some View {
        ScrollView {
            Text(text ?? "No split has been run yet.")
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("Last split log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if text != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: SplitLog.url) { Image(systemName: "square.and.arrow.up") }
                }
            }
        }
        .onAppear { text = SplitLog.text }
    }
}
