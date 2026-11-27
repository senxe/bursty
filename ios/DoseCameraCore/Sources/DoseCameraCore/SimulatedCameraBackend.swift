import Foundation

/// A camera that is not a camera: it makes up frames on a timer and accepts the
/// same requests as the phone. It exists for tests and for trying the computer
/// side on a Mac before the phone is set up. It is never used on the phone.
public final class SimulatedCameraBackend: DoseCameraBackend, @unchecked Sendable {
    public let frames = FrameStore()

    public static let limits = DeviceLimits(
        minISO: 20,
        maxISO: 176,
        minExposureDurationS: 1.0 / 50000.0,
        maxExposureDurationS: 1.0 / fixedFrameRateFps,
        maxWhiteBalanceGain: 4.0,
        frameWidth: 2016,
        frameHeight: 1512
    )

    /// The black and white levels of the iPhone SE (2nd generation) sensor.
    public static let range = SampleRange(sensorBlack: 2112, sensorWhite: 16383)

    private let lock = NSLock()
    private var settings: CameraSettings
    private var revision: UInt64 = 1
    private var index: UInt64 = 0
    private var locked: Bool
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "senxe.dosecamera.simulated")

    /// - Parameter locked: pass false to imitate a camera left on automatic.
    public init(settings: CameraSettings = .initial, locked: Bool = true) {
        self.settings = settings.clamped(to: SimulatedCameraBackend.limits)
        self.locked = locked
    }

    /// Start producing frames at the fixed frame rate.
    public func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / fixedFrameRateFps)
        timer.setEventHandler { [weak self] in
            self?.emitFrame()
        }
        timer.resume()
        self.timer = timer
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    /// Produce one frame now. Tests call this instead of waiting for the timer.
    @discardableResult
    public func emitFrame() -> GreenFrame {
        lock.lock()
        index += 1
        let crop = settings.crop
        let frameIndex = index
        let frameRevision = revision
        let frameLocked = locked
        lock.unlock()
        var pixels = Data(count: crop.pixelCount * 2)
        var maxValue: UInt16 = 0
        pixels.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            let values = buffer.bindMemory(to: UInt16.self)
            for row in 0..<crop.height {
                for column in 0..<crop.width {
                    // A fixed pattern that depends on the position in the whole
                    // frame, so a wrong crop shows up as wrong pixel values.
                    let value = SimulatedCameraBackend.pixelValue(x: crop.x + column, y: crop.y + row)
                    values[row * crop.width + column] = value.littleEndian
                    if value > maxValue { maxValue = value }
                }
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        let frame = GreenFrame(
            index: frameIndex,
            timestampS: now,
            unixTimeS: Date().timeIntervalSince1970,
            crop: crop,
            pixels: pixels,
            maxValue: maxValue,
            saturatedCount: 0,
            cameraLocked: frameLocked,
            settingsRevision: frameRevision
        )
        frames.publish(frame)
        return frame
    }

    /// The value the simulated sensor shows at a frame position: 4224...9223.
    public static func pixelValue(x: Int, y: Int) -> UInt16 {
        UInt16(range.black + (x * 7 + y * 13) % 5000)
    }

    public func currentStatus() -> Result<CameraStatus, SettingsError> {
        lock.lock()
        defer { lock.unlock() }
        return .success(status())
    }

    public func apply(_ patch: SettingsPatch, completion: @escaping (Result<CameraStatus, SettingsError>) -> Void) {
        lock.lock()
        let next = settings.applying(patch)
        do {
            try next.validate(against: SimulatedCameraBackend.limits)
        } catch {
            lock.unlock()
            completion(.failure(error as? SettingsError ?? SettingsError("invalid settings")))
            return
        }
        if next != settings {
            settings = next
            revision += 1
        }
        locked = true
        let result = status()
        lock.unlock()
        completion(.success(result))
    }

    /// Focusing is instant here: the lens stays where it is and the camera is locked.
    public func autoFocusOnce(completion: @escaping (Result<CameraStatus, SettingsError>) -> Void) {
        lock.lock()
        locked = true
        let result = status()
        lock.unlock()
        completion(.success(result))
    }

    /// Must be called with the lock held.
    private func status() -> CameraStatus {
        CameraStatus(
            deviceModel: "simulated-no-camera",
            running: timer != nil,
            exposure: .init(
                mode: locked ? "custom" : "continuous_auto", locked: locked, adjusting: false,
                iso: settings.iso, durationS: settings.exposureDurationS
            ),
            whiteBalance: .init(
                mode: locked ? "locked" : "continuous_auto", locked: locked, adjusting: false,
                gains: settings.whiteBalanceGains
            ),
            focus: .init(
                mode: locked ? "locked" : "continuous_auto", locked: locked, adjusting: false,
                lensPosition: settings.lensPosition
            ),
            frameRateFps: fixedFrameRateFps,
            frameRateFixed: true,
            videoHDR: false,
            autoVideoHDR: false,
            stabilization: "off",
            torch: false,
            crop: settings.crop,
            settingsRevision: revision,
            limits: SimulatedCameraBackend.limits,
            range: SimulatedCameraBackend.range,
            lastFrame: frames.latest.map(CameraStatus.LastFrame.init)
        )
    }
}
