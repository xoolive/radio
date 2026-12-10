import Desperado
import SwiftUI

/// What a recording's name says, read for people: its band, its DAB channel
/// or its frequency, the place (`…_12A_toulouse.iq`), a note left after it
/// (`accent_issue_0xF20C`), and its folder, shortened.
@MainActor
struct RecordingName {
    let band: RadioModel.Band
    /// "12A", or "106.1 MHz".
    let station: String
    /// "Toulouse".
    let place: String?
    /// "accent issue 0xF20C".
    let note: String?
    let start: Date?
    let folder: String
    let inCloud: Bool
    let info: CaptureInfo?

    init(_ url: URL) {
        info = captureInfo(path: url.path)
        let hz = info?.centerHz ?? 0
        band = RadioModel.Band(centerHz: hz)
        start = info?.start.map(Date.init(timeIntervalSince1970:))

        // The words the name has after what the decoders read in it.
        var stem = url.lastPathComponent
        for suffix in [".zst", ".ZST"] where stem.hasSuffix(suffix) { stem.removeLast(suffix.count) }
        stem = (stem as NSString).deletingPathExtension
        let channels = Set(RadioModel.dabChannels.map(\.name))
        let known: Set<String> = ["gqrx", "rtlsdr", "airspy", "iq", "sdruno", "dabradio", "fmradio",
                                  "fc", "cf32", "cu8", "cs8", "cs16"]
        var channel: String?
        var words: [String] = []
        for token in stem.split(separator: "_").map(String.init) {
            if channels.contains(token.uppercased()) { channel = token.uppercased(); continue }
            if known.contains(token.lowercased()) || token.allSatisfy(\.isNumber) { continue }
            words.append(token)
        }
        // The place: the first word, if a plain one.
        if let first = words.first, first.allSatisfy(\.isLetter) {
            // A short one is an initialism (uk).
            place = first.count <= 3 ? first.uppercased() : first.prefix(1).uppercased() + first.dropFirst()
            words.removeFirst()
        } else {
            place = nil
        }
        note = words.isEmpty ? nil : words.joined(separator: " ")

        if band == .dab, let channel {
            station = channel
        } else if band == .dab, let near = RadioModel.dabChannel(near: hz), abs(near.frequencyHz - hz) < 1_000,
                  (info?.sampleRate ?? 0) <= 3_000_000 {
            station = near.name
        } else {
            station = String(format: hz >= 1e9 ? "%.3f GHz" : "%.1f MHz", hz >= 1e9 ? hz / 1e9 : hz / 1e6)
        }

        // The folder's own name (decode_dab), and whether it is in iCloud.
        let directory = url.deletingLastPathComponent()
        let cloud = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Mobile Documents/com~apple~CloudDocs"
        inCloud = directory.path.hasPrefix(cloud)
        folder = directory.path == cloud ? "" : directory.lastPathComponent
    }

    var bandName: String {
        switch band {
        case .fm: "FM"
        case .dab: "DAB"
        case .other: "IQ"
        }
    }
}

/// A recording in the sidebar: badges (band, channel or frequency, place),
/// then its folder and when it was recorded.
struct RecordingRow: View {
    let url: URL

    var body: some View {
        let name = RecordingName(url)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Badge(text: name.bandName, tint: name.band == .dab ? .blue : name.band == .fm ? .orange : .gray, strong: true)
                Badge(text: name.station, tint: .gray)
                if let place = name.place { Badge(text: place, tint: .green) }
                if let note = name.note {
                    Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }
            }
            HStack(spacing: 4) {
                Image(systemName: RadioModel.isInCloudOnly(url) ? "icloud.and.arrow.down" : name.inCloud ? "icloud" : "folder")
                Text(name.inCloud ? (name.folder.isEmpty ? "iCloud" : "iCloud › " + name.folder) : name.folder)
                    .lineLimit(1).truncationMode(.middle)
                if let start = name.start {
                    Text("·")
                    Text(start.formatted(date: .numeric, time: .shortened)).monospacedDigit().lineLimit(1).layoutPriority(1)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .help(help(name))
    }

    private func help(_ name: RecordingName) -> String {
        var text = url.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
        if let info = name.info {
            text += String(format: "\n%.3f MHz · %@ MS/s · %@", info.centerHz / 1e6, megasamples(info.sampleRate), info.format)
        }
        if RadioModel.isInCloudOnly(url) { text += "\nIn iCloud only: downloaded when played" }
        return text
    }
}

/// A small rounded label.
struct Badge: View {
    let text: String
    let tint: Color
    var strong = false

    var body: some View {
        Text(text)
            .font(.caption.weight(strong ? .semibold : .medium))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .foregroundStyle(strong ? Color.white : tint)
            .background(tint.opacity(strong ? 0.85 : 0.18), in: RoundedRectangle(cornerRadius: 4))
    }
}
