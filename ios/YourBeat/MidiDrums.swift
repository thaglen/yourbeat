import AVFoundation
import CoreMIDI
import SwiftUI

/// Hits from an electronic kit plugged in over USB. Every hit arrives with its drum and the moment it was struck, so nothing
/// has to be worked out from sound.
@MainActor
final class MidiDrums: ObservableObject {
    static let shared = MidiDrums()

    struct Hit: Equatable { var host: Double; var note: Int; var velocity: Int }

    /// Names of the connected kits; empty when there's none.
    @Published private(set) var kits: [String] = []
    /// The newest hit, for the screen where you check your kit.
    @Published private(set) var latest: Hit?
    /// Pads you've assigned yourself: MIDI note to drum.
    @Published private(set) var custom: [Int: Drum] = [:]
    /// Called for each hit, on the main thread.
    var onHit: ((Hit) -> Void)?

    var isConnected: Bool { !kits.isEmpty }

    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var started = false
    private var connected: Set<MIDIEndpointRef> = []
    private static let key = "midiDrumPads"

    init() {
        let saved = UserDefaults.standard.dictionary(forKey: MidiDrums.key) as? [String: Int] ?? [:]
        for (n, d) in saved { if let n = Int(n), let d = Drum(rawValue: d) { custom[n] = d } }
    }

    func start() {
        guard !started else { refresh(); return }
        // CoreMIDI calls these blocks on its own threads, so hop to the main one
        let changed: @Sendable (UnsafePointer<MIDINotification>) -> Void = { _ in Task { @MainActor in MidiDrums.shared.refresh() } }
        guard MIDIClientCreateWithBlock("YourBeat" as CFString, &client, changed) == noErr else { return }
        let received: @Sendable (UnsafePointer<MIDIEventList>, UnsafeMutableRawPointer?) -> Void = { list, _ in
            let hits = MidiDrums.hits(in: list)
            if !hits.isEmpty { DispatchQueue.main.async { MainActor.assumeIsolated { MidiDrums.shared.take(hits) } } }
        }
        guard MIDIInputPortCreateWithProtocol(client, "Drums" as CFString, ._1_0, &port, received) == noErr else { return }
        started = true
        refresh()
    }

    private func refresh() {
        var names: [String] = [], now: Set<MIDIEndpointRef> = []
        for i in 0..<MIDIGetNumberOfSources() {
            let s = MIDIGetSource(i)
            var offline: Int32 = 0
            MIDIObjectGetIntegerProperty(s, kMIDIPropertyOffline, &offline)
            var ref: Unmanaged<CFString>?
            MIDIObjectGetStringProperty(s, kMIDIPropertyDisplayName, &ref)
            let name = (ref?.takeRetainedValue() as String?) ?? "MIDI drums"
            // iOS always lists its own network session, which isn't a kit
            guard offline == 0, !name.hasPrefix("Network"), !name.hasPrefix("Session") else { continue }
            now.insert(s)
            if !connected.contains(s) { MIDIPortConnectSource(port, s, nil) }
            names.append(name)
        }
        connected = now
        if names != kits { kits = names }
    }

    private func take(_ hits: [Hit]) {
        for h in hits { latest = h; onHit?(h) }
    }

    nonisolated private static func hits(in list: UnsafePointer<MIDIEventList>) -> [Hit] {
        var out: [Hit] = []
        for packet in list.unsafeSequence() {
            let stamp = packet.pointee.timeStamp
            let host = stamp == 0 ? PlayerEngine.nowSec : AVAudioTime.seconds(forHostTime: stamp)
            for word in packet.words() {
                if let n = noteOn(word) { out.append(Hit(host: host, note: n.note, velocity: n.velocity)) }
            }
        }
        return out
    }

    /// The note and strength in a MIDI 1.0 "note on" message, or nil for anything else. No strength means the note ended.
    nonisolated static func noteOn(_ word: UInt32) -> (note: Int, velocity: Int)? {
        guard word >> 28 == 2, (word >> 20) & 0xf == 9, word & 0x7f > 0 else { return nil }
        return (Int((word >> 8) & 0x7f), Int(word & 0x7f))
    }

    // MARK: - which pad is which drum

    func drum(for note: Int) -> Drum? { custom[note] ?? MidiDrums.usual(note) }

    func assign(_ drum: Drum, to note: Int) {
        custom[note] = drum
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: custom.map { (String($0.key), $0.value.rawValue) }), forKey: MidiDrums.key)
    }

    /// The numbers nearly every electronic kit uses (General MIDI, plus the usual rims and hi-hat edges).
    nonisolated static func usual(_ note: Int) -> Drum? {
        switch note {
        case 35, 36: return .kick
        case 37...40: return .snare
        case 41, 43, 58: return .floorTom
        case 45, 47: return .midTom
        case 48, 50: return .highTom
        case 22, 42, 51, 53, 59: return .closedHat   // the ride plays the notes in the hi-hat lane
        case 26, 46: return .openHat
        case 49, 52, 55, 57: return .crash
        default: return nil                          // 44 is the hi-hat pedal closing, which isn't written in the notes
        }
    }
}

extension Drum: CaseIterable {
    static var allCases: [Drum] { [.kick, .snare, .closedHat, .openHat, .crash, .highTom, .midTom, .floorTom] }
    var name: String {
        switch self {
        case .kick: return "Kick"
        case .snare: return "Snare"
        case .closedHat: return "Hi-hat or ride"
        case .openHat: return "Open hi-hat"
        case .crash: return "Crash"
        case .highTom: return "High tom"
        case .midTom: return "Middle tom"
        case .floorTom: return "Floor tom"
        }
    }
}

/// Drum Hero settings: timing, how the notes fall, and the kit.
struct DrumHeroSettings: View {
    @ObservedObject private var midi = MidiDrums.shared
    @Binding var offsetMs: Int
    @AppStorage("heroAhead") private var ahead = 2.0
    @AppStorage("heroLeftHanded") private var leftHanded = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if midi.isConnected {
                        Label("Connected: \(midi.kits.joined(separator: ", "))", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        if let h = midi.latest {
                            Picker("Pad you just hit (\(h.note))", selection: Binding(get: { midi.drum(for: h.note) }, set: { if let d = $0 { midi.assign(d, to: h.note) } })) {
                                Text("Not used").tag(Drum?.none)
                                ForEach(Drum.allCases, id: \.self) { Text($0.name).tag(Drum?.some($0)) }
                            }
                        } else {
                            Text("Hit any pad to check that it's the right drum.").foregroundStyle(.secondary)
                        }
                    } else {
                        Label("No kit plugged in, so the mic listens", systemImage: "mic.fill")
                    }
                } header: { Text("Your kit") } footer: {
                    Text(midi.isConnected ? "If a pad shows the wrong drum, pick the right one here."
                         : "With an electronic kit, run a USB cable from its USB COMPUTER or USB MIDI port to the iPhone. Every hit is then recognized exactly, without the mic.")
                }
                Section {
                    Stepper("Sound delay: \(offsetMs) ms", value: $offsetMs, in: -300...500, step: 10)
                } header: { Text("Timing") } footer: {
                    Text("Watch and listen to a song. If the notes reach the bar before you hear them, raise this until they line up. Bluetooth speakers and kits often need 50 to 250 ms. It counts for your score too.")
                }
                Section("Notes") {
                    Picker("Notes fall", selection: $ahead) {
                        Text("Slowly").tag(3.0)
                        Text("Normally").tag(2.0)
                        Text("Fast").tag(1.3)
                    }
                    Toggle("Left-handed kit", isOn: $leftHanded)
                }
            }
            .navigationTitle("Drum Hero settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}
