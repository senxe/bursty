import AVFoundation
import CoreGraphics
import DoseCameraCore
import Foundation
import UIKit

/// Chinese when the phone's first language is Chinese, English otherwise.
let showsChinese = (Locale.preferredLanguages.first ?? "").hasPrefix("zh")

/// A message kept in both languages; the screen shows the phone's.
struct Bilingual: Equatable {
    let chinese: String
    let english: String
    /// English messages are written in lower case for logs; the screen capitalises the first letter.
    var text: String { L(chinese, english.prefix(1).uppercased() + english.dropFirst()) }
}

/// The Chinese or the English text, by the phone's language.
func L(_ chinese: String, _ english: String) -> String {
    showsChinese ? chinese : english
}

/// The region's mean brightness at one moment, as a share of the sensor's full scale.
struct BrightnessSample: Equatable {
    let timeS: Double
    let level: Double
}

/// One finished second's mean level; `index` is the whole second it covers.
struct SecondMean: Equatable, Identifiable {
    let index: Int
    let mean: Double
    var id: Int { index }
}

/// Everything the screen shows, and the glue between camera, server and saved settings.
@MainActor
final class AppModel: ObservableObject {
    nonisolated static let port: UInt16 = 8080
    private static let settingsKey = "camera_settings_v2"
    private static let presetsKey = "camera_presets_v1"

    /// The user's own presets, oldest first. Shared with the HTTP routes through `presetStore`.
    @Published private(set) var presets: [CameraPreset]
    private let presetStore: PresetStore

    @Published var settings: CameraSettings
    @Published private(set) var status: CameraStatus?
    /// Brightest value in the region as a share of the sensor's full scale.
    @Published private(set) var frameMaxFraction = 0.0
    @Published private(set) var saturated = false
    @Published private(set) var problemText: Bilingual?
    var problem: String? { problemText?.text }
    @Published private(set) var serverState: HTTPServer.State = .starting
    /// Every text on screen is read again when this changes.
    /// English unless changed in the app (Adjust → Language).
    @Published private(set) var addresses: [String] = []
    /// A computer asked for a frame within the last two seconds.
    @Published private(set) var computerReading = false
    /// Mean brightness of the region in the latest frame, as a share of full scale.
    @Published private(set) var meanFraction = 0.0
    /// The same two numbers, refreshed four times a second so they can be read.
    @Published private(set) var displayMean = 0.0
    @Published private(set) var displayPeak = 0.0
    private var lastDisplayUpdate = -Double.infinity
    /// Mean level of each finished whole second, oldest first, at most `barSeconds`.
    /// A second's value never changes once it has ended; the chart shows only these.
    @Published private(set) var finishedSeconds: [SecondMean] = []
    static let barSeconds = 10
    /// Bottom and top of the bar chart's scale, as shares of full scale, on whole percents.
    /// The bottom only ever moves down and the top only up, so the chart never jumps back
    /// and forth. Both start again when a camera setting changes.
    @Published private(set) var barScale: (bottom: Double, top: Double)?
    private var runningIndex: Int?
    private var runningSum = 0.0
    private var runningCount = 0
    /// While on, no slider, stepper or tap on the picture changes anything.
    /// Any change during a run makes the computer stop, so this is for runs.
    @Published var controlsLocked: Bool {
        didSet {
            UserDefaults.standard.set(controlsLocked, forKey: AppModel.controlsLockedKey)
            phoneControls.locked = controlsLocked
            if controlsLocked != oldValue {
                UIImpactFeedbackGenerator(style: controlsLocked ? .medium : .light).impactOccurred()
            }
        }
    }
    /// When the app's signature runs out (free Apple IDs sign for 7 days); nil if unreadable.
    let signingExpiry: Date? = AppModel.readSigningExpiry()
    /// Address for a computer on the other end of the USB cable.
    let cableAddress: String = AppModel.makeCableAddress()

    private static let controlsLockedKey = "controls_locked_v1"
    private var lastFrameRequest: Date?

    private let controller: CameraController
    /// The lock and the signing date as the HTTP routes see them.
    private let phoneControls = PhoneControls()
    private var api: DoseCameraAPI?
    private var server: HTTPServer?
    private var timer: Timer?
    private var started = false
    private var serverReady = false

    init() {
        let saved = UserDefaults.standard.data(forKey: AppModel.settingsKey)
            .flatMap { try? JSONDecoder().decode(CameraSettings.self, from: $0) }
        let initial = saved ?? .initial
        settings = initial
        controller = CameraController(settings: initial)
        controlsLocked = UserDefaults.standard.bool(forKey: AppModel.controlsLockedKey)
        let savedPresets = AppModel.loadPresets()
        presets = savedPresets
        presetStore = PresetStore(presets: savedPresets)
        presetStore.onChange = { [weak self] list in
            // From the screen or from a computer: keep it, and show it.
            if let data = try? JSONEncoder().encode(list) {
                UserDefaults.standard.set(data, forKey: AppModel.presetsKey)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.presets = list }
            }
        }
        phoneControls.locked = controlsLocked
        phoneControls.signingExpiresUnixS = signingExpiry?.timeIntervalSince1970
        phoneControls.onLockChangedRemotely = { [weak self] locked in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.controlsLocked = locked }
            }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        UIApplication.shared.isIdleTimerDisabled = true

        controller.onFrame = { [weak self] frame in
            MainActor.assumeIsolated {
                guard let self, let status = self.status else { return }
                let range = Double(status.whiteLevel - status.blackLevel)
                self.frameMaxFraction = range > 0 ? Double(Int(frame.maxValue) - status.blackLevel) / range : 0
                self.saturated = Int(frame.maxValue) >= status.saturationLevel
                let mean = AppModel.sampledMean(frame.pixels)
                self.meanFraction = range > 0 ? max(0, (mean - Double(status.blackLevel)) / range) : 0
                self.record(BrightnessSample(timeS: frame.timestampS, level: self.meanFraction))
            }
        }
        controller.onSettingsChanged = { [weak self] settings in
            MainActor.assumeIsolated {
                guard let self else { return }
                if settings != self.settings {
                    // Brightness means something else now: start the chart afresh.
                    self.finishedSeconds = []
                    self.barScale = nil
                }
                self.settings = settings
                if let data = try? JSONEncoder().encode(settings) {
                    UserDefaults.standard.set(data, forKey: AppModel.settingsKey)
                }
            }
        }
        controller.onProblem = { [weak self] problem in
            MainActor.assumeIsolated { self?.problemText = problem }
        }
        controller.start()
        #if targetEnvironment(simulator)
        startFakeTrace()
        #endif

        startServer()

        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    /// The app came back to the front: keep the screen on, lock the camera
    /// again, and reopen the server if iOS closed its port while the app was away.
    func becameActive() {
        UIApplication.shared.isIdleTimerDisabled = true
        if started {
            controller.resume()
            if !serverReady {
                startServer()
            }
        }
    }

    private func startServer() {
        server?.stop()
        serverReady = false
        let api = DoseCameraAPI(backend: controller, controls: phoneControls, presets: presetStore)
        let server = HTTPServer(port: AppModel.port, bonjourType: "_senxe-dosecam._tcp") { [weak self] request, respond in
            if request.path == "/frame" {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.frameRequested() }
                }
            }
            api.handle(request, completion: respond)
        }
        self.api = api
        self.server = server
        server.start { [weak self, weak server] state in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // A server that was replaced still reports that it stopped: ignore it.
                    guard let self, let server, server === self.server else { return }
                    self.serverChanged(state)
                }
            }
        }
    }

    private func serverChanged(_ state: HTTPServer.State) {
        serverState = state
        switch state {
        case .starting:
            break
        case .ready:
            serverReady = true
        case .failed, .stopped:
            serverReady = false
            retryServerSoon()
        }
    }

    var serverText: String {
        switch serverState {
        case .starting: return L("正在启动…", "Starting…")
        case .ready(let port): return L("已开启 · 端口 \(port)", "Running · port \(port)")
        case .failed(let reason): return L("出错，正在重试：\(reason)", "Error, retrying: \(reason)")
        case .stopped: return L("已停止，正在重试", "Stopped, retrying")
        }
    }

    private func retryServerSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.serverReady else { return }
                self.startServer()
            }
        }
    }

    private func refresh() {
        #if targetEnvironment(simulator)
        // The simulator has no camera: show made-up values so the layout can be checked.
        if case .success(let status) = AppModel.layoutPreviewBackend.currentStatus() {
            self.status = status
        }
        #else
        if case .success(let status) = controller.currentStatus() {
            self.status = status
        } else {
            status = nil
        }
        #endif
        addresses = localIPv4Addresses().filter { $0.interface == "en0" }.map { "http://\($0.address):\(AppModel.port)" }
        computerReading = lastFrameRequest.map { Date().timeIntervalSince($0) < 2.0 } ?? false
        controller.relockIfNeeded()
    }

    /// A slider or stepper moved: apply at once, and lock.
    /// Ignored while the controls are locked.
    func change(_ edit: @escaping (inout CameraSettings) -> Void) {
        guard !controlsLocked else { return }
        edit(&settings)
        // Brightness means something else now: start the chart afresh.
        finishedSeconds = []
        barScale = nil
        controller.apply({ current in
            var next = current
            edit(&next)
            return next
        }, clamp: true) { _ in }
    }

    /// "1.0 (1)", from the bundle.
    nonisolated static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    // MARK: Presets

    /// Save what is set now as a new preset. An empty name becomes the next "Preset N".
    func saveCurrentAsPreset(name: String) {
        guard !controlsLocked else { return }
        presetStore.add(name: name, settings: settings) { L("预设 \($0)", "Preset \($0)") }
    }

    func applyPreset(_ preset: CameraPreset) {
        let target = preset.settings
        change { $0 = target }
    }

    /// The settings the app starts with on a new phone.
    func applyDefault() {
        change { $0 = .initial }
    }

    func renamePreset(_ preset: CameraPreset, to name: String) {
        guard !controlsLocked else { return }
        _ = presetStore.rename(id: preset.id, to: name)
    }

    func deletePreset(_ preset: CameraPreset) {
        guard !controlsLocked else { return }
        _ = presetStore.delete(id: preset.id)
    }

    private static func loadPresets() -> [CameraPreset] {
        UserDefaults.standard.data(forKey: presetsKey)
            .flatMap { try? JSONDecoder().decode([CameraPreset].self, from: $0) } ?? []
    }

    func autoFocusOnce() {
        guard !controlsLocked else { return }
        controller.autoFocusOnce()
    }

    /// A computer fetched a frame.
    /// Widens the chart's scale, in whole percents, just enough to hold `level`
    /// with a little room: the bottom never rises and the top never falls.
    private func widenBarScale(toInclude level: Double) {
        let bottom = floor((level - 0.005) * 100) / 100
        let top = ceil((level + 0.005) * 100) / 100
        if let current = barScale {
            barScale = (min(current.bottom, max(0, bottom)), max(current.top, top))
        } else {
            barScale = (max(0, bottom), max(top, max(0, bottom) + 0.02))
        }
    }

    private func frameRequested() {
        lastFrameRequest = Date()
    }

    private func record(_ sample: BrightnessSample) {
        let second = Int(floor(sample.timeS))
        if second != runningIndex {
            if runningIndex != nil, runningCount > 0 {
                var finished = finishedSeconds
                finished.append(SecondMean(index: runningIndex ?? 0, mean: runningSum / Double(runningCount)))
                if finished.count > AppModel.barSeconds {
                    finished.removeFirst(finished.count - AppModel.barSeconds)
                }
                finishedSeconds = finished
                widenBarScale(toInclude: finished.last?.mean ?? 0)
            }
            runningIndex = second
            runningSum = 0
            runningCount = 0
        }
        runningSum += sample.level
        runningCount += 1

        if sample.timeS - lastDisplayUpdate >= 0.1 || sample.timeS < lastDisplayUpdate {
            lastDisplayUpdate = sample.timeS
            displayMean = meanFraction
            displayPeak = frameMaxFraction
        }
    }

    /// Mean of every 7th 16-bit value: plenty for a display, and cheap on the main thread.
    nonisolated private static func sampledMean(_ pixels: Data) -> Double {
        pixels.withUnsafeBytes { raw -> Double in
            let values = raw.bindMemory(to: UInt16.self)
            guard !values.isEmpty else { return 0 }
            var sum: UInt64 = 0
            var count: UInt64 = 0
            var index = 0
            while index < values.count {
                sum += UInt64(UInt16(littleEndian: values[index]))
                count += 1
                index += 7
            }
            return Double(sum) / Double(count)
        }
    }

    /// Whole days left before the signature runs out, rounded down; nil if unknown.
    var signingDaysLeft: Int? {
        guard let signingExpiry else { return nil }
        return Int(floor(signingExpiry.timeIntervalSinceNow / 86_400))
    }

    /// The expiry date in the provisioning profile Xcode embeds in the app.
    /// The profile is a signed container with a plain XML plist inside.
    nonisolated private static func readSigningExpiry() -> Date? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            let data = try? Data(contentsOf: url),
            let start = data.range(of: Data("<?xml".utf8)),
            let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex)
        else { return nil }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        return plist?["ExpirationDate"] as? Date
    }

    /// Over the cable the Mac finds the phone by its name plus ".local"
    /// (checked on 2026-11-23 with the name "iPhone").
    nonisolated private static func makeCableAddress() -> String {
        var name = ProcessInfo.processInfo.hostName
        if name.hasSuffix(".local") { name.removeLast(".local".count) }
        if name.isEmpty || name == "localhost" { name = "iPhone" }
        return "http://\(name).local:\(port)"
    }

    var limits: DeviceLimits? { status?.limits }
    var captureSession: AVCaptureSession { controller.captureSession }

    #if targetEnvironment(simulator)
    private static let layoutPreviewBackend = SimulatedCameraBackend()
    private var fakeClock = 0.0
    private var fakeNextPuff = 0.8
    private var fakePuffs: [(Double, Double)] = []

    /// The simulator has no camera: feed made-up readings with a puff every 2-4 s.
    private func startFakeTrace() {
        Timer.scheduledTimer(withTimeInterval: 1.0 / 25.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.fakeClock += 1.0 / 25.0
                if self.fakeClock >= self.fakeNextPuff {
                    self.fakePuffs.append((self.fakeClock, Double.random(in: 0.03...0.09)))
                    self.fakeNextPuff = self.fakeClock + Double.random(in: 1.8...4.2)
                }
                var level = 0.085 + Double.random(in: -0.0015...0.0015)
                for (start, size) in self.fakePuffs {
                    let age = self.fakeClock - start
                    level += size * (1 - exp(-age / 0.18)) * exp(-age / 1.3)
                }
                self.meanFraction = level
                self.frameMaxFraction = level * 1.6
                self.record(BrightnessSample(timeS: self.fakeClock, level: level))
            }
        }
    }
    #endif

    enum LockState: Equatable {
        case locked
        /// Locked, but a value was changed a moment ago and the sensor is still getting there.
        case settling
        case unlocked(String)
    }

    var lockState: LockState {
        guard let status else { return .unlocked(L("相机还没准备好", "camera not ready yet")) }
        var parts: [String] = []
        if !status.exposure.locked { parts.append(L("曝光", "exposure")) }
        if !status.whiteBalance.locked { parts.append(L("白平衡", "white balance")) }
        if !status.focus.locked { parts.append(L("对焦", "focus")) }
        if !parts.isEmpty { return .unlocked(parts.joined(separator: L("、", ", "))) }
        if status.exposure.adjusting || status.whiteBalance.adjusting || status.focus.adjusting {
            return .settling
        }
        return .locked
    }
}
