import Desperado
import SwiftUI

struct ContentView: View {
    @Bindable var model: RadioModel
    @State private var dropTarget = false

    var body: some View {
        NavigationSplitView {
            Sidebar(model: model)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            if model.selection != nil {
                StationView(model: model)
            } else {
                ContentUnavailableView(
                    "No source", systemImage: "antenna.radiowaves.left.and.right",
                    description: Text("Open an I/Q recording (⌘O or drop it here), or choose an SDR.")
                )
            }
        }
        .onChange(of: model.usb.receivers) { model.devicesChanged() }
        .dropDestination(for: URL.self) { urls, _ in
            model.open(urls)
            return true
        } isTargeted: { dropTarget = $0 }
        .overlay {
            if dropTarget {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3).padding(4)
            }
        }
    }
}

struct Sidebar: View {
    @Bindable var model: RadioModel

    var body: some View {
        List(selection: Binding(get: { model.selection }, set: { if let s = $0 { model.select(s) } })) {
            Section("SDR") {
                if model.usb.receivers.isEmpty {
                    Text("None plugged in").foregroundStyle(.secondary)
                }
                ForEach(model.usb.receivers) { device in
                    // Held by another application: it cannot be opened here.
                    let holder = device.ownerProcess.flatMap { $0.pid == ProcessInfo.processInfo.processIdentifier ? nil : $0 }
                    // What it receives here, else who holds it; nothing when free.
                    let activity = model.activity(of: device)
                    let status: String? = activity ?? holder.map { "In use by \($0.name)" }
                    VStack(alignment: .leading, spacing: 1) {
                        Label(device.sdr?.name ?? device.product, systemImage: "antenna.radiowaves.left.and.right")
                        if let status {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(activity == nil ? Color.orange : Color.secondary)
                                .lineLimit(1)
                        }
                        Text(device.location)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .help([status, device.location].compactMap { $0 }.joined(separator: "\n"))
                    .tag(RadioSource.device(device.locationID))
                    .contextMenu {
                        if let holder, let app = NSRunningApplication(processIdentifier: holder.pid) {
                            // Asked to quit, as from its menu: it can save and refuse.
                            Button("Quit \(app.localizedName ?? holder.name)") { app.terminate() }
                        }
                    }
                }
            }
            Section("Recordings") {
                if model.recordings.isEmpty {
                    Text("Drop I/Q recordings here").foregroundStyle(.secondary)
                }
                ForEach(model.recordings, id: \.self) { url in
                    RecordingRow(url: url)
                        .tag(RadioSource.file(url))
                    .contextMenu {
                        Button("Rename…") { renaming = url; newName = url.lastPathComponent }
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        Button("Remove from the list") { model.forget(url) }
                    }
                }
                .onMove { model.moveRecordings(from: $0, to: $1) }
            }
        }
        .alert("Rename the recording", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let url = renaming { model.rename(url, to: newName) }
                renaming = nil
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: {
            Text("The file is renamed in its folder. Keep the date, frequency, sample rate and format; the words after them (channel, place, note) are free.")
        }
    }

    @State private var renaming: URL?
    @State private var newName = ""
}

/// The station: what the fmradio TUI shows (frequency, RDS, level, mode),
/// the band's waterfall, recording, and the SDR's settings.
struct StationView: View {
    @Bindable var model: RadioModel
    @State private var frequencyText = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if !model.isLive { Transport(model: model) }
                WaterfallView(waterfall: model.waterfall, stationHz: model.stationHz, stationLabel: model.dabChannel?.name) {
                    model.setStation(model.band == .dab ? $0 : snap($0))
                }
                .opacity(model.running ? 1 : 0.4)
                if model.band == .fm { rdsPanel }
                if model.band == .fm, let digital = model.digital { DigitalPanel(model: model, digital: digital) }
                if model.band == .dab { DabPanel(model: model) }
                recordingBar
                if model.band != .other, model.shazam != .idle { ShazamResult(model: model) }
                if model.transcript.isOn || !model.transcript.lines.isEmpty { TranscriptPanel(transcript: model.transcript) }
                if model.isLive { SdrControls(model: model) }
                if let notice = model.notice {
                    Label(notice, systemImage: "info.circle").foregroundStyle(.secondary).font(.callout)
                }
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                }
            }
            .padding(20)
        }
        .onAppear { frequencyText = frequency }
        .onChange(of: model.stationHz) { frequencyText = frequency }
    }

    private var frequency: String {
        String(format: model.band == .dab ? "%.3f" : "%.1f", model.stationHz / 1e6)
    }

    /// MHz, or a DAB channel's name (12A).
    private func submitFrequency() {
        let text = frequencyText.trimmingCharacters(in: .whitespaces).uppercased()
        if let channel = RadioModel.dabChannels.first(where: { $0.name == text }) {
            model.setStation(channel.frequencyHz)
        } else if let mhz = Double(text.replacingOccurrences(of: ",", with: ".")) {
            model.setStation(mhz * 1e6)
        }
        frequencyText = frequency
    }

    /// FM channels are on a 100 kHz grid (50 kHz in some countries).
    private func snap(_ hz: Double) -> Double { (hz / 50_000).rounded() * 50_000 }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if model.isLive {
                    Picker("Band", selection: Binding(get: { model.band }, set: { model.switchBand(to: $0) })) {
                        Text("FM").tag(RadioModel.Band.fm)
                        Text("DAB").tag(RadioModel.Band.dab)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                if model.band == .fm { StationsMenu(model: model) }
                if model.band == .dab, model.isLive { EnsemblesMenu(model: model) }
            }
            tuning
        }
    }

    private var tuning: some View {
        HStack(alignment: .center, spacing: 16) {
            Button {
                model.running || model.retrying ? model.stop() : model.play()
            } label: {
                Image(systemName: model.running || model.retrying ? "stop.circle.fill" : "play.circle.fill").font(.system(size: 40))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    TextField("MHz", text: $frequencyText)
                        .font(.system(size: 34, weight: .semibold).monospacedDigit())
                        .textFieldStyle(.plain)
                        .frame(width: model.band == .dab ? 160 : 130)
                        .onSubmit { submitFrequency() }
                    Text("MHz").font(.title3).foregroundStyle(.secondary)
                    if let channel = model.dabChannel {
                        Text(channel.name).font(.title2.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    Stepper("", onIncrement: { model.step(1) }, onDecrement: { model.step(-1) })
                        .labelsHidden()
                        .help(model.band == .dab ? "Next or previous DAB channel" : "±100 kHz")
                }
                Text(model.selection?.title ?? "")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                if model.band == .fm {
                    Toggle("Stereo", isOn: $model.stereo).toggleStyle(.switch).controlSize(.small)
                }
                if model.band == .dab {
                    ReceptionMeter(reception: model.reception)
                } else {
                    LevelMeter(dbfs: model.levelDbfs)
                }
                if let time = model.time {
                    Text(Date(timeIntervalSince1970: time).formatted(.dateTime.year().month().day().hour().minute().second()))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var rdsPanel: some View {
        let rds = model.rds
        return VStack(alignment: .leading, spacing: 6) {
            Text(rds?.station?.trimmingCharacters(in: .whitespaces) ?? "—")
                .font(.system(size: 28, weight: .bold, design: .monospaced))
            Text(rds?.radioText ?? (model.running ? "Waiting for RDS…" : "RDS"))
                .font(.body)
                .foregroundStyle(rds?.radioText == nil ? .secondary : .primary)
                .lineLimit(2)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
                GridRow {
                    field("PI", rds.map { $0.pi == 0 ? "—" : String(format: "%04X", $0.pi) } ?? "—")
                    // PTY 0 is "None": no type given.
                    field("Type", rds.flatMap { $0.programType == "None" ? nil : $0.programType } ?? "—")
                    field("Clock", rds?.clock ?? "—")
                }
                GridRow {
                    field("AF", rds.map { $0.alternativeFrequenciesHz.isEmpty ? "—" : $0.alternativeFrequenciesHz.map { String(format: "%.1f", Double($0) / 1e6) }.joined(separator: " ") } ?? "—")
                    field("Groups", rds.map { "\($0.groups)" } ?? "—")
                    field("Blocks", rds.map { "\($0.blocks)" } ?? "—")
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private func field(_ name: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit()).lineLimit(1)
        }
    }

    private var recordingBar: some View {
        HStack(spacing: 10) {
            Text("Record").font(.caption).foregroundStyle(.secondary)
            recordButton("I/Q", active: model.iqRecording != nil) { model.toggleIqRecording() }
            recordButton("WAV", active: model.audioRecording?.pathExtension == "wav") { model.toggleAudioRecording(.wav) }
                .disabled(model.audioRecording?.pathExtension == "m4a")
            recordButton("AAC", active: model.audioRecording?.pathExtension == "m4a") { model.toggleAudioRecording(.aac) }
                .disabled(model.audioRecording?.pathExtension == "wav")
            Spacer()
            if let last = model.lastRecorded {
                Button((last as NSString).lastPathComponent) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: last)])
                }
                .buttonStyle(.link)
                .font(.caption)
                .help("Show in Finder")
            }
            if model.band != .other {
                Button { model.toggleTranscript() } label: {
                    Label("Transcript", systemImage: model.transcript.isOn ? "captions.bubble.fill" : "captions.bubble")
                }
                .help(model.transcript.isOn ? "Stop writing what is said" : "Write what is said, as it is heard (SenseVoice, Parakeet)")
                Button { model.identify() } label: {
                    Label("Shazam", systemImage: "shazam.logo")
                }
                .disabled(model.shazam == .listening)
                .help("Recognise the song playing (the last 12 seconds)")
            }
        }
        .disabled(!model.running)
    }

    private func recordButton(_ name: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(name, systemImage: active ? "stop.circle.fill" : "record.circle")
                .foregroundStyle(active ? Color.red : Color.primary)
        }
        .help(active ? "Stop recording" : "Record to ~/Documents/data/radio/")
    }
}

/// The song playing, on request: Shazam on the last seconds heard.
struct ShazamResult: View {
    @Bindable var model: RadioModel

    var body: some View {
        HStack(spacing: 12) {
            Spacer()
            switch model.shazam {
            case .idle:
                EmptyView()
            case .listening:
                ProgressView().controlSize(.small)
                Text("Listening…").foregroundStyle(.secondary)
            case .notFound:
                Text("No song recognised").foregroundStyle(.secondary)
            case let .failed(message):
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            case let .found(track):
                AsyncImage(url: track.artwork) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title).font(.headline).lineLimit(1)
                    Text(track.artist).foregroundStyle(.secondary).lineLimit(1)
                }
                .textSelection(.enabled)
                if let url = track.url {
                    Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                        .help("Open in Shazam")
                }
            }
        }
        .font(.callout)
    }
}

/// What is said, written as it is heard: newest at the bottom, followed.
struct TranscriptPanel: View {
    @Bindable var transcript: Transcript

    static let languages: [(code: String?, name: String)] = [
        (nil, "Automatic"), ("zh", "Chinese"), ("yue", "Cantonese"), ("ja", "Japanese"), ("ko", "Korean"),
        ("eu", "European (Parakeet)"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Transcript").font(.caption).foregroundStyle(.secondary)
                status
                Spacer()
                Picker("Language", selection: $transcript.language) {
                    ForEach(Self.languages, id: \.name) { Text($0.name).tag($0.code) }
                }
                .labelsHidden()
                .fixedSize()
                .help("The language spoken (automatic: detected, then kept for the station)")
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(transcript.text, forType: .string)
                } label: { Image(systemName: "doc.on.doc") }
                .help("Copy the transcript")
                .disabled(transcript.lines.isEmpty)
                Button { transcript.clear() } label: { Image(systemName: "trash") }
                    .help("Clear")
                    .disabled(transcript.lines.isEmpty)
            }
            .buttonStyle(.borderless)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(transcript.lines) { line in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(line.time.formatted(date: .omitted, time: .standard))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                if line.music {
                                    Label(line.text, systemImage: "music.note").foregroundStyle(.secondary)
                                        .help("Music heard with it")
                                } else {
                                    Text(line.text)
                                }
                            }
                        }
                        if !transcript.partial.isEmpty {
                            Text(transcript.partial).foregroundStyle(.secondary)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .frame(height: 180)
                .onChange(of: transcript.lines.count) { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: transcript.partial) { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .font(.callout)
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var status: some View {
        switch transcript.state {
        case .off:
            EmptyView()
        case let .downloading(engine, fraction):
            ProgressView(value: fraction).frame(width: 80).controlSize(.small)
            Text("Downloading \(engine.name)… \(Int(fraction * 100)) %").font(.caption).foregroundStyle(.secondary)
        case let .loading(engine):
            ProgressView().controlSize(.small)
            Text("Preparing \(engine.name)…").font(.caption).foregroundStyle(.secondary)
        case .listening:
            Image(systemName: "waveform").symbolEffect(.variableColor.iterative).foregroundStyle(.secondary)
            Text(transcript.engine.map { [$0.name, transcript.language == nil ? transcript.detected.flatMap { $0 == "eu" ? "automatic" : $0 } : nil].compactMap { $0 }.joined(separator: " · ") }
                ?? "Finding the language…")
                .font(.caption).foregroundStyle(.secondary)
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
        }
    }
}

/// The station's level after channel filtering, dBFS (−60 to 0).
struct LevelMeter: View {
    let dbfs: Float

    var body: some View {
        let fraction = CGFloat(min(max((dbfs + 60) / 60, 0), 1))
        HStack(spacing: 6) {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.12))
                    Capsule().fill(dbfs > -10 ? Color.red : dbfs > -30 ? Color.green : Color.yellow)
                        .frame(width: g.size.width * fraction)
                }
            }
            .frame(width: 120, height: 5)
            Text(String(format: "%+.1f dBFS", dbfs)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

/// DAB: how much is decoded, the ensemble's description (FIC) and the
/// service's audio (DAB+ or DAB); the band's power says little here.
struct ReceptionMeter: View {
    let reception: DabReception?

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Meter(name: "Signal", value: reception?.fic, help: "The ensemble's description (FIC) decoded")
            Meter(name: "Audio", value: reception?.audio, help: "The service's audio decoded (DAB+ superframes, DAB MPEG frames)")
        }
    }
}

/// A share decoded, 0–1.
struct Meter: View {
    let name: String
    let value: Float?
    let help: String

    var body: some View {
        let fraction = CGFloat(min(max(value ?? 0, 0), 1))
        HStack(spacing: 6) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.12))
                    Capsule().fill(fraction > 0.9 ? Color.green : fraction > 0.6 ? Color.yellow : Color.red)
                        .frame(width: g.size.width * fraction)
                }
            }
            .frame(width: 120, height: 5)
            Text(value.map { String(format: "%3.0f %%", $0 * 100) } ?? "—")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 40, alignment: .trailing)
        }
        .help(help)
    }
}

/// Gain (auto, or the RTL-SDR tuner's values; Airspy stages), bias tee and
/// sample rate.
struct SdrControls: View {
    @Bindable var model: RadioModel
    private let tunerGains = rtlsdrGains()
    @State private var gainIndex = 16.0
    @State private var rate = 1.2
    @State private var stages = (lna: 10.0, mixer: 10.0, vga: 10.0)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.airspy.map { $0.board.capitalized } ?? model.device?.sdr?.name ?? "SDR").font(.headline)
            Toggle("Automatic gain", isOn: Binding(
                get: { model.gain == .auto },
                set: { auto in
                    model.setGain(auto ? .auto : model.isRTL ? .manual(tunerGain) : .stages(lna: stages.lna, mixer: stages.mixer, vga: stages.vga))
                }
            ))
            if model.gain != .auto {
                if model.isRTL {
                    HStack {
                        Text("Gain").font(.caption).frame(width: 50, alignment: .leading)
                        Slider(value: $gainIndex, in: 0...Double(max(tunerGains.count - 1, 1)), step: 1) { editing in
                            if !editing { model.setGain(.manual(tunerGain)) }
                        }
                        Text(String(format: "%.1f dB", tunerGain)).font(.caption.monospacedDigit()).frame(width: 56, alignment: .trailing)
                    }
                } else {
                    stage("LNA", \.lna, 0...14)
                    stage("Mixer", \.mixer, 0...15)
                    stage("VGA", \.vga, 0...15)
                }
            }
            Toggle("Bias tee", isOn: Binding(get: { model.biasTee }, set: { model.setBiasTee($0) }))
                .help("Powers an amplifier (LNA) through the antenna cable, while listening")
            if model.biasTee {
                Text("DC voltage on the antenna connector while listening").font(.caption).foregroundStyle(.orange)
            }
            if model.isRTL, model.band == .dab {
                HStack {
                    Text("Rate").font(.caption).frame(width: 50, alignment: .leading)
                    Text("2.048 MS/s").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            } else if model.isRTL {
                HStack {
                    Text("Rate").font(.caption).frame(width: 50, alignment: .leading)
                    Slider(value: $rate, in: 0.9...3.2, step: 0.1) { editing in
                        if !editing { model.setSampleRate(UInt32((rate * 10).rounded()) * 100_000) }
                    }
                    Text(String(format: "%.1f MS/s", rate)).font(.caption.monospacedDigit())
                        .foregroundStyle(rate > 2.4 ? Color.orange : Color.primary)
                        .frame(width: 56, alignment: .trailing)
                }
            } else if model.airspyRates.isEmpty {
                HStack {
                    Text("Rate").font(.caption).frame(width: 50, alignment: .leading)
                    Text("\(megasamples(model.sampleRate)) MS/s (the Airspy lists its rates once playing)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            } else {
                Picker("Rate", selection: Binding(get: { model.sampleRate }, set: { model.setSampleRate($0) })) {
                    ForEach(model.airspyRates, id: \.self) {
                        Text("\(megasamples($0)) MS/s").tag($0)
                    }
                }
                .help("The rates this Airspy supports")
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .onAppear { rate = Double(model.sampleRate) / 1e6 }
        .onChange(of: model.sampleRate) { rate = Double(model.sampleRate) / 1e6 }
    }

    private var tunerGain: Double {
        tunerGains.isEmpty ? 0 : tunerGains[min(max(Int(gainIndex), 0), tunerGains.count - 1)]
    }

    private func stage(_ name: String, _ key: WritableKeyPath<(lna: Double, mixer: Double, vga: Double), Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(name).font(.caption).frame(width: 50, alignment: .leading)
            Slider(value: Binding(get: { stages[keyPath: key] }, set: { stages[keyPath: key] = $0 }), in: range, step: 1) { editing in
                if !editing { model.setGain(.stages(lna: stages.lna, mixer: stages.mixer, vga: stages.vga)) }
            }
            Text(String(format: "%.0f dB", stages[keyPath: key])).font(.caption.monospacedDigit()).frame(width: 56, alignment: .trailing)
        }
    }
}

/// DAB: the ensemble's services to choose from, and the one playing (its
/// name, text and slideshow).
struct DabPanel: View {
    @Bindable var model: RadioModel

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            services
                .frame(width: 260)
            nowPlaying
                .frame(maxWidth: .infinity)
        }
        .frame(height: 280)
    }

    private var services: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(model.ensemble?.label ?? "Ensemble").font(.headline).lineLimit(1)
                Spacer()
                if let id = model.ensemble?.id {
                    Text(String(format: "%04X", id)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if let services = model.ensemble?.services, !services.isEmpty {
                List(selection: Binding(get: { model.dabService }, set: { model.selectService($0) })) {
                    ForEach(services, id: \.sid) { service in
                        HStack {
                            Text(service.label).lineLimit(1)
                            Spacer()
                            Text(detail(service)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .tag(service.sid)
                        .disabled(service.coding == nil)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            } else {
                Text(model.running ? "Waiting for the ensemble…" : "Play to receive the ensemble")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private func detail(_ service: DabService) -> String {
        [service.coding ?? "data", service.bitrate.map { "\($0)k" }].compactMap { $0 }.joined(separator: " ")
    }

    private var playing: DabService? {
        model.ensemble?.services.first { $0.sid == model.dabService }
    }

    private var nowPlaying: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let service = playing {
                HStack(alignment: .firstTextBaseline) {
                    Text(service.label).font(.system(size: 24, weight: .bold))
                    Spacer()
                    Text(String(format: "%04X", service.sid)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Text(model.dls ?? "—")
                    .foregroundStyle(model.dls == nil ? .secondary : .primary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Group {
                    if let slide = model.slide {
                        Image(nsImage: slide).resizable().aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.25))
                            .overlay(Image(systemName: "photo").font(.largeTitle).foregroundStyle(.tertiary))
                            .aspectRatio(4 / 3, contentMode: .fit)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(model.ensemble == nil ? "" : "Choose a station")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(12)
        .frame(maxHeight: .infinity)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// The digital services next to an FM station (China Digital Radio, HD Radio),
/// to choose from, and the FM sound.
struct DigitalPanel: View {
    @Bindable var model: RadioModel
    let digital: DigitalReception

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            services
                .frame(width: 260)
            nowPlaying
                .frame(maxWidth: .infinity)
        }
        .frame(height: 84 + 28 * CGFloat(digital.services.count))
    }

    private var isHD: Bool { digital.system == .hdRadio }

    private var services: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(isHD ? "HD Radio" : "China Digital Radio").font(.headline).lineLimit(1)
                Spacer()
                Text(isHD ? "HD" : "CDR").font(.caption).foregroundStyle(.secondary)
            }
            List(selection: Binding(get: { Choice(service: model.digitalService) }, set: { model.selectDigitalService($0?.service) })) {
                row("FM", detail: "analogue").tag(Choice(service: nil))
                ForEach(digital.services, id: \.id) { service in
                    row(name(service), detail: isHD ? service.label ?? "" : "DRA+").tag(Choice(service: service.id))
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    /// A row's value: a service, or the FM sound.
    private struct Choice: Hashable {
        let service: UInt16?
    }

    /// China Digital Radio broadcasts no names, only numbers.
    private func name(_ service: DigitalService) -> String { isHD ? service.name : "Service \(service.name)" }

    private func row(_ name: String, detail: String) -> some View {
        HStack {
            Text(name).lineLimit(1).layoutPriority(1)
            Spacer()
            Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).help(detail)
        }
    }

    /// No service can be heard: not enough of the data gets through.
    private var tooWeak: Bool { digital.audio.map { $0 < 0.5 } ?? false }

    private func service(_ id: UInt16?) -> DigitalService? { digital.services.first { $0.id == id } }

    private var playing: DigitalService? { service(digital.playing) }

    private var nowPlaying: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(playing.map { $0.label ?? name($0) } ?? "FM")
                    .font(.system(size: 24, weight: .bold)).lineLimit(1)
                Spacer()
                Text(String(format: "MER %.1f dB", digital.merDb))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .help("Modulation error ratio: about \(isHD ? 4 : 8) dB are needed")
            }
            Group {
                if tooWeak {
                    Label("Digital signal too weak to be heard", systemImage: "antenna.radiowaves.left.and.right.slash")
                } else if let chosen = service(model.digitalService), digital.playing != chosen.id {
                    Text("Waiting for \(name(chosen))…")
                } else if let playing {
                    let song = [playing.artist, playing.title].compactMap { $0 }.joined(separator: " – ")
                    Text(song.isEmpty ? "Digital sound" : song).textSelection(.enabled)
                } else {
                    Text("Analogue sound")
                }
            }
            .foregroundStyle(.secondary)
            .lineLimit(2)
            Spacer(minLength: 0)
            Meter(name: "Digital", value: digital.audio, help: "The digital services' data decoded")
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// A recording: pause, back and forward, and where it is.
struct Transport: View {
    @Bindable var model: RadioModel
    /// While the slider is dragged.
    @State private var dragged: Double?

    var body: some View {
        HStack(spacing: 10) {
            Button { model.seek(to: (model.position ?? 0) - 10) } label: { Image(systemName: "gobackward.10") }
                .help("Back 10 s")
            Button { model.togglePause() } label: {
                Image(systemName: model.paused ? "play.fill" : "pause.fill").frame(width: 16)
            }
            .disabled(!model.running)
            .help(model.paused ? "Resume" : "Pause")
            Button { model.seek(to: (model.position ?? 0) + 10) } label: { Image(systemName: "goforward.10") }
                .help("Forward 10 s")
            Text(clock(dragged ?? model.position ?? 0))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)
            if let duration = model.duration, duration > 0 {
                Slider(
                    value: Binding(get: { dragged ?? model.position ?? 0 }, set: { dragged = $0 }),
                    in: 0...duration
                ) { editing in
                    if !editing, let target = dragged {
                        model.seek(to: target)
                        dragged = nil
                    }
                }
                .controlSize(.small)
                Text(clock(duration))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 52, alignment: .leading)
            } else {
                Spacer()
            }
        }
        .buttonStyle(.borderless)
    }

    private func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded(.down))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// A sample rate in MS/s, as precise as it is: 2.048, 2.4, 16.
func megasamples(_ rate: UInt32) -> String {
    var text = String(format: "%.3f", Double(rate) / 1e6)
    while text.hasSuffix("0") { text.removeLast() }
    if text.hasSuffix(".") { text.removeLast() }
    return text
}

/// FM: the stations a scan found (RDS name when heard), and the scan.
struct StationsMenu: View {
    @Bindable var model: RadioModel
    @State private var shown = false

    var body: some View {
        HStack(spacing: 6) {
            Button { shown.toggle() } label: {
                Label(model.stations.isEmpty ? "Stations" : "\(model.stations.count) stations", systemImage: "list.bullet")
            }
            .help("Stations found by a scan")
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                StationList(model: model) { shown = false }
            }
            if model.scanning {
                ProgressView(value: model.scanProgress).frame(width: 60)
            }
        }
    }
}

/// The FM stations listed: frequency, name, PI (and whether on DAB).
struct StationList: View {
    @Bindable var model: RadioModel
    let close: () -> Void
    @State private var hovered: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if model.scanning {
                    Button("Stop the scan") { model.cancelScan() }
                } else {
                    Button(model.isLive ? "Scan the band" : "Scan the recording") { model.scan() }
                }
                Spacer()
                Picker("Band", selection: $model.fmRegion) {
                    ForEach(RadioModel.FmRegion.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .help(model.isLive ? "The FM band and its channel grid" : "The band and grid where this recording was made")
            }
            if model.stations.isEmpty {
                Text("No stations yet: scan.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.stations, id: \.frequencyHz) { row($0) }
                    }
                }
                .frame(maxHeight: 460)
            }
        }
        .padding(12)
        .frame(width: 330)
    }

    private func row(_ station: ScanStation) -> some View {
        let current = abs(station.frequencyHz - model.stationHz) < 75_000 && model.band == .fm
        return Button {
            model.setStation(station.frequencyHz)
            close()
        } label: {
            HStack(spacing: 10) {
                Text(String(format: "%.1f", station.frequencyHz / 1e6))
                    .monospacedDigit()
                    .frame(width: 48, alignment: .trailing)
                Text(model.name(of: station) ?? "—")
                    .foregroundStyle(model.name(of: station) == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("DAB")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .opacity(model.isOnDab(station) ? 1 : 0)
                    .help("Also on DAB (same identifier)")
                Text(station.pi.map { String(format: "%04X", $0) } ?? "")
                    .font(.callout.monospaced())
                    .foregroundStyle(.tertiary)
                    .frame(width: 40, alignment: .leading)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(current ? Color.accentColor.opacity(0.25) : hovered == station.frequencyHz ? Color.primary.opacity(0.08) : .clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? station.frequencyHz : (hovered == station.frequencyHz ? nil : hovered) }
    }
}

/// DAB (devices): the ensembles found by a scan, and their services.
struct EnsemblesMenu: View {
    @Bindable var model: RadioModel
    @State private var shown = false

    var body: some View {
        HStack(spacing: 6) {
            Button { shown.toggle() } label: {
                Label(label, systemImage: "list.bullet")
            }
            .help("Ensembles found by a scan")
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                ServiceList(model: model) { shown = false }
            }
            if model.scanning {
                ProgressView(value: model.scanProgress).frame(width: 60)
            }
        }
    }

    private var label: String {
        let services = model.ensembles.reduce(0) { $0 + $1.services.count }
        return services == 0 ? "Services" : "\(services) services"
    }
}

/// The DAB services listed, by ensemble: name, FM frequency (same
/// identifier), SId.
struct ServiceList: View {
    @Bindable var model: RadioModel
    let close: () -> Void
    @State private var hovered: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if model.scanning {
                    Button("Stop the scan") { model.cancelScan() }
                } else {
                    Button("Scan the channels") { model.scanDab() }
                }
                Spacer()
            }
            if model.ensembles.isEmpty {
                Text("No ensembles yet: scan.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(model.ensembles, id: \.channel) { ensemble in
                            HStack(spacing: 10) {
                                Text(ensemble.channel)
                                    .monospacedDigit()
                                    .frame(width: 48, alignment: .trailing)
                                Text(ensemble.label ?? "—")
                            }
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.top, 10)
                            .padding(.bottom, 3)
                            ForEach(ensemble.services, id: \.sid) { row($0, of: ensemble) }
                        }
                    }
                }
                .frame(maxHeight: 460)
            }
        }
        .padding(12)
        .frame(width: 350)
    }

    private func row(_ service: DabService, of ensemble: ScanEnsemble) -> some View {
        let key = "\(ensemble.channel).\(service.sid)"
        let current = model.band == .dab && model.dabChannel?.name == ensemble.channel && model.dabService == service.sid
        let fm = model.fmStation(of: service)
        return Button {
            model.play(service, of: ensemble)
            close()
        } label: {
            HStack(spacing: 10) {
                Text(fm.map { String(format: "%.1f", $0.frequencyHz / 1e6) } ?? "")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
                    .help("Also on FM (same identifier)")
                Text(service.label.trimmingCharacters(in: .whitespaces))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(service.coding == "DAB+" || service.coding == nil ? "" : service.coding!)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(String(format: service.sid > 0xFFFF ? "%08X" : "%04X", service.sid))
                    .font(.callout.monospaced())
                    .foregroundStyle(.tertiary)
                    .frame(width: 40, alignment: .leading)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(current ? Color.accentColor.opacity(0.25) : hovered == key ? Color.primary.opacity(0.08) : .clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? key : (hovered == key ? nil : hovered) }
    }
}
