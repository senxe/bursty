import AVFoundation
import CoreGraphics
import DoseCameraCore
import Foundation
import ImageIO

/// Owns the back camera and keeps everything about it fixed.
///
/// Nothing here is allowed to adapt on its own: exposure is custom (ISO and
/// shutter time set separately), white balance is locked to fixed gains, focus
/// is locked to a lens position, the frame rate is pinned, video HDR and
/// stabilisation are off. An auto-adjusting camera would cancel out the very
/// brightness change the dose is measured from.
///
/// Frames are Bayer RAW photographs, not video. Measured on a real iPhone SE
/// (2nd generation), the video pixels are not a fixed function of light even
/// with everything locked: at one scene, doubling the exposure made the picture
/// darker, and nothing ever reached 250. RAW is the sensor's own reading and was
/// proportional to light. The video output is not read: the screen shows the camera
/// through a preview layer, and the output is kept for its stabilisation status.
final class CameraController: NSObject, DoseCameraBackend, AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCapturePhotoCaptureDelegate, @unchecked Sendable
{
    let frames = FrameStore()

    /// Called on the main queue with every RAW frame that was measured.
    var onFrame: ((GreenFrame) -> Void)?
    /// Called on the main queue whenever the settings in force change.
    var onSettingsChanged: ((CameraSettings) -> Void)?
    /// Called on the main queue with a problem to show, or nil when it is gone.
    var onProblem: ((Bilingual?) -> Void)?

    private let session = AVCaptureSession()
    /// For the on-screen preview layer, which the GPU draws at the full frame rate.
    var captureSession: AVCaptureSession { session }
    private let output = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private let photoQueue = DispatchQueue(label: "senxe.dosecamera.photo")
    private let sessionQueue = DispatchQueue(label: "senxe.dosecamera.session")
    private let videoQueue = DispatchQueue(label: "senxe.dosecamera.video")

    private let stateLock = NSLock()
    // Guarded by stateLock.
    private var device: AVCaptureDevice?
    private var settings: CameraSettings
    private var limits: DeviceLimits?
    private var range = SampleRange(sensorBlack: 0, sensorWhite: 16383)
    private var revision: UInt64 = 1
    private var notReadyReason = "the camera is still starting"
    private var autoFocusRunning = false
    /// Host-clock time of the last change to the device. Frames exposed before a
    /// change can still be on their way for a few frame periods after it.
    private var lastChangeTime = -Double.infinity

    // Only touched on videoQueue.

    // Only touched on photoQueue.
    private var frameIndex: UInt64 = 0
    private var capturing = false
    private var captureToken: UInt64 = 0
    private var shootLoopRunning = false

    init(settings: CameraSettings) {
        self.settings = settings
        super.init()
    }

    // MARK: - Starting

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            self.sessionQueue.async {
                guard granted else {
                    self.fail(
                        english: "camera access was denied in iOS Settings",
                        chinese: "没有相机权限。请到 iPhone 的“设置 → 隐私与安全性 → 相机”里打开“Bursty”。"
                    )
                    return
                }
                self.configure()
            }
        }
    }

    /// Start the camera again after the app comes back to the front.
    func resume() {
        sessionQueue.async {
            self.stateLock.lock()
            let ready = self.device != nil
            self.stateLock.unlock()
            if ready, !self.session.isRunning {
                self.session.startRunning()
            }
            self.relockIfNeeded(force: true)
        }
    }

    private func fail(english: String, chinese: String) {
        stateLock.lock()
        notReadyReason = english
        stateLock.unlock()
        DispatchQueue.main.async { self.onProblem?(Bilingual(chinese: chinese, english: english)) }
    }

    private func configure() {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            fail(english: "this device has no back wide-angle camera", chinese: "这台设备没有后置广角相机（模拟器里没有相机）。")
            return
        }
        session.beginConfiguration()
        session.sessionPreset = .photo
        // Keep plain sRGB; otherwise the session may switch the camera to wide colour by itself.
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                fail(english: "the camera input could not be added", chinese: "无法接入相机输入。")
                return
            }
            session.addInput(input)
        } catch {
            session.commitConfiguration()
            fail(english: "could not open the camera: \(error.localizedDescription)", chinese: "打不开相机：\(error.localizedDescription)")
            return
        }
        // For the preview only; nothing is measured from it.
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: videoQueue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            fail(english: "the video output could not be added", chinese: "无法接入视频输出。")
            return
        }
        session.addOutput(output)
        guard session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            fail(english: "the photo output could not be added", chinese: "无法接入照片输出。")
            return
        }
        session.addOutput(photoOutput)
        if #available(iOS 17.0, *), photoOutput.isZeroShutterLagSupported {
            // Otherwise a photo may be a frame from before it was asked for.
            photoOutput.isZeroShutterLagEnabled = false
        }
        if let connection = output.connection(with: .video), connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .off
        }
        session.commitConfiguration()

        guard rawFormat() != nil else {
            fail(english: "this camera offers no Bayer RAW", chinese: "这台手机的相机不提供 RAW，没法用来测光。")
            return
        }
        let format = device.activeFormat
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let limits = DeviceLimits(
            minISO: Double(format.minISO),
            maxISO: min(Double(format.maxISO), CameraController.analogMaxISO ?? .infinity),
            minExposureDurationS: format.minExposureDuration.seconds,
            // Never longer than one frame, or the phone would slow the frame rate to fit it.
            maxExposureDurationS: min(format.maxExposureDuration.seconds, 1.0 / fixedFrameRateFps),
            maxWhiteBalanceGain: Double(device.maxWhiteBalanceGain),
            // The green plane: one value per 2x2 block of sensor pixels.
            frameWidth: Int(dimensions.width) / 2,
            frameHeight: Int(dimensions.height) / 2
        )
        stateLock.lock()
        // Saved settings may come from another phone or an older version: pull them into range.
        let restored = settings.clamped(to: limits)
        settings = restored
        self.limits = limits
        stateLock.unlock()

        do {
            try lockDevice(device, to: restored)
        } catch {
            let message = (error as? SettingsError)?.message ?? error.localizedDescription
            fail(english: "could not lock the camera: \(message)", chinese: "锁定相机参数失败：\(message)")
            return
        }
        stateLock.lock()
        self.device = device
        stateLock.unlock()
        session.startRunning()
        photoQueue.async { self.startShooting() }
        DispatchQueue.main.async {
            self.onSettingsChanged?(restored)
            self.onProblem?(nil)
        }
    }

    // MARK: - Locking

    /// Put the device into its fully fixed state with these values.
    /// Runs on sessionQueue. The settings must already be valid for the device.
    /// `applied`, if given, is left once each of the three values has reached the sensor.
    private func lockDevice(_ device: AVCaptureDevice, to settings: CameraSettings, applied: DispatchGroup? = nil) throws {
        let format = device.activeFormat
        guard format.videoSupportedFrameRateRanges.contains(where: {
            $0.minFrameRate <= fixedFrameRateFps && fixedFrameRateFps <= $0.maxFrameRate
        }) else {
            throw SettingsError("the camera format cannot run at \(fixedFrameRateFps) frames per second")
        }
        guard device.isExposureModeSupported(.custom) else {
            throw SettingsError("this camera does not support custom exposure")
        }
        guard device.isWhiteBalanceModeSupported(.locked) else {
            throw SettingsError("this camera does not support locked white balance")
        }
        guard device.isFocusModeSupported(.locked), device.isLockingFocusWithCustomLensPositionSupported else {
            throw SettingsError("this camera does not support locking focus at a lens position")
        }

        do {
            try device.lockForConfiguration()
        } catch {
            throw SettingsError("the camera is busy: \(error.localizedDescription)")
        }
        defer { device.unlockForConfiguration() }

        // Stamped before the first change, so that no frame exposed during the
        // changes below can count as settled.
        stateLock.lock()
        lastChangeTime = CameraController.hostTime()
        stateLock.unlock()

        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fixedFrameRateFps))
        device.activeVideoMinFrameDuration = frameDuration
        device.activeVideoMaxFrameDuration = frameDuration

        // The automatic switch has to go first, or the phone turns HDR back on.
        device.automaticallyAdjustsVideoHDREnabled = false
        if format.isVideoHDRSupported {
            device.isVideoHDREnabled = false
        }
        if device.isLowLightBoostSupported {
            device.automaticallyEnablesLowLightBoostWhenAvailable = false
        }
        if device.hasTorch, device.isTorchAvailable, device.torchMode != .off {
            device.torchMode = .off
        }

        // The checks before this call allow for rounding only; a value far out
        // of range was already refused by `CameraSettings.validate`.
        var duration = CMTime(seconds: settings.exposureDurationS, preferredTimescale: 1_000_000_000)
        duration = CMTimeMaximum(duration, format.minExposureDuration)
        duration = CMTimeMinimum(duration, CMTimeMinimum(format.maxExposureDuration, frameDuration))
        let iso = min(max(Float(settings.iso), format.minISO), format.maxISO)
        applied?.enter()
        device.setExposureModeCustom(duration: duration, iso: iso) { _ in applied?.leave() }

        let maxGain = device.maxWhiteBalanceGain
        let gains = AVCaptureDevice.WhiteBalanceGains(
            redGain: min(max(Float(settings.whiteBalanceGains.red), 1.0), maxGain),
            greenGain: min(max(Float(settings.whiteBalanceGains.green), 1.0), maxGain),
            blueGain: min(max(Float(settings.whiteBalanceGains.blue), 1.0), maxGain)
        )
        applied?.enter()
        device.setWhiteBalanceModeLocked(with: gains) { _ in applied?.leave() }

        applied?.enter()
        device.setFocusModeLocked(lensPosition: min(max(Float(settings.lensPosition), 0.0), 1.0)) { _ in applied?.leave() }
    }

    /// A frame exposed less than this long after a change is reported as not settled.
    static let settleTimeS = 0.5
    /// `/status` keeps saying "adjusting" this much longer than the frames do. A
    /// frame reaches the app some tens of milliseconds after it was exposed, so
    /// without the margin the first frame after "settled" could still be an unsettled one.
    static let statusSettleMarginS = 0.3

    private static func hostTime() -> Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }

    /// Must be called with stateLock held. A one-shot autofocus counts as
    /// unsettled until its result has been locked in as the new lens position:
    /// the phone itself reports "locked" as soon as the scan ends.
    private func isSettling(at time: Double, margin: Double = 0.0) -> Bool {
        autoFocusRunning || time - lastChangeTime < CameraController.settleTimeS + margin
    }

    /// Apply settings and lock them.
    /// - Parameter clamp: true for the sliders (pull into range), false for the
    ///   computer (refuse what is out of range).
    func apply(
        _ change: @escaping (CameraSettings) -> CameraSettings,
        clamp: Bool,
        completion: @escaping (Result<CameraStatus, SettingsError>) -> Void
    ) {
        sessionQueue.async {
            self.stateLock.lock()
            guard let device = self.device, let limits = self.limits else {
                let reason = self.notReadyReason
                self.stateLock.unlock()
                completion(.failure(SettingsError("the camera is not ready: \(reason)")))
                return
            }
            let current = self.settings
            self.stateLock.unlock()

            var next = change(current)
            let applied = DispatchGroup()
            do {
                if clamp {
                    next = next.clamped(to: limits)
                } else {
                    try next.validate(against: limits)
                }
                try self.lockDevice(device, to: next, applied: applied)
            } catch {
                completion(.failure(error as? SettingsError ?? SettingsError(error.localizedDescription)))
                return
            }

            self.stateLock.lock()
            let changed = next != self.settings
            if changed {
                self.settings = next
                self.revision += 1
            }
            self.stateLock.unlock()
            if changed || clamp {
                // A slider may have asked for more than the camera can do: show what it got.
                DispatchQueue.main.async { self.onSettingsChanged?(next) }
            }
            // Answer only once the values are really in force; otherwise the status
            // read back here would still be the old one. Bounded, because a stopped
            // camera never reports that a value was reached.
            DispatchQueue.global().async {
                _ = applied.wait(timeout: .now() + 2.0)
                completion(self.currentStatus())
            }
        }
    }

    // DoseCameraBackend: the route used by `POST /lock`.
    func apply(_ patch: SettingsPatch, completion: @escaping (Result<CameraStatus, SettingsError>) -> Void) {
        apply({ $0.applying(patch) }, clamp: false, completion: completion)
    }

    /// Lock again if something outside this app's control put the camera back
    /// on automatic (for example after another app used the camera).
    func relockIfNeeded(force: Bool = false) {
        sessionQueue.async {
            self.stateLock.lock()
            let device = self.device
            let settings = self.settings
            let busy = self.autoFocusRunning
            self.stateLock.unlock()
            guard let device, !busy else { return }
            if force || !CameraController.modesLocked(device) {
                try? self.lockDevice(device, to: settings)
            }
        }
    }

    /// Let the phone focus once on the middle of the measured region, then lock
    /// the lens where it ended up. While this runs the camera reports "not locked".
    /// DoseCameraBackend: the route used by `POST /autofocus`, and the button on the phone.
    func autoFocusOnce(completion: @escaping (Result<CameraStatus, SettingsError>) -> Void = { _ in }) {
        sessionQueue.async {
            self.stateLock.lock()
            let device = self.device
            let limits = self.limits
            let crop = self.settings.crop
            let busy = self.autoFocusRunning
            let reason = self.notReadyReason
            self.stateLock.unlock()
            guard let device, let limits else {
                completion(.failure(SettingsError("the camera is not ready: \(reason)")))
                return
            }
            guard !busy else {
                completion(.failure(SettingsError("already focusing: poll /status until focus.locked is true")))
                return
            }
            guard device.isFocusModeSupported(.autoFocus) else {
                completion(.failure(SettingsError("this camera cannot focus by itself")))
                return
            }
            do {
                try device.lockForConfiguration()
            } catch {
                completion(.failure(SettingsError("could not take hold of the camera: \(error.localizedDescription)")))
                return
            }
            if device.isFocusPointOfInterestSupported {
                // Normalised coordinates of the unrotated frame, the same space the crop uses.
                device.focusPointOfInterest = CGPoint(
                    x: (Double(crop.x) + Double(crop.width) / 2.0) / Double(limits.frameWidth),
                    y: (Double(crop.y) + Double(crop.height) / 2.0) / Double(limits.frameHeight)
                )
            }
            device.focusMode = .autoFocus
            device.unlockForConfiguration()
            self.stateLock.lock()
            self.autoFocusRunning = true
            self.stateLock.unlock()
            completion(self.currentStatus())

            self.sessionQueue.asyncAfter(deadline: .now() + 2.0) {
                let found = Double(device.lensPosition)
                self.stateLock.lock()
                self.autoFocusRunning = false
                self.stateLock.unlock()
                self.apply({ current in
                    var next = current
                    next.lensPosition = found
                    return next
                }, clamp: true) { _ in }
            }
        }
    }

    // MARK: - Reading the state back

    private static func modesLocked(_ device: AVCaptureDevice) -> Bool {
        (device.exposureMode == .custom || device.exposureMode == .locked)
            && device.whiteBalanceMode == .locked
            && device.focusMode == .locked
    }

    private static func fullyLocked(_ device: AVCaptureDevice) -> Bool {
        modesLocked(device) && !device.isAdjustingExposure && !device.isAdjustingWhiteBalance && !device.isAdjustingFocus
    }

    private static func name(_ mode: AVCaptureDevice.ExposureMode) -> String {
        switch mode {
        case .locked: return "locked"
        case .autoExpose: return "auto"
        case .continuousAutoExposure: return "continuous_auto"
        case .custom: return "custom"
        @unknown default: return "unknown"
        }
    }

    private static func name(_ mode: AVCaptureDevice.WhiteBalanceMode) -> String {
        switch mode {
        case .locked: return "locked"
        case .autoWhiteBalance: return "auto"
        case .continuousAutoWhiteBalance: return "continuous_auto"
        @unknown default: return "unknown"
        }
    }

    private static func name(_ mode: AVCaptureDevice.FocusMode) -> String {
        switch mode {
        case .locked: return "locked"
        case .autoFocus: return "auto"
        case .continuousAutoFocus: return "continuous_auto"
        @unknown default: return "unknown"
        }
    }

    static let modelIdentifier: String = {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }()

    /// Above this ISO the sensor's own gain stays where it is and the phone only
    /// multiplies afterwards, which RAW does not contain: measured, ISO 352 and
    /// 704 gave the same RAW values as 176. Nil where it has not been measured.
    static let analogMaxISO: Double? = modelIdentifier == "iPhone12,8" ? 176 : nil

    func currentStatus() -> Result<CameraStatus, SettingsError> {
        stateLock.lock()
        let device = self.device
        let limits = self.limits
        let range = self.range
        let crop = settings.crop
        let revision = self.revision
        let reason = notReadyReason
        let settling = isSettling(at: CameraController.hostTime(), margin: CameraController.statusSettleMarginS)
        stateLock.unlock()
        guard let device, let limits else {
            return .failure(SettingsError("the camera is not ready: \(reason)"))
        }
        let gains = device.deviceWhiteBalanceGains
        let minDuration = device.activeVideoMinFrameDuration
        let maxDuration = device.activeVideoMaxFrameDuration
        let stabilization = output.connection(with: .video)?.activeVideoStabilizationMode ?? .off
        return .success(
            CameraStatus(
                deviceModel: CameraController.modelIdentifier,
                running: session.isRunning,
                exposure: .init(
                    mode: CameraController.name(device.exposureMode),
                    locked: device.exposureMode == .custom || device.exposureMode == .locked,
                    adjusting: device.isAdjustingExposure || settling,
                    iso: Double(device.iso),
                    durationS: device.exposureDuration.seconds
                ),
                whiteBalance: .init(
                    mode: CameraController.name(device.whiteBalanceMode),
                    locked: device.whiteBalanceMode == .locked,
                    adjusting: device.isAdjustingWhiteBalance || settling,
                    gains: WhiteBalanceGains(
                        red: Double(gains.redGain), green: Double(gains.greenGain), blue: Double(gains.blueGain)
                    )
                ),
                focus: .init(
                    mode: CameraController.name(device.focusMode),
                    locked: device.focusMode == .locked,
                    adjusting: device.isAdjustingFocus || settling,
                    lensPosition: Double(device.lensPosition)
                ),
                frameRateFps: minDuration.seconds > 0 ? 1.0 / minDuration.seconds : 0.0,
                frameRateFixed: CMTimeCompare(minDuration, maxDuration) == 0,
                videoHDR: device.isVideoHDREnabled,
                autoVideoHDR: device.automaticallyAdjustsVideoHDREnabled,
                stabilization: stabilization == .off ? "off" : "on",
                torch: device.isTorchActive,
                crop: crop,
                settingsRevision: revision,
                limits: limits,
                range: range,
                lastFrame: frames.latest.map(CameraStatus.LastFrame.init)
            )
        )
    }

    // MARK: - Frames

    private func rawFormat() -> OSType? {
        photoOutput.availableRawPhotoPixelFormatTypes.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
    }

    private static func pattern(of format: OSType) -> BayerPattern? {
        switch format {
        case kCVPixelFormatType_14Bayer_RGGB, kCVPixelFormatType_14Bayer_BGGR: return .greenTopRight
        case kCVPixelFormatType_14Bayer_GRBG, kCVPixelFormatType_14Bayer_GBRG: return .greenTopLeft
        default: return nil
        }
    }

    /// Photograph one after another for as long as somebody wants frames, and
    /// slowly otherwise: enough for the brightness shown on the screen.
    private func startShooting() {
        guard !shootLoopRunning else { return }
        shootLoopRunning = true
        shootNext()
    }

    private func shootNext() {
        guard session.isRunning, let format = rawFormat() else {
            photoQueue.asyncAfter(deadline: .now() + 0.3) { self.shootNext() }
            return
        }
        capturing = true
        captureToken += 1
        let token = captureToken
        let settings = AVCapturePhotoSettings(rawPixelFormatType: format)
        settings.flashMode = .off
        photoOutput.capturePhoto(with: settings, delegate: self)
        // A capture interrupted by the system may never call back.
        photoQueue.asyncAfter(deadline: .now() + 2.0) {
            if self.capturing, self.captureToken == token { self.captureEnded() }
        }
    }

    private func captureEnded() {
        capturing = false
        if frames.wanted(within: 5.0) {
            shootNext()
        } else {
            photoQueue.asyncAfter(deadline: .now() + 0.2) { self.shootNext() }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if error == nil { measure(photo) }
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?
    ) {
        photoQueue.async {
            if self.capturing { self.captureEnded() }
        }
    }

    /// Runs on AVFoundation's photo callback queue, one photo at a time.
    private func measure(_ photo: AVCapturePhoto) {
        guard let pixelBuffer = photo.pixelBuffer,
            let pattern = CameraController.pattern(of: CVPixelBufferGetPixelFormatType(pixelBuffer))
        else { return }
        let captureTime = photo.timestamp.seconds
        let dng = photo.metadata[kCGImagePropertyDNGDictionary as String] as? [String: Any]
        let white = CameraController.firstNumber(dng?[kCGImagePropertyDNGWhiteLevel as String]) ?? 16383
        let black = CameraController.firstNumber(dng?[kCGImagePropertyDNGBlackLevel as String]) ?? 0

        stateLock.lock()
        guard let device else {
            stateLock.unlock()
            return
        }
        range = SampleRange(sensorBlack: black, sensorWhite: white)
        let range = self.range
        let crop = settings.crop
        let revision = self.revision
        // Judged by when the frame was exposed, not by when it reached this code.
        let settling = isSettling(at: captureTime)
        stateLock.unlock()
        let age = CameraController.hostTime() - captureTime
        let locked = CameraController.fullyLocked(device) && !settling

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer),
            let extract = PixelExtract.greenSum(
                bayer: base,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                sensorWidth: CVPixelBufferGetWidth(pixelBuffer),
                sensorHeight: CVPixelBufferGetHeight(pixelBuffer),
                pattern: pattern,
                crop: crop,
                saturation: range.saturation
            )
        else { return }
        photoQueue.async {
            self.frameIndex += 1
            let frame = GreenFrame(
                index: self.frameIndex,
                timestampS: captureTime,
                unixTimeS: Date().timeIntervalSince1970 - age,
                crop: crop,
                pixels: extract.pixels,
                maxValue: extract.maxValue,
                saturatedCount: extract.saturatedCount,
                cameraLocked: locked,
                settingsRevision: revision
            )
            // A repeat of the last exposure is dropped, not shown or served as new light.
            guard self.frames.publish(frame) else { return }
            DispatchQueue.main.async { self.onFrame?(frame) }
        }
    }

    /// DNG levels come as a number, as an array of numbers, or as text.
    private static func firstNumber(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let list = value as? [Any] { return firstNumber(list.first) }
        if let text = value as? String { return Double(text).map(Int.init) }
        return nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Nothing to do: the picture on screen comes from the preview layer.
    }
}
