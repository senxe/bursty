import Foundation

/// What `GET /status` reports: the values the camera is really running with,
/// read back from the device, not the values that were asked for.
public struct CameraStatus: Codable, Equatable, Sendable {
    public struct Exposure: Codable, Equatable, Sendable {
        public var mode: String
        public var locked: Bool
        public var adjusting: Bool
        public var iso: Double
        public var durationS: Double

        public init(mode: String, locked: Bool, adjusting: Bool, iso: Double, durationS: Double) {
            self.mode = mode
            self.locked = locked
            self.adjusting = adjusting
            self.iso = iso
            self.durationS = durationS
        }

        enum CodingKeys: String, CodingKey {
            case mode, locked, adjusting, iso
            case durationS = "duration_s"
        }
    }

    public struct WhiteBalance: Codable, Equatable, Sendable {
        public var mode: String
        public var locked: Bool
        public var adjusting: Bool
        public var gains: WhiteBalanceGains

        public init(mode: String, locked: Bool, adjusting: Bool, gains: WhiteBalanceGains) {
            self.mode = mode
            self.locked = locked
            self.adjusting = adjusting
            self.gains = gains
        }
    }

    public struct Focus: Codable, Equatable, Sendable {
        public var mode: String
        public var locked: Bool
        public var adjusting: Bool
        public var lensPosition: Double

        public init(mode: String, locked: Bool, adjusting: Bool, lensPosition: Double) {
            self.mode = mode
            self.locked = locked
            self.adjusting = adjusting
            self.lensPosition = lensPosition
        }

        enum CodingKeys: String, CodingKey {
            case mode, locked, adjusting
            case lensPosition = "lens_position"
        }
    }

    public struct LastFrame: Codable, Equatable, Sendable {
        public var index: UInt64
        public var timestampS: Double
        public var maxValue: Int
        public var saturatedFraction: Double

        public init(index: UInt64, timestampS: Double, maxValue: Int, saturatedFraction: Double) {
            self.index = index
            self.timestampS = timestampS
            self.maxValue = maxValue
            self.saturatedFraction = saturatedFraction
        }

        public init(_ frame: GreenFrame) {
            self.init(
                index: frame.index,
                timestampS: frame.timestampS,
                maxValue: Int(frame.maxValue),
                saturatedFraction: frame.saturatedFraction
            )
        }

        enum CodingKeys: String, CodingKey {
            case index
            case timestampS = "timestamp_s"
            case maxValue = "max"
            case saturatedFraction = "saturated_fraction"
        }
    }

    public var app: String
    public var apiVersion: Int
    public var deviceModel: String
    /// False while the camera is stopped (app in the background, camera in use elsewhere).
    public var running: Bool
    public var exposure: Exposure
    public var whiteBalance: WhiteBalance
    public var focus: Focus
    public var frameRateFps: Double
    public var frameRateFixed: Bool
    public var videoHDR: Bool
    public var autoVideoHDR: Bool
    public var stabilization: String
    public var torch: Bool
    public var frameWidth: Int
    public var frameHeight: Int
    public var crop: CropRect
    public var channel: String
    public var bitDepth: Int
    public var encoding: String
    /// Frame values in darkness, at full scale, and from where they count as saturated.
    public var blackLevel: Int
    public var whiteLevel: Int
    public var saturationLevel: Int
    public var settingsRevision: UInt64
    public var limits: DeviceLimits
    public var lastFrame: LastFrame?
    /// The switch on the phone that stops people (and `POST /lock`) from changing anything.
    public var controlsLocked: Bool = false
    /// When the app's signature runs out and it stops opening (Unix seconds); absent if unknown.
    public var signingExpiresUnixS: Double?
    /// Frames refused since the app started because they were not newer than the last one.
    public var repeatedFrames: Int = 0

    public init(
        deviceModel: String,
        running: Bool,
        exposure: Exposure,
        whiteBalance: WhiteBalance,
        focus: Focus,
        frameRateFps: Double,
        frameRateFixed: Bool,
        videoHDR: Bool,
        autoVideoHDR: Bool,
        stabilization: String,
        torch: Bool,
        crop: CropRect,
        settingsRevision: UInt64,
        limits: DeviceLimits,
        range: SampleRange,
        lastFrame: LastFrame?
    ) {
        self.app = CameraStatus.appName
        self.apiVersion = CameraStatus.currentAPIVersion
        self.deviceModel = deviceModel
        self.running = running
        self.exposure = exposure
        self.whiteBalance = whiteBalance
        self.focus = focus
        self.frameRateFps = frameRateFps
        self.frameRateFixed = frameRateFixed
        self.videoHDR = videoHDR
        self.autoVideoHDR = autoVideoHDR
        self.stabilization = stabilization
        self.torch = torch
        self.frameWidth = limits.frameWidth
        self.frameHeight = limits.frameHeight
        self.crop = crop
        self.channel = "green_sum"
        self.bitDepth = 15
        self.encoding = "raw-u16le"
        self.blackLevel = range.black
        self.whiteLevel = range.white
        self.saturationLevel = range.saturation
        self.settingsRevision = settingsRevision
        self.limits = limits
        self.lastFrame = lastFrame
    }

    public static let appName = "senxe-dose-camera"
    public static let currentAPIVersion = 4

    /// Exposure, white balance and focus are all locked and none is still moving.
    public var allLocked: Bool {
        exposure.locked && whiteBalance.locked && focus.locked
            && !exposure.adjusting && !whiteBalance.adjusting && !focus.adjusting
    }

    enum CodingKeys: String, CodingKey {
        case app
        case apiVersion = "api_version"
        case deviceModel = "device_model"
        case running, exposure
        case whiteBalance = "white_balance"
        case focus
        case frameRateFps = "frame_rate_fps"
        case frameRateFixed = "frame_rate_fixed"
        case videoHDR = "video_hdr"
        case autoVideoHDR = "auto_video_hdr"
        case stabilization, torch
        case frameWidth = "frame_width"
        case frameHeight = "frame_height"
        case crop, channel
        case bitDepth = "bit_depth"
        case encoding
        case blackLevel = "black_level"
        case whiteLevel = "white_level"
        case saturationLevel = "saturation_level"
        case settingsRevision = "settings_revision"
        case limits
        case lastFrame = "last_frame"
        case controlsLocked = "controls_locked"
        case signingExpiresUnixS = "signing_expires_unix_s"
        case repeatedFrames = "repeated_frames"
    }

    public func jsonData() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Encoding plain numbers, strings and booleans cannot fail.
        return (try? encoder.encode(self)) ?? Data("{}".utf8)
    }
}
