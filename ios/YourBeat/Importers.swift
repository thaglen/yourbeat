import AVFoundation
import MediaPlayer
import SwiftUI
import UIKit

/// Records through the microphone ("listen and record").
@MainActor
final class MicRecorder: ObservableObject {
    @Published var isRecording = false
    @Published var level: Float = 0
    @Published var elapsed: Double = 0
    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private(set) var url: URL?

    func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func start() throws {
        PlayerEngine.activateSession(record: true)
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("rec-\(UUID().uuidString).caf")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: kSampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let r = try AVAudioRecorder(url: u, settings: settings)
        r.isMeteringEnabled = true
        guard r.record() else { throw AudioFileError.readFailed("the microphone couldn't start") }
        recorder = r; url = u; isRecording = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let r = self.recorder else { return }
                r.updateMeters()
                self.level = pow(10, r.peakPower(forChannel: 0) / 20)
                self.elapsed = r.currentTime
            }
        }
    }

    func stop() -> URL? {
        recorder?.stop(); recorder = nil
        timer?.invalidate(); timer = nil
        isRecording = false
        PlayerEngine.activateSession()
        return url
    }
}

/// Picks songs from the Music library. Only DRM-free items (iTunes purchases, synced files) can be read.
struct MusicPicker: UIViewControllerRepresentable {
    var onPick: (MPMediaItem?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> MPMediaPickerController {
        let p = MPMediaPickerController(mediaTypes: .music)
        p.allowsPickingMultipleItems = false
        p.showsCloudItems = false
        p.prompt = "Pick a song you own (Apple Music streaming songs can't be used)"
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ uiViewController: MPMediaPickerController, context: Context) {}

    final class Coordinator: NSObject, MPMediaPickerControllerDelegate {
        let onPick: (MPMediaItem?) -> Void
        init(onPick: @escaping (MPMediaItem?) -> Void) { self.onPick = onPick }
        func mediaPicker(_ mediaPicker: MPMediaPickerController, didPickMediaItems collection: MPMediaItemCollection) {
            onPick(collection.items.first)
        }
        func mediaPickerDidCancel(_ mediaPicker: MPMediaPickerController) { onPick(nil) }
    }
}

/// Share sheet for exporting stem packs.
struct ShareSheet: UIViewControllerRepresentable {
    var items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
