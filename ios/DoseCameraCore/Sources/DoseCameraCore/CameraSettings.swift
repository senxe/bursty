import Foundation

/// The frame rate the camera is pinned to. A fixed rate keeps the exposure
/// time from being stretched by the phone and makes frame spacing predictable.
public let fixedFrameRateFps: Double = 30.0

/// What the numbers in a frame mean. Each value is the sum of the two green
/// sensor pixels of one 2x2 Bayer block, so it runs from about `2 * black` in
/// darkness to `2 * white` at full scale, and is proportional to light above black.
public struct SampleRange: Codable, Equatable, Sendable {
    /// Value of one sensor pixel in complete darkness.
    public var sensorBlack: Int
    /// Largest value one sensor pixel can have.
    public var sensorWhite: Int

    public init(sensorBlack: Int, sensorWhite: Int) {
        self.sensorBlack = sensorBlack
        self.sensorWhite = sensorWhite
    }

    public var black: Int { 2 * sensorBlack }
    public var white: Int { 2 * sensorWhite }
    /// Sums at or above this count as saturated: 95 % of the usable range. The two
    /// greens of a block differ by a few per cent, so by then one may be clipped.
    public var saturation: Int { black + (white - black) * 95 / 100 }

    /// Share of the usable range, 0 at black and 1 at white.
    public func fraction(of value: Int) -> Double {
        white > black ? Double(value - black) / Double(white - black) : 0.0
    }
}

/// A rectangle in pixels of the green plane (half the sensor's width and height),
/// unrotated, origin at top-left.
public struct CropRect: Codable, Equatable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var pixelCount: Int { width * height }

    public func fits(frameWidth: Int, frameHeight: Int) -> Bool {
        width > 0 && height > 0 && x >= 0 && y >= 0
            && x <= frameWidth - width && y <= frameHeight - height
    }

    /// The largest rectangle of the requested size that fits, centred in the frame.
    public static func centered(width: Int, height: Int, frameWidth: Int, frameHeight: Int) -> CropRect {
        let w = max(1, min(width, frameWidth))
        let h = max(1, min(height, frameHeight))
        return CropRect(x: (frameWidth - w) / 2, y: (frameHeight - h) / 2, width: w, height: h)
    }

    /// Shrink and shift the rectangle until it lies inside the frame.
    public func clamped(frameWidth: Int, frameHeight: Int) -> CropRect {
        let w = max(1, min(width, frameWidth))
        let h = max(1, min(height, frameHeight))
        return CropRect(
            x: max(0, min(x, frameWidth - w)),
            y: max(0, min(y, frameHeight - h)),
            width: w,
            height: h
        )
    }

    /// The same size, moved so that its centre is as close to the point as the frame allows.
    public func recentered(atX centerX: Int, y centerY: Int, frameWidth: Int, frameHeight: Int) -> CropRect {
        CropRect(x: centerX - width / 2, y: centerY - height / 2, width: width, height: height)
            .clamped(frameWidth: frameWidth, frameHeight: frameHeight)
    }
}

public struct WhiteBalanceGains: Codable, Equatable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }
}

/// What this camera can be set to. Filled in from the real device on the phone.
public struct DeviceLimits: Codable, Equatable, Sendable {
    public var minISO: Double
    public var maxISO: Double
    public var minExposureDurationS: Double
    /// Already capped at one frame period, so the exposure cannot slow the frame rate.
    public var maxExposureDurationS: Double
    public var maxWhiteBalanceGain: Double
    public var frameWidth: Int
    public var frameHeight: Int

    public init(
        minISO: Double,
        maxISO: Double,
        minExposureDurationS: Double,
        maxExposureDurationS: Double,
        maxWhiteBalanceGain: Double,
        frameWidth: Int,
        frameHeight: Int
    ) {
        self.minISO = minISO
        self.maxISO = maxISO
        self.minExposureDurationS = minExposureDurationS
        self.maxExposureDurationS = maxExposureDurationS
        self.maxWhiteBalanceGain = maxWhiteBalanceGain
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
    }

    enum CodingKeys: String, CodingKey {
        case minISO = "min_iso"
        case maxISO = "max_iso"
        case minExposureDurationS = "min_exposure_duration_s"
        case maxExposureDurationS = "max_exposure_duration_s"
        case maxWhiteBalanceGain = "max_white_balance_gain"
        case frameWidth = "frame_width"
        case frameHeight = "frame_height"
    }
}

public struct SettingsError: Error, Equatable, CustomStringConvertible {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
}

/// Every value the phone would otherwise choose by itself.
public struct CameraSettings: Codable, Equatable, Sendable {
    public var iso: Double
    public var exposureDurationS: Double
    public var whiteBalanceGains: WhiteBalanceGains
    /// 0 is the nearest focus the lens can reach, 1 the farthest.
    public var lensPosition: Double
    public var crop: CropRect

    public init(
        iso: Double,
        exposureDurationS: Double,
        whiteBalanceGains: WhiteBalanceGains,
        lensPosition: Double,
        crop: CropRect
    ) {
        self.iso = iso
        self.exposureDurationS = exposureDurationS
        self.whiteBalanceGains = whiteBalanceGains
        self.lensPosition = lensPosition
        self.crop = crop
    }

    enum CodingKeys: String, CodingKey {
        case iso
        case exposureDurationS = "exposure_duration_s"
        case whiteBalanceGains = "white_balance_gains"
        case lensPosition = "lens_position"
        case crop
    }

    /// A dim, short starting point: far better to begin too dark than saturated.
    public static let initial = CameraSettings(
        iso: 100,
        exposureDurationS: 1.0 / 60.0,
        whiteBalanceGains: WhiteBalanceGains(red: 2.0, green: 1.0, blue: 2.0),
        lensPosition: 0.5,
        crop: CropRect(x: 768, y: 516, width: 480, height: 480)
    )

    /// Refuse anything the device cannot do exactly, and say what it can do.
    public func validate(against limits: DeviceLimits) throws {
        let numbers = [
            iso, exposureDurationS, lensPosition,
            whiteBalanceGains.red, whiteBalanceGains.green, whiteBalanceGains.blue,
        ]
        guard numbers.allSatisfy({ $0.isFinite }) else {
            throw SettingsError("every setting must be a finite number")
        }
        guard iso >= limits.minISO, iso <= limits.maxISO else {
            throw SettingsError("iso \(iso) is outside \(limits.minISO)...\(limits.maxISO)")
        }
        guard exposureDurationS >= limits.minExposureDurationS, exposureDurationS <= limits.maxExposureDurationS else {
            throw SettingsError(
                "exposure_duration_s \(exposureDurationS) is outside "
                    + "\(limits.minExposureDurationS)...\(limits.maxExposureDurationS)"
            )
        }
        for (name, gain) in [
            ("red", whiteBalanceGains.red), ("green", whiteBalanceGains.green), ("blue", whiteBalanceGains.blue),
        ] {
            guard gain >= 1.0, gain <= limits.maxWhiteBalanceGain else {
                throw SettingsError("white balance gain \(name) \(gain) is outside 1.0...\(limits.maxWhiteBalanceGain)")
            }
        }
        guard lensPosition >= 0.0, lensPosition <= 1.0 else {
            throw SettingsError("lens_position \(lensPosition) is outside 0.0...1.0")
        }
        guard crop.fits(frameWidth: limits.frameWidth, frameHeight: limits.frameHeight) else {
            throw SettingsError(
                "crop \(crop.x),\(crop.y) \(crop.width)x\(crop.height) does not fit inside the "
                    + "\(limits.frameWidth)x\(limits.frameHeight) frame"
            )
        }
    }

    /// Pull every value into range. Used for saved settings and for the sliders,
    /// never for a request from the computer (that one is refused instead).
    public func clamped(to limits: DeviceLimits) -> CameraSettings {
        func clamp(_ value: Double, _ low: Double, _ high: Double, fallback: Double) -> Double {
            guard value.isFinite else { return min(max(fallback, low), high) }
            return min(max(value, low), high)
        }
        let maxGain = max(1.0, limits.maxWhiteBalanceGain)
        return CameraSettings(
            iso: clamp(iso, limits.minISO, limits.maxISO, fallback: limits.minISO),
            exposureDurationS: clamp(
                exposureDurationS, limits.minExposureDurationS, limits.maxExposureDurationS,
                fallback: limits.minExposureDurationS
            ),
            whiteBalanceGains: WhiteBalanceGains(
                red: clamp(whiteBalanceGains.red, 1.0, maxGain, fallback: 1.0),
                green: clamp(whiteBalanceGains.green, 1.0, maxGain, fallback: 1.0),
                blue: clamp(whiteBalanceGains.blue, 1.0, maxGain, fallback: 1.0)
            ),
            lensPosition: clamp(lensPosition, 0.0, 1.0, fallback: 0.5),
            crop: crop.clamped(frameWidth: limits.frameWidth, frameHeight: limits.frameHeight)
        )
    }

    public func applying(_ patch: SettingsPatch) -> CameraSettings {
        var next = self
        if let value = patch.iso { next.iso = value }
        if let value = patch.exposureDurationS { next.exposureDurationS = value }
        if let value = patch.whiteBalanceGains { next.whiteBalanceGains = value }
        if let value = patch.lensPosition { next.lensPosition = value }
        if let value = patch.crop { next.crop = value }
        return next
    }
}

/// The body of `POST /lock`: any subset of the settings.
public struct SettingsPatch: Codable, Equatable, Sendable {
    public var iso: Double?
    public var exposureDurationS: Double?
    public var whiteBalanceGains: WhiteBalanceGains?
    public var lensPosition: Double?
    public var crop: CropRect?

    public init(
        iso: Double? = nil,
        exposureDurationS: Double? = nil,
        whiteBalanceGains: WhiteBalanceGains? = nil,
        lensPosition: Double? = nil,
        crop: CropRect? = nil
    ) {
        self.iso = iso
        self.exposureDurationS = exposureDurationS
        self.whiteBalanceGains = whiteBalanceGains
        self.lensPosition = lensPosition
        self.crop = crop
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case iso
        case exposureDurationS = "exposure_duration_s"
        case whiteBalanceGains = "white_balance_gains"
        case lensPosition = "lens_position"
        case crop
    }

    public static var knownKeys: Set<String> { Set(CodingKeys.allCases.map(\.rawValue)) }

    public var isEmpty: Bool {
        iso == nil && exposureDurationS == nil && whiteBalanceGains == nil && lensPosition == nil && crop == nil
    }

    /// Decode a request body. A misspelt key is an error, not something to skip:
    /// the caller would otherwise believe a value was set that never was.
    public static func decode(json body: Data) throws -> SettingsPatch {
        guard let object = try? JSONSerialization.jsonObject(with: body), let dictionary = object as? [String: Any] else {
            throw SettingsError("the body must be a JSON object")
        }
        let unknown = Set(dictionary.keys).subtracting(knownKeys)
        guard unknown.isEmpty else {
            throw SettingsError(
                "unknown keys: \(unknown.sorted().joined(separator: ", ")); "
                    + "allowed: \(knownKeys.sorted().joined(separator: ", "))"
            )
        }
        do {
            return try JSONDecoder().decode(SettingsPatch.self, from: body)
        } catch {
            throw SettingsError("a setting has the wrong type or shape: \(error)")
        }
    }
}
