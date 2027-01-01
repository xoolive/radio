import AppKit
import Desperado
import Foundation
import Observation

/// What is listened to: a recording, or an SDR plugged in.
enum RadioSource: Hashable {
    case file(URL)
    case device(Int) // its USB location

    var title: String {
        switch self {
        case let .file(url): url.lastPathComponent
        case .device: "SDR"
        }
    }
}

enum ShazamState: Equatable {
    case idle, listening, notFound
    case found(Shazam.Track)
    case failed(String)
}

/// Tuner gain, as the controls set it.
enum SdrGain: Equatable {
    case auto
    case manual(Double)
    case stages(lna: Double, mixer: Double, vga: Double)

    var setting: GainSetting {
        switch self {
        case .auto: .auto
        case let .manual(db): .manual(db: db)
        case let .stages(lna, mixer, vga): .stages(lna: lna, mixer: mixer, vga: vga)
        }
    }
}

@MainActor
@Observable
final class RadioModel {
    let usb = UsbMonitor()

    /// Recordings opened, newest last (remembered).
    private(set) var recordings: [URL] = []
    var selection: RadioSource?

    // The session
    private(set) var running = false
    private(set) var sampleRate: UInt32 = 0
    private(set) var centerHz = 0.0
    private(set) var stationHz = 0.0
    private(set) var rds: Rds?
    /// DAB services' labels by SId, from the scans (devices): an FM
    /// station's PI is its DAB service's SId.
    private(set) var dabLabels: [UInt32: String] = [:]
    /// The names this station's RDS gave, and how often: a name that
    /// changes carries titles, the one most heard is the station's.
    @ObservationIgnored private var namesHeard: [String: Int] = [:]
    /// What ended the session, if an error; the device's next attempt.
    @ObservationIgnored private var sessionFailure: String?
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    /// Waiting to open the device again.
    private(set) var retrying = false
    @ObservationIgnored private var restartDelay = 1.0
    /// The song playing, as Shazam recognises it.
    private(set) var shazam: ShazamState = .idle
    @ObservationIgnored private var shazamTask: Task<Void, Never>?
    /// What is said, written as it is heard (SenseVoice, Parakeet).
    let transcript = Transcript()
    /// The digital services next to the FM station (China Digital Radio, HD
    /// Radio), when there are.
    private(set) var digital: DigitalReception?
    /// The one chosen; nil for the FM sound.
    private(set) var digitalService: UInt16?
    // DAB
    private(set) var ensemble: DabEnsemble?
    private(set) var dabService: UInt32?
    private(set) var dls: String?
    private(set) var reception: DabReception?
    private(set) var slide: NSImage?
    private(set) var levelDbfs: Float = -120
    /// A recording's time reached (seconds since 1970).
    private(set) var time: Double?
    /// A recording's position and length (seconds).
    private(set) var position: Double?
    private(set) var duration: Double?
    private(set) var paused = false
    var stereo = true {
        didSet { try? session?.setStereo(stereo: stereo) }
    }
    private(set) var gain: SdrGain = .auto
    /// Power on the antenna connector while listening. Not remembered, and
    /// off again for another source: the next antenna may not stand it.
    private(set) var biasTee = false
    @ObservationIgnored private var biasTeeTask: Task<Void, Never>?
    private(set) var error: String?
    /// What is going on besides decoding (an iCloud download).
    private(set) var notice: String?
    let waterfall = Waterfall()

    /// The band the source covers, and so the decoder.
    enum Band: Equatable {
        case fm, dab, other
        init(centerHz: Double) {
            switch centerHz {
            case 76e6...108.5e6: self = .fm
            case 174e6...240e6: self = .dab
            default: self = .other
            }
        }
    }

    /// The station's band (for recordings, the capture's).
    var band: Band { Band(centerHz: stationHz) }

    static let dabChannels = Desperado.dabChannels()

    /// The DAB channel nearest to a frequency.
    static func dabChannel(near hz: Double) -> DabChannel? {
        dabChannels.min { abs($0.frequencyHz - hz) < abs($1.frequencyHz - hz) }
    }

    /// The channel received (DAB band).
    var dabChannel: DabChannel? { band == .dab ? Self.dabChannel(near: stationHz) : nil }

    /// Recordings in iCloud not on this Mac yet ("dataless"): reading them
    /// would wait on the download, chunk after chunk.
    static func isInCloudOnly(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              values.isUbiquitousItem == true else { return false }
        return values.ubiquitousItemDownloadingStatus != .current
    }

    @ObservationIgnored private var downloadTimer: Timer?

    // Recording
    private(set) var iqRecording: String?
    private(set) var audioRecording: URL?
    private(set) var lastRecorded: String?

    @ObservationIgnored private var session: RadioSession?
    @ObservationIgnored private let player = AudioPlayer()
    @ObservationIgnored private var bridge: SessionBridge?
    @ObservationIgnored private var liveTimer: Timer?

    /// Where recordings go: `~/Documents/data/radio/<year>/`.
    static var recordingsFolder: URL {
        let year = Calendar(identifier: .gregorian).component(.year, from: Date())
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/data/radio/\(year)")
    }

    init() {
        recordings = (UserDefaults.standard.stringArray(forKey: "recordings") ?? [])
            .map(URL.init(fileURLWithPath:))
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: Sources

    func open(_ urls: [URL]) {
        for url in urls where captureInfo(path: url.path) != nil && !recordings.contains(url) {
            recordings.append(url)
        }
        UserDefaults.standard.set(recordings.map(\.path), forKey: "recordings")
        if let last = urls.last(where: { captureInfo(path: $0.path) != nil }) {
            select(.file(last))
        } else if let first = urls.first {
            error = "\(first.lastPathComponent): sample rate and centre unknown (a GQRX, RTL-SDR, Airspy or iq_ name)"
        }
    }

    func forget(_ url: URL) {
        if selection == .file(url) { stop(); selection = nil }
        recordings.removeAll { $0 == url }
        UserDefaults.standard.set(recordings.map(\.path), forKey: "recordings")
    }

    /// The sidebar's order, as dragged.
    func moveRecordings(from offsets: IndexSet, to destination: Int) {
        recordings.move(fromOffsets: offsets, toOffset: destination)
        UserDefaults.standard.set(recordings.map(\.path), forKey: "recordings")
    }

    /// Renames the file itself, in its folder. The name must still say the
    /// same centre, sample rate and format, since the decoders read them
    /// there. The recording keeps its place in the list and its settings.
    func rename(_ url: URL, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != url.lastPathComponent else { return }
        guard !name.contains("/"), !name.hasPrefix(".") else { error = "\(name): not a file name"; return }
        let target = url.deletingLastPathComponent().appendingPathComponent(name)
        guard let before = captureInfo(path: url.path), let after = captureInfo(path: target.path),
              after.centerHz == before.centerHz, after.sampleRate == before.sampleRate, after.format == before.format else {
            error = "\(name): this name no longer says the same centre, sample rate and format"
            return
        }
        guard !FileManager.default.fileExists(atPath: target.path) else {
            error = "\(name): a file of this name is already there"
            return
        }
        let playing = selection == .file(url)
        if playing { stop(); selection = nil }
        do {
            try FileManager.default.moveItem(at: url, to: target)
        } catch {
            self.error = "\(url.lastPathComponent): \(error.localizedDescription)"
            if playing { select(.file(url)) }
            return
        }
        if let index = recordings.firstIndex(of: url) { recordings[index] = target }
        UserDefaults.standard.set(recordings.map(\.path), forKey: "recordings")
        let defaults = UserDefaults.standard
        for prefix in ["fm.region.file.", "fm.stations.file."] {
            if let value = defaults.object(forKey: prefix + url.path) {
                defaults.set(value, forKey: prefix + target.path)
                defaults.removeObject(forKey: prefix + url.path)
            }
        }
        if playing { select(.file(target)) }
    }

    func select(_ source: RadioSource) {
        guard source != selection else { return }
        stop()
        selection = source
        selectedDevice = device
        biasTee = false
        fmRegion = FmRegion(rawValue: UserDefaults.standard.string(forKey: regionKey) ?? "") ?? .auto
        defer { loadStations() }
        switch source {
        case let .file(url):
            if let info = captureInfo(path: url.path) {
                sampleRate = info.sampleRate
                centerHz = info.centerHz
                time = info.start
                position = 0
                duration = Self.isInCloudOnly(url) ? nil
                    : recordingDuration(path: url.path, sampleRate: info.sampleRate, format: info.format)
                clearStation()
                // A DAB recording: the channel its name gives, else the nearest.
                let named = url.deletingPathExtension().lastPathComponent.uppercased()
                    .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                    .lazy.compactMap { part in Self.dabChannels.first { $0.name == part } }.first
                if Band(centerHz: info.centerHz) == .dab {
                    stationHz = (named ?? Self.dabChannel(near: info.centerHz))?.frequencyHz ?? info.centerHz
                } else {
                    stationHz = info.centerHz
                }
            }
        case .device:
            position = nil
            duration = nil
            time = nil
            clearStation()
            airspy = nil
            deviceRates = nil
            // The station last received live, not the last recording's.
            let saved = UserDefaults.standard.double(forKey: "live.station")
            stationHz = Band(centerHz: saved) == .other ? 100.0e6 : saved
            tuneForBand()
            if device?.sdr?.driver == "airspy" { findAirspy() }
        }
    }

    /// Live: the centre and rate for the station's band (DAB centred on the
    /// channel at 2.048 MS/s; FM 300 kHz off the station, away from the DC).
    private func tuneForBand() {
        if band == .dab, let channel = dabChannel {
            stationHz = channel.frequencyHz
            centerHz = stationHz
            sampleRate = isRTL ? 2_048_000 : airspyRate(atLeast: 2_048_000)
        } else {
            centerHz = stationHz - 300_000
            sampleRate = isRTL ? 1_200_000 : airspyRate(atLeast: 1_000_000)
        }
    }

    // MARK: Airspy

    /// The Airspy selected, as it describes itself (its sample rates).
    private(set) var airspy: AirspyInfo?

    /// The rates the device listed when the session opened it.
    private var deviceRates: [UInt32]?

    /// The sample rates the Airspy supports, as it says (empty until then:
    /// an R2 has 2.5 and 10 MS/s, a Mini 3 and 6).
    var airspyRates: [UInt32] {
        deviceRates ?? airspy?.sampleRates.sorted() ?? []
    }

    /// The lowest rate the Airspy supports from `minimum` up (3 MS/s until
    /// it says).
    private func airspyRate(atLeast minimum: UInt32) -> UInt32 {
        airspyRates.first { $0 >= minimum } ?? airspyRates.last ?? 3_000_000
    }

    /// Asks the Airspy (by its serial, in the USB serial string) for its rates.
    private func findAirspy() {
        let usbSerial = device?.serial?.uppercased() ?? ""
        let location = device?.locationID
        Task.detached {
            let devices = airspyDevices()
            await MainActor.run {
                guard case let .device(current) = self.selection, current == location else { return }
                self.airspy = devices.first { usbSerial.contains(String(format: "%016llX", $0.serial)) }
                    ?? (devices.count == 1 ? devices.first : nil)
                if !self.running { self.tuneForBand() }
            }
        }
    }

    // MARK: Band (live)

    /// Live: FM or DAB, at the station last received in that band.
    func switchBand(to band: Band) {
        guard isLive, band != self.band else { return }
        let key = band == .dab ? "live.dab" : "live.fm"
        let saved = UserDefaults.standard.double(forKey: key)
        let hz = Band(centerHz: saved) == band ? saved : band == .dab ? 225_648_000 : 100_000_000
        setStation(hz)
    }

    /// The SDR as it was when selected: another one plugged into the same
    /// port has the same location.
    @ObservationIgnored private var selectedDevice: UsbDevice?

    /// SDRs plugged or unplugged: the one selected gone, or replaced by
    /// another on its port, ends what was received from it.
    func devicesChanged() {
        guard case let .device(location) = selection else { return }
        let now = usb.receivers.first { $0.locationID == location }
        guard now?.identifiers != selectedDevice?.identifiers || now?.serial != selectedDevice?.serial else { return }
        stop()
        selection = nil
        if now != nil { select(.device(location)) }
    }

    var device: UsbDevice? {
        guard case let .device(location) = selection else { return nil }
        return usb.receivers.first { $0.locationID == location }
    }

    /// What a receiver does here: the station, or waiting to open it again
    /// (nil when another application holds it, or when it is not used).
    func activity(of device: UsbDevice) -> String? {
        guard selection == .device(device.locationID) else { return nil }
        guard running else {
            let held = device.ownerProcess.map { $0.pid != ProcessInfo.processInfo.processIdentifier } ?? false
            return retrying && !held ? "Retrying…" : nil
        }
        let tuned: String
        let name: String?
        switch band {
        case .fm:
            tuned = String(format: "FM %.2f MHz", stationHz / 1e6)
            name = rds?.station
        case .dab:
            tuned = dabChannel.map { "DAB \($0.name)" } ?? "DAB"
            name = ensemble?.label
        case .other:
            tuned = String(format: "%.3f MHz", stationHz / 1e6)
            name = nil
        }
        let shown = name?.trimmingCharacters(in: .whitespaces) ?? ""
        return shown.isEmpty ? tuned : "\(tuned) · \(shown)"
    }

    var isRTL: Bool { device?.sdr?.driver == "rtlsdr" }
    var isLive: Bool { if case .device = selection { true } else { false } }

    /// An RTL-SDR by its serial number (unless shared), else its index.
    private func deviceURI(_ device: UsbDevice) -> String? {
        guard let driver = device.sdr?.driver, driver == "rtlsdr" || driver == "airspy" else { return nil }
        let same = usb.receivers.filter { $0.sdr?.driver == driver }.sorted { $0.locationID < $1.locationID }
        if driver == "rtlsdr", let serial = device.serial, !serial.isEmpty, same.filter({ $0.serial == serial }).count == 1,
           let encoded = serial.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            return "rtlsdr://?serial=\(encoded)"
        }
        if driver == "airspy", let airspy { return "airspy://\(airspy.index)" }
        return "\(driver)://\(same.firstIndex { $0.locationID == device.locationID } ?? 0)"
    }

    // MARK: Session

    func play() {
        guard !running, let selection else { return }
        restartTask?.cancel()
        restartTask = nil
        retrying = false
        sessionFailure = nil
        error = nil
        let input: String
        switch selection {
        case let .file(url):
            if Self.isInCloudOnly(url) {
                download(url)
                return
            }
            input = url.path
        case .device:
            guard let device, let uri = deviceURI(device) else {
                error = "This SDR is not supported (RTL-SDR, Airspy)."
                return
            }
            // Held by another application: opened once it lets go.
            if let holder = device.ownerProcess, holder.pid != ProcessInfo.processInfo.processIdentifier {
                retryLater("In use by \(holder.name)")
                return
            }
            input = biasTee ? uri + (uri.contains("?") ? "&" : "?") + "bias_tee=1" : uri
        }
        let bridge = SessionBridge(model: self, player: player)
        do {
            let session = try RadioSession.start(
                settings: SourceSettings(input: input, sampleRate: sampleRate, centerHz: centerHz, format: nil),
                listener: bridge
            )
            try session.setStereo(stereo: stereo)
            self.session = session
            clearStation()
            try applyDecoder()
            try player.start()
            if waterfallShown { try? session.startSpectrum(size: 1024, linesPerSecond: 12) }
            if isLive, gain != .auto { try? session.setGain(gain: gain.setting) }
            self.bridge = bridge
            running = true
            paused = false
            if let position, position > 0.5, let duration, position < duration - 1 {
                try? session.seek(seconds: position)
            }
            if isLive {
                // The audio follows the device's clock through the buffer's fill.
                liveTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        try? self.session?.reportAudioFill(fill: self.player.fill)
                    }
                }
            }
            if isLive { resetRetriesLater() }
        } catch {
            self.session = nil
            self.error = "\(error)"
            if isLive { retryLater("\(error)") }
        }
    }

    /// The decoder for the station's band: FM, DAB, or none (the band only).
    private func applyDecoder() throws {
        guard let session else { return }
        switch band {
        case .fm:
            try session.setDabChannel(channelHz: nil)
            try session.setFmStation(stationHz: stationHz)
            notice = nil
        case .dab:
            try session.setFmStation(stationHz: nil)
            try session.setDabChannel(channelHz: stationHz)
            try session.setDabService(sid: dabService)
            notice = nil
        case .other:
            try session.setFmStation(stationHz: nil)
            try session.setDabChannel(channelHz: nil)
            notice = String(format: "%.3f MHz: no decoder for this band yet; the band is shown.", stationHz / 1e6)
        }
        player.prime = band == .dab ? 0.6 : 0.1
    }

    /// The song playing: the last 12 seconds heard (waited for, after a
    /// station switch) looked up in Shazam's catalogue.
    func identify() {
        shazamTask?.cancel()
        shazam = .listening
        shazamTask = Task { [weak self] in
            let start = Date()
            while let self, self.running, self.player.played < Shazam.window, Date().timeIntervalSince(start) < Shazam.window + 3 {
                try? await Task.sleep(for: .milliseconds(250))
                if Task.isCancelled { return }
            }
            guard let self else { return }
            let samples = self.player.recent(seconds: Shazam.window)
            do {
                let track = try await Shazam.recognize(samples, rate: AudioPlayer.rate)
                if Task.isCancelled { return }
                self.shazam = track.map { .found($0) } ?? .notFound
            } catch {
                if !Task.isCancelled { self.shazam = .failed(error.localizedDescription) }
            }
        }
    }

    /// The transcript, on or off: what is played from now on, written.
    func toggleTranscript() {
        if transcript.isOn {
            transcript.stop()
            return
        }
        let player = player
        transcript.start(played: { player.played(after: $0) }) { [weak self] in
            // A recording's own time; the time heard, live.
            self.flatMap { $0.isLive ? nil : $0.time }.map { Date(timeIntervalSince1970: $0) } ?? Date()
        }
    }

    /// What was decoded of the previous station.
    private func clearStation() {
        shazamTask?.cancel()
        shazam = .idle
        transcript.reset()
        namesHeard = [:]
        rds = nil
        digital = nil
        digitalService = nil
        ensemble = nil
        dabService = nil
        dls = nil
        slide = nil
        reception = nil
    }

    /// Fetched from iCloud first, then played.
    private func download(_ url: URL) {
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
        } catch {
            self.error = "iCloud: \(error.localizedDescription)"
            return
        }
        notice = "Downloading \(url.lastPathComponent) from iCloud…"
        downloadTimer?.invalidate()
        downloadTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.selection == .file(url) else {
                    timer.invalidate()
                    return
                }
                guard !Self.isInCloudOnly(url) else { return }
                timer.invalidate()
                self.notice = nil
                if let info = captureInfo(path: url.path) {
                    self.duration = recordingDuration(path: url.path, sampleRate: info.sampleRate, format: info.format)
                }
                self.play()
            }
        }
    }

    func stop() {
        restartTask?.cancel()
        restartTask = nil
        if retrying { error = nil }
        retrying = false
        downloadTimer?.invalidate()
        downloadTimer = nil
        if notice?.hasPrefix("Downloading") == true { notice = nil }
        liveTimer?.invalidate()
        liveTimer = nil
        stopAudioRecording()
        transcript.suspend()
        let session = self.session
        self.session = nil
        running = false
        paused = false
        scanning = false
        player.stop()
        if let session { Task.detached { session.stop() } }
    }

    // MARK: FM scan

    /// The FM band to scan: as chosen, or the country's, from the time zone
    /// (macOS sets it where the Mac is).
    enum FmRegion: String, CaseIterable, Identifiable {
        case auto, world, americas, japan
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: "Automatic (\(RadioModel.timeZoneRegion ?? "?"))"
            case .world: "87.5–108 MHz"
            case .americas: "87.9–107.9 MHz, 200 kHz"
            case .japan: "76–95 MHz (Japan)"
            }
        }
    }

    /// Devices: one, where the Mac is. Recordings: each its own (one made
    /// elsewhere has another band and grid).
    var fmRegion: FmRegion = FmRegion(rawValue: UserDefaults.standard.string(forKey: "fm.region") ?? "") ?? .auto {
        didSet {
            guard fmRegion != oldValue else { return }
            UserDefaults.standard.set(fmRegion.rawValue, forKey: regionKey)
            if case .device = selection { loadStations() }
        }
    }

    private var regionKey: String {
        if case let .file(url) = selection { return "fm.region.file." + url.path }
        return "fm.region"
    }

    /// The country of the time zone (zone.tab: country, coordinates, zone).
    nonisolated static let timeZoneRegion: String? = {
        let zone = TimeZone.current.identifier
        guard let table = try? String(contentsOfFile: "/usr/share/zoneinfo/zone.tab", encoding: .utf8) else {
            return Locale.current.region?.identifier
        }
        for line in table.split(separator: "\n") where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t")
            if fields.count >= 3, fields[2] == zone { return String(fields[0]) }
        }
        return Locale.current.region?.identifier
    }()

    var fmBand: FmScanBand {
        switch fmRegion {
        case .auto: fmBandForRegion(region: Self.timeZoneRegion ?? "")
        case .world: fmBandForRegion(region: "FR")
        case .americas: fmBandForRegion(region: "US")
        case .japan: fmBandForRegion(region: "JP")
        }
    }

    private(set) var scanning = false
    fileprivate(set) var scanProgress: Double = 0
    /// The stations found, by frequency: a device's (remembered), or the
    /// recording's.
    private(set) var stations: [ScanStation] = []

    private var stationsKey: String? {
        switch selection {
        case let .file(url): "fm.stations.file." + url.path
        case .device: "fm.stations.live." + fmRegion.rawValue + "." + (Self.timeZoneRegion ?? "")
        case nil: nil
        }
    }

    /// The DAB ensembles found by a device's scan (and those tuned to since).
    private(set) var ensembles: [ScanEnsemble] = []

    private var ensemblesKey: String? {
        guard case .device = selection else { return nil }
        return "dab.ensembles.live." + (Self.timeZoneRegion ?? "")
    }

    /// A listed station's name: its DAB service's label (16 characters,
    /// never a title), else the name its RDS gave.
    func name(of station: ScanStation) -> String? {
        if let pi = station.pi, let label = dabLabels[UInt32(pi)] { return label }
        return station.name
    }

    /// The listed FM station of a DAB service (its PI is the SId).
    func fmStation(of service: DabService) -> ScanStation? {
        stations.first { $0.pi.map(UInt32.init) == service.sid }
    }

    /// Whether a listed station is also on DAB (a scanned ensemble).
    func isOnDab(_ station: ScanStation) -> Bool {
        station.pi.map { dabLabels[UInt32($0)] != nil } ?? false
    }

    /// The labels of the DAB services scanned (devices, in this country):
    /// for recordings too.
    private func loadDabLabels() {
        var labels: [UInt32: String] = [:]
        if let data = UserDefaults.standard.data(forKey: "dab.ensembles.live." + (Self.timeZoneRegion ?? "")),
           let saved = try? JSONDecoder().decode([SavedEnsemble].self, from: data) {
            for service in saved.flatMap(\.ensemble.services) {
                let label = service.label.trimmingCharacters(in: .whitespaces)
                if !label.isEmpty { labels[service.sid] = label }
            }
        }
        dabLabels = labels
    }

    private func loadStations() {
        loadDabLabels()
        stations = []
        ensembles = []
        if let key = ensemblesKey, let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode([SavedEnsemble].self, from: data) {
            ensembles = saved.map(\.ensemble)
        }
        guard let key = stationsKey, let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONDecoder().decode([SavedStation].self, from: data) else { return }
        // Without the same station twice (a click 50 kHz off was once
        // taken for another): the scan's entry kept.
        var stations: [ScanStation] = []
        for station in saved.map(\.station).sorted(by: { $0.snrDb > $1.snrDb }) where Self.listed(station.frequencyHz, in: stations) == nil {
            stations.append(station)
        }
        self.stations = stations.sorted { $0.frequencyHz < $1.frequencyHz }
        if stations.count != saved.count { saveStations() }
    }

    /// The listed station nearest a frequency, within 75 kHz (the
    /// waterfall's clicks land on a 50 kHz grid, stations on 100 kHz).
    private static func listed(_ hz: Double, in stations: [ScanStation]) -> Int? {
        stations.indices
            .filter { abs(stations[$0].frequencyHz - hz) < 75_000 }
            .min { abs(stations[$0].frequencyHz - hz) < abs(stations[$1].frequencyHz - hz) }
    }

    private func saveEnsembles() {
        guard let key = ensemblesKey,
              let data = try? JSONEncoder().encode(ensembles.map(SavedEnsemble.init)) else { return }
        UserDefaults.standard.set(data, forKey: key)
        loadDabLabels()
    }

    private func saveStations() {
        guard let key = stationsKey,
              let data = try? JSONEncoder().encode(stations.map(SavedStation.init)) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    /// Looks for the band's stations (a device's whole band, a recording's
    /// own), started if stopped.
    func scan() {
        if !running { play() }
        guard let session, band == .fm || isLive, !scanning else { return }
        scanning = true
        scanProgress = 0
        stations = []
        let band = fmBand
        // An RTL-SDR at 2.4 MS/s: fewer windows to cover the band.
        let faster: UInt32? = isRTL && sampleRate < 2_000_000 ? 2_400_000 : nil
        if let faster { sampleRate = faster }
        Task.detached {
            if let faster { try? session.setSampleRate(sampleRate: faster) }
            try? session.scanFm(band: band)
        }
    }

    /// Looks for the DAB ensembles (devices): what was found before is
    /// forgotten.
    func scanDab() {
        if !running { play() }
        guard let session, band == .dab, isLive, !scanning else { return }
        scanning = true
        scanProgress = 0
        ensembles = []
        Task.detached { try? session.scanDab() }
    }

    /// A service of a remembered ensemble: its channel, then the service.
    func play(_ service: DabService, of ensemble: ScanEnsemble) {
        if !running { play() }
        setStation(ensemble.frequencyHz)
        selectService(service.sid)
    }

    fileprivate func scanned(_ ensemble: ScanEnsemble) {
        ensembles.removeAll { $0.channel == ensemble.channel }
        ensembles.append(ensemble)
        ensembles.sort { $0.frequencyHz < $1.frequencyHz }
    }

    fileprivate func scanEnded(_ found: [ScanEnsemble]) {
        scanning = false
        scanProgress = 1
        ensembles = found
        saveEnsembles()
    }

    func cancelScan() {
        try? session?.scanFm(band: nil)
    }

    fileprivate func scanned(_ station: ScanStation) {
        stations.removeAll { abs($0.frequencyHz - station.frequencyHz) < 75_000 }
        stations.append(station)
        stations.sort { $0.frequencyHz < $1.frequencyHz }
    }

    fileprivate func scanEnded(_ found: [ScanStation]) {
        scanning = false
        scanProgress = 1
        stations = found
        saveStations()
    }

    // MARK: Recordings: pause, seek

    func togglePause() {
        guard running, !isLive else { return }
        paused.toggle()
        try? session?.setPaused(paused: paused)
    }

    /// To a position (seconds); started if stopped.
    func seek(to seconds: Double) {
        let target = min(max(seconds, 0), duration ?? .infinity)
        position = target
        guard running else {
            play()
            return
        }
        player.flush()
        rds = nil
        dls = nil
        try? session?.seek(seconds: target)
    }

    /// A station within the captured band (Hz); in the DAB band, the
    /// nearest channel.
    func setStation(_ hz: Double) {
        if Band(centerHz: hz) == .dab {
            setDabChannel(hz)
            return
        }
        guard band == .fm || isLive else { return }
        let wasDab = band == .dab
        let half = Double(sampleRate) / 2 - 120_000
        if isLive, wasDab || abs(hz - centerHz) > half || abs(hz - centerHz) < 100_000 {
            // Retune, the station 300 kHz off the centre (DC spike).
            let center = hz - 300_000
            centerHz = center
            try? session?.tune(centerHz: center)
        }
        guard abs(hz - centerHz) <= Double(sampleRate) / 2 else {
            error = String(format: "%.1f MHz is outside the recording's band", hz / 1e6)
            return
        }
        stationHz = hz
        clearStation()
        try? applyDecoder()
        rememberLive()
    }

    /// Live: the station, for the next time (and per band).
    private func rememberLive() {
        guard isLive else { return }
        UserDefaults.standard.set(stationHz, forKey: "live.station")
        if band != .other { UserDefaults.standard.set(stationHz, forKey: band == .dab ? "live.dab" : "live.fm") }
    }

    private func setDabChannel(_ hz: Double) {
        guard let channel = Self.dabChannel(near: hz) else { return }
        guard channel.frequencyHz != stationHz || band != .dab else { return }
        if isLive {
            // Centred on the channel (its null carrier hides the DC spike).
            centerHz = channel.frequencyHz
            try? session?.tune(centerHz: centerHz)
            // RTL-SDR: DAB's own rate, nothing to resample.
            if isRTL { setSampleRate(2_048_000) }
        } else if abs(channel.frequencyHz - centerHz) + 768_000 > Double(sampleRate) / 2 {
            error = "Channel \(channel.name) is outside the recording's band"
            return
        }
        stationHz = channel.frequencyHz
        clearStation()
        try? applyDecoder()
        rememberLive()
    }

    /// The next or previous station: 100 kHz in FM, a channel in DAB.
    func step(_ direction: Int) {
        if band == .dab, let channel = dabChannel,
           let index = Self.dabChannels.firstIndex(where: { $0.name == channel.name }) {
            let next = index + direction
            if Self.dabChannels.indices.contains(next) { setStation(Self.dabChannels[next].frequencyHz) }
        } else {
            setStation(stationHz + Double(direction) * 100_000)
        }
    }

    /// DAB: the service to play.
    func selectService(_ sid: UInt32?) {
        dabService = sid
        dls = nil
        slide = nil
        player.flush()
        transcript.reset()
        try? session?.setDabService(sid: sid)
        if let sid, let id = ensemble?.id { UserDefaults.standard.set(Int(sid), forKey: "dab.\(id)") }
    }

    /// FM: a digital service next to the station in place of the FM
    /// sound, which stays until the service has sound; nil for FM.
    func selectDigitalService(_ service: UInt16?) {
        guard service != digitalService else { return }
        digitalService = service
        shazamTask?.cancel()
        shazam = .idle
        player.flush()
        transcript.reset()
        try? session?.setDigitalService(service: service)
    }

    func setGain(_ gain: SdrGain) {
        self.gain = gain
        guard let session else { return }
        Task.detached { try? session.setGain(gain: gain.setting) }
    }

    func setBiasTee(_ on: Bool) {
        guard on != biasTee else { return }
        biasTee = on
        guard let session else { return }
        // One at a time, for the last one asked to win.
        biasTeeTask = Task.detached { [weak self, previous = biasTeeTask] in
            await previous?.value
            do {
                try session.setBiasTee(on: on)
            } catch {
                await self?.biasTeeFailed(on, session, "\(error)")
            }
        }
    }

    /// The switch shows what the device does, not what was asked.
    private func biasTeeFailed(_ on: Bool, _ session: RadioSession, _ message: String) {
        guard self.session === session, biasTee == on else { return }
        biasTee = !on
        error = "Bias tee: \(message)"
    }

    func setSampleRate(_ rate: UInt32) {
        guard rate != sampleRate else { return }
        sampleRate = rate
        guard let session else { return }
        Task.detached { try? session.setSampleRate(sampleRate: rate) }
    }

    // MARK: Waterfall

    private(set) var waterfallShown = true

    func showWaterfall(_ shown: Bool) {
        waterfallShown = shown
        if shown { try? session?.startSpectrum(size: 1024, linesPerSecond: 12) } else { try? session?.stopSpectrum() }
    }

    // MARK: Recording

    func toggleIqRecording() {
        guard let session else { return }
        if iqRecording != nil {
            try? session.stopIqRecording()
            iqRecording = nil
        } else {
            iqRecording = try? session.startIqRecording(directory: Self.recordingsFolder.path)
        }
    }

    func toggleAudioRecording(_ kind: AudioRecorder.Kind) {
        if audioRecording != nil {
            stopAudioRecording()
            return
        }
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .gmt, formatOptions: [.withYear, .withMonth, .withDay, .withTime])
        // The PI code, not the station name: many stations scroll text in it.
        let name: String
        if band == .dab {
            // The channel and the service (its SId).
            name = "dab_\(stamp)_\(dabChannel?.name ?? "")" + (dabService.map { String(format: "_%04X", $0) } ?? "")
        } else {
            // As _703 (China Digital Radio), _HD2 (HD Radio).
            let digitalName = digital?.services.first { $0.id == digitalService }.map { "_\($0.name)" } ?? ""
            let pi = rds.flatMap { $0.pi == 0 ? nil : String(format: "_%04X", $0.pi) } ?? ""
            name = String(format: "fm_%@_%.0f", stamp, stationHz) + pi + digitalName
        }
        do {
            let recorder = try AudioRecorder(kind, in: Self.recordingsFolder, name: name)
            bridge?.recorder = recorder
            audioRecording = recorder.url
        } catch {
            self.error = "\(error)"
        }
    }

    private func stopAudioRecording() {
        guard let url = audioRecording else { return }
        bridge?.recorder = nil
        audioRecording = nil
        lastRecorded = url.path
    }

    // MARK: From the session's thread

    fileprivate func received(_ rds: Rds) {
        // Late, from the station before.
        guard abs(rds.stationHz - stationHz) < 1_000 else { return }
        self.rds = rds
        nameListedStation(rds)
    }

    /// The station listened to is in the list without its name (or with a
    /// garbled one, or another PI): what RDS now says goes in, remembered.
    private func nameListedStation(_ rds: Rds) {
        guard band == .fm, !scanning, isLive || selection != nil else { return }
        let ps = rds.station?.trimmingCharacters(in: .whitespaces)
        let name = ps.flatMap { $0.isEmpty || $0.contains("\u{FFFD}") ? nil : $0 }
        let pi = rds.pi == 0 ? nil : rds.pi
        // Without a name yet, a PI that DAB names is enough.
        let namedByDab = pi.map { dabLabels[UInt32($0)] != nil } ?? false
        guard name != nil || namedByDab else { return }
        if let name { namesHeard[name, default: 0] += 1 }
        guard let index = Self.listed(stationHz, in: stations) else {
            // Not found by the scan: heard by chance, added.
            stations.append(ScanStation(frequencyHz: stationHz, snrDb: 0, name: name,
                                        pi: rds.pi == 0 ? nil : rds.pi,
                                        programType: rds.programType == "None" ? nil : rds.programType))
            stations.sort { $0.frequencyHz < $1.frequencyHz }
            saveStations()
            return
        }
        var station = stations[index]
        // Another PI renames it only if both are known.
        let otherPi = pi != nil && station.pi != nil && station.pi != pi
        guard let name else {
            // Only its PI (DAB names it): a new one, or one the scan missed.
            guard otherPi || station.pi == nil else { return }
            if otherPi { station.name = nil }
            station.pi = pi
            stations[index] = station
            saveStations()
            return
        }
        let stale = station.name == nil || station.name!.contains("\u{FFFD}") || otherPi
        // A name that changes (titles): the one most heard, once heard a while.
        let heard = namesHeard.values.reduce(0, +)
        let usual = namesHeard.count > 1 && heard >= 30 ? namesHeard.max { $0.value < $1.value }?.key : nil
        if stale {
            station.name = name
        } else if let usual, usual != station.name {
            station.name = usual
        } else if station.pi == nil, pi != nil {
            // Its PI, unknown to the scan.
        } else {
            return
        }
        station.pi = pi ?? station.pi
        station.programType = rds.programType == "None" ? station.programType : rds.programType
        stations[index] = station
        saveStations()
    }

    fileprivate func received(_ digital: DigitalReception?) {
        // Late, from the station before.
        if let digital, abs(digital.stationHz - stationHz) >= 1_000 { return }
        self.digital = digital
    }

    fileprivate func received(_ ensemble: DabEnsemble) {
        self.ensemble = ensemble
        rememberEnsemble(ensemble)
        // The service last played on this ensemble.
        if dabService == nil, let id = ensemble.id,
           let sid = UserDefaults.standard.object(forKey: "dab.\(id)") as? Int,
           ensemble.services.contains(where: { $0.sid == UInt32(sid) }) {
            selectService(UInt32(sid))
        }
    }

    /// The ensemble tuned to, complete, goes into the list (a device's):
    /// new, or changed since the scan.
    private func rememberEnsemble(_ ensemble: DabEnsemble) {
        guard isLive, !scanning, let channel = dabChannel, let label = ensemble.label,
              !ensemble.services.isEmpty,
              ensemble.services.allSatisfy({ !$0.label.trimmingCharacters(in: .whitespaces).isEmpty }) else { return }
        let entry = ScanEnsemble(channel: channel.name, frequencyHz: channel.frequencyHz, id: ensemble.id,
                                 label: label.trimmingCharacters(in: .whitespaces),
                                 services: ensemble.services.sorted { $0.label < $1.label })
        guard ensembles.first(where: { $0.channel == channel.name }) != entry else { return }
        scanned(entry)
        saveEnsembles()
    }

    fileprivate func received(dls: String) { self.dls = dls }

    fileprivate func received(_ reception: DabReception) { self.reception = reception }

    fileprivate func received(_ slide: DabSlide) {
        if let image = NSImage(data: slide.data) { self.slide = image }
    }

    fileprivate func status(_ level: Float, _ time: Double?, _ position: Double?) {
        levelDbfs = level
        if let time { self.time = time }
        if let position { self.position = position }
    }

    fileprivate func recorded(_ path: String) { lastRecorded = path }

    /// The device's own rates: an unsupported one is replaced.
    fileprivate func received(sampleRates: [UInt32]) {
        guard isLive, !sampleRates.isEmpty else { return }
        deviceRates = sampleRates
        if !sampleRates.contains(sampleRate) {
            setSampleRate(airspyRate(atLeast: band == .dab ? 2_048_000 : 1_000_000))
        }
    }

    fileprivate func failed(_ message: String) {
        error = message
        sessionFailure = message
    }

    fileprivate func ended() {
        guard running else { return }
        let failure = sessionFailure
        stop()
        if let failure { retryLater(failure) }
    }

    // MARK: Devices that fail

    /// A device that failed (claimed by another program, unplugged, an
    /// interrupted transfer): opened again after 1 s, 2 s, 4 s… up to 30 s,
    /// as jet1090 does, until it works or is stopped.
    private func retryLater(_ message: String) {
        guard case .device = selection else { return }
        let delay = restartDelay
        restartDelay = min(restartDelay * 2, 30)
        error = "\(message): trying again in \(Int(delay)) s"
        restartTask?.cancel()
        retrying = true
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, !self.running, case .device = self.selection else { return }
            self.play()
        }
    }

    /// Working a while: the next failure retried after 1 s again.
    private func resetRetriesLater() {
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled, self.running else { return }
            self.restartDelay = 1
            self.restartTask = nil
        }
    }
}

/// The session's listener: audio straight to the player (and a recorder),
/// the rest to the main actor.
final class SessionBridge: SessionListener, @unchecked Sendable {
    private weak var model: RadioModel?
    private let player: AudioPlayer
    private let lock = NSLock()
    private var _recorder: AudioRecorder?

    var recorder: AudioRecorder? {
        get { lock.withLock { _recorder } }
        set { lock.withLock { _recorder = newValue } }
    }

    init(model: RadioModel, player: AudioPlayer) {
        self.model = model
        self.player = player
    }

    private func main(_ work: @escaping @MainActor (RadioModel) -> Void) {
        DispatchQueue.main.async { [weak model] in
            MainActor.assumeIsolated { if let model { work(model) } }
        }
    }

    func onAudio(samples: [Float]) {
        player.push(samples)
        recorder?.write(samples)
    }

    func onRds(rds: Rds) { main { $0.received(rds) } }
    func onDigital(reception: DigitalReception?) { main { $0.received(reception) } }
    func onEnsemble(ensemble: DabEnsemble) { main { $0.received(ensemble) } }
    func onDls(text: String) { main { $0.received(dls: text) } }
    func onReception(reception: DabReception) { main { $0.received(reception) } }
    func onSlide(slide: DabSlide) { main { $0.received(slide) } }
    func onStatus(levelDbfs: Float, time: Double?, position: Double?) { main { $0.status(levelDbfs, time, position) } }

    func onSpectrum(centerHz: Double, sampleRate: UInt32, powerDb: [Float]) {
        main { $0.waterfall.append(centerHz: centerHz, sampleRate: sampleRate, powerDb: powerDb) }
    }

    func onRecorded(path: String) { main { $0.recorded(path) } }
    func onScanProgress(fraction: Float) { main { $0.scanProgress = Double(fraction) } }
    func onScanStation(station: ScanStation) { main { $0.scanned(station) } }
    func onScanDone(stations: [ScanStation]) { main { $0.scanEnded(stations) } }
    func onScanEnsemble(ensemble: ScanEnsemble) { main { $0.scanned(ensemble) } }
    func onScanDabDone(ensembles: [ScanEnsemble]) { main { $0.scanEnded(ensembles) } }
    func onSampleRates(sampleRates: [UInt32]) { main { $0.received(sampleRates: sampleRates) } }
    func onError(message: String) { main { $0.failed(message) } }
    func onStopped() { main { $0.ended() } }
}

/// A scan's station, as remembered.
private struct SavedStation: Codable {
    var frequencyHz: Double
    var snrDb: Float
    var name: String?
    var pi: UInt16?
    var programType: String?

    init(_ s: ScanStation) {
        frequencyHz = s.frequencyHz
        snrDb = s.snrDb
        name = s.name
        pi = s.pi
        programType = s.programType
    }

    var station: ScanStation {
        ScanStation(frequencyHz: frequencyHz, snrDb: snrDb, name: name, pi: pi, programType: programType)
    }
}

/// A DAB scan's ensemble, as remembered.
private struct SavedEnsemble: Codable {
    struct Service: Codable {
        var sid: UInt32
        var label: String
        var bitrate: UInt16?
        var coding: String?
        var protection: String?
    }

    var channel: String
    var frequencyHz: Double
    var id: UInt16?
    var label: String?
    var services: [Service]

    init(_ e: ScanEnsemble) {
        channel = e.channel
        frequencyHz = e.frequencyHz
        id = e.id
        label = e.label
        services = e.services.map {
            Service(sid: $0.sid, label: $0.label, bitrate: $0.bitrate, coding: $0.coding, protection: $0.protection)
        }
    }

    var ensemble: ScanEnsemble {
        ScanEnsemble(channel: channel, frequencyHz: frequencyHz, id: id, label: label,
                     services: services.map {
                         DabService(sid: $0.sid, label: $0.label, bitrate: $0.bitrate,
                                    coding: $0.coding, protection: $0.protection)
                     })
    }
}
