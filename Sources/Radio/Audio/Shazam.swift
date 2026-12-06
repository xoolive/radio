import AVFoundation
import Foundation
import ShazamKit

/// A song recognised from what was played: the signature computed here
/// (ShazamKit), looked up in Shazam's catalogue as the Shazam app does.
enum Shazam {
    struct Track: Equatable {
        var title: String
        var artist: String
        var artwork: URL?
        var url: URL?
    }

    /// Seconds of sound sent: Shazam's apps send 12, and 10 matches far
    /// less (a song found at 12 s on every window, at 10 s on none).
    static let window = 12.0

    enum Failure: LocalizedError {
        case tooShort, server(Int)
        var errorDescription: String? {
            switch self {
            case .tooShort: "Shazam: not enough sound yet"
            case .server(429): "Shazam: error code 429 (too many requests, try again in a minute)"
            case .server(let status): "Shazam: error code \(status) (\(HTTPURLResponse.localizedString(forStatusCode: status)))"
            }
        }
    }

    /// Mono samples (3–12 s); nil when nothing matched.
    static func recognize(_ samples: [Float], rate: Double) async throws -> Track? {
        let seconds = Double(samples.count) / rate
        guard seconds >= 3 else { throw Failure.tooShort }
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let generator = SHSignatureGenerator()
        try generator.append(buffer, at: nil)
        // ShazamKit's container (12 bytes) around Shazam's own signature.
        let signature = generator.signature().dataRepresentation.dropFirst(12)

        let region = Locale.current.region?.identifier ?? "US"
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        var request = URLRequest(url: URL(string:
            "https://amp.shazam.com/discovery/v5/\(language)-\(region)/\(region)/iphone/-/tag/\(UUID().uuidString)/\(UUID().uuidString)?sync=true&webv3=true&sampling=true&connected=&shazamapiversion=v3&sharehub=true&hubv5minorversion=v5.1&hidelb=true&video=v3")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("IPHONE", forHTTPHeaderField: "X-Shazam-Platform")
        request.setValue("14.1.0", forHTTPHeaderField: "X-Shazam-AppVersion")
        request.setValue("Dalvik/2.1.0 (Linux; U; Android 6.0.1; SM-G920F Build/MMB29K)", forHTTPHeaderField: "User-Agent")
        let body: [String: Any] = [
            "timezone": TimeZone.current.identifier,
            "signature": ["uri": "data:audio/vnd.shazam.sig;base64," + Data(signature).base64EncodedString(),
                          "samplems": Int(seconds * 1000)],
            "timestamp": Int(Date().timeIntervalSince1970 * 1000),
            "context": [String: Any](),
            "geolocation": [String: Any](),
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        // Too many requests, or the server busy: again a little later, as
        // Shazam's clients do.
        var delay = 1.0
        var (data, status) = try await send(request)
        while [429, 500, 502, 503, 504].contains(status), delay <= 16 {
            try await Task.sleep(for: .seconds(delay))
            (data, status) = try await send(request)
            delay *= 2
        }
        guard status == 200 else { throw Failure.server(status) }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let track = json["track"] as? [String: Any],
              let title = track["title"] as? String else { return nil }
        let images = track["images"] as? [String: Any]
        return Track(title: title,
                     artist: track["subtitle"] as? String ?? "",
                     artwork: (images?["coverart"] as? String).flatMap(URL.init(string:)),
                     url: (track["url"] as? String).flatMap(URL.init(string:)))
    }

    private static func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}
