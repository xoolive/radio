import AppKit
import Observation
import SwiftUI

/// The band an SDR captures, line after line: filled while its panel is
/// open (the receiver computes the spectrum only then).
@MainActor
@Observable
final class Waterfall {
    static let height = 160

    private(set) var centerHz = 0.0
    private(set) var sampleRate: UInt32 = 0
    /// The lines as an image, newest at the top.
    private(set) var image: CGImage?

    @ObservationIgnored private var lines: [[Float]] = []

    func append(centerHz: Double, sampleRate: UInt32, powerDb: [Float]) {
        // Another band: start again.
        if centerHz != self.centerHz || sampleRate != self.sampleRate || lines.first?.count != powerDb.count {
            lines = []
            self.centerHz = centerHz
            self.sampleRate = sampleRate
        }
        lines.insert(powerDb, at: 0)
        if lines.count > Self.height { lines.removeLast() }
        image = render()
    }

    /// The colour scale, dBFS: fixed, as gqrx's, so that levels compare
    /// from one moment (or band) to the next. Noise floors measured from
    /// −72 (RTL-SDR, VDL2) to −49 dBFS (8 MS/s), signals up to −10.
    static let scale: ClosedRange<Float> = -85 ... -15

    /// dB to colour on the fixed scale. The spectrum's dB are the FFT's
    /// power: a full-scale sine is at 20·log10(N/2) (N points, Hann window),
    /// taken off to read dBFS.
    private func render() -> CGImage? {
        guard let newest = lines.first, !newest.isEmpty else { return nil }
        let fullScale = 20 * log10(Float(newest.count) / 2)
        let floor = Self.scale.lowerBound + fullScale
        let span = Self.scale.upperBound - Self.scale.lowerBound
        let width = newest.count
        let height = Self.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for (row, line) in lines.enumerated() {
            for (column, db) in line.enumerated() {
                let t = min(max((db - floor) / span, 0), 1)
                let (r, g, b) = Self.colour(t)
                let k = (row * width + column) * 4
                pixels[k] = r
                pixels[k + 1] = g
                pixels[k + 2] = b
                pixels[k + 3] = 255
            }
        }
        // Rows not filled yet: the darkest colour.
        for row in lines.count..<height {
            let (r, g, b) = Self.colour(0)
            for column in 0..<width {
                let k = (row * width + column) * 4
                pixels[k] = r
                pixels[k + 1] = g
                pixels[k + 2] = b
                pixels[k + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    /// Dark blue → blue → cyan → yellow → red.
    private static func colour(_ t: Float) -> (UInt8, UInt8, UInt8) {
        let stops: [(Float, Float, Float)] = [(0.02, 0.02, 0.12), (0.05, 0.15, 0.55), (0.0, 0.7, 0.9), (0.95, 0.9, 0.2), (0.95, 0.2, 0.1)]
        let x = t * Float(stops.count - 1)
        let i = min(Int(x), stops.count - 2)
        let f = x - Float(i)
        let a = stops[i], b = stops[i + 1]
        func mix(_ p: Float, _ q: Float) -> UInt8 { UInt8(max(0, min(255, (p + (q - p) * f) * 255))) }
        return (mix(a.0, b.0), mix(a.1, b.1), mix(a.2, b.2))
    }
}

/// The waterfall with the band's edges and centre, the station marked; a
/// click picks the frequency under it.
struct WaterfallView: View {
    let waterfall: Waterfall
    let stationHz: Double
    /// The marker's label (a DAB channel); MHz otherwise.
    var stationLabel: String?
    var height: CGFloat = 160
    var pick: (Double) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    if let image = waterfall.image {
                        Image(decorative: image, scale: 1).resizable().interpolation(.medium)
                    } else {
                        Rectangle().fill(Color.black.opacity(0.6))
                        Text("Waiting for the spectrum…").font(.caption2).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    if waterfall.sampleRate > 0 {
                        let low = waterfall.centerHz - Double(waterfall.sampleRate) / 2
                        let width = Double(waterfall.sampleRate)
                        marker((waterfall.centerHz - low) / width, geometry.size, .white.opacity(0.35), nil)
                        marker((stationHz - low) / width, geometry.size, .yellow, stationLabel ?? String(format: "%.1f", stationHz / 1e6))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
                .onTapGesture { location in
                    guard waterfall.sampleRate > 0 else { return }
                    let low = waterfall.centerHz - Double(waterfall.sampleRate) / 2
                    pick(low + Double(location.x / geometry.size.width) * Double(waterfall.sampleRate))
                }
            }
            .frame(height: height)
            if waterfall.sampleRate > 0 {
                let half = Double(waterfall.sampleRate) / 2
                HStack {
                    Text(String(format: "%.3f", (waterfall.centerHz - half) / 1e6))
                    Spacer()
                    Text(String(format: "%.3f MHz", waterfall.centerHz / 1e6))
                    Spacer()
                    Text(String(format: "%.3f", (waterfall.centerHz + half) / 1e6))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func marker(_ fraction: Double, _ size: CGSize, _ colour: Color, _ label: String?) -> some View {
        if (0...1).contains(fraction) {
            let x = fraction * size.width
            Path { path in
                // A tick at the bottom; a frequency: from top to bottom, fine,
                // its label drawn over it.
                path.move(to: CGPoint(x: x, y: label == nil ? size.height - 8 : 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            .stroke(colour, style: StrokeStyle(lineWidth: label == nil ? 1 : 0.5, dash: label == nil ? [] : [2, 2]))
            if let label {
                Text(label)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(colour)
                    .shadow(radius: 2)
                    .position(x: min(max(x, 16), size.width - 16), y: 6)
            }
        }
    }
}
