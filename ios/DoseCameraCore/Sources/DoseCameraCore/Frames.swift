import Foundation

/// One cropped, green-only frame of raw sensor values, exactly as the computer will receive it.
public struct GreenFrame: Equatable, Sendable {
    /// Counts up by one for every frame the camera delivered since the app started.
    public let index: UInt64
    /// Capture time on the phone's monotonic clock, in seconds.
    public let timestampS: Double
    /// The same instant on the phone's wall clock. Not for aligning with the computer.
    public let unixTimeS: Double
    public let crop: CropRect
    /// `crop.width * crop.height` little-endian 16-bit values, row by row from the top-left.
    public let pixels: Data
    public let maxValue: UInt16
    public let saturatedCount: Int
    /// True only if exposure, white balance and focus were all locked and settled for this frame.
    public let cameraLocked: Bool
    /// Changes whenever any setting changes, so the computer can tell.
    public let settingsRevision: UInt64

    public init(
        index: UInt64,
        timestampS: Double,
        unixTimeS: Double,
        crop: CropRect,
        pixels: Data,
        maxValue: UInt16,
        saturatedCount: Int,
        cameraLocked: Bool,
        settingsRevision: UInt64
    ) {
        self.index = index
        self.timestampS = timestampS
        self.unixTimeS = unixTimeS
        self.crop = crop
        self.pixels = pixels
        self.maxValue = maxValue
        self.saturatedCount = saturatedCount
        self.cameraLocked = cameraLocked
        self.settingsRevision = settingsRevision
    }

    public var saturatedFraction: Double {
        crop.pixelCount == 0 ? 0.0 : Double(saturatedCount) / Double(crop.pixelCount)
    }
}

public struct GreenExtract: Equatable, Sendable {
    /// `crop.width * crop.height` little-endian 16-bit values.
    public let pixels: Data
    public let maxValue: UInt16
    public let saturatedCount: Int
}

/// Where the two green pixels sit in a 2x2 Bayer block.
public enum BayerPattern: Sendable {
    /// RGGB or BGGR: greens at top-right and bottom-left.
    case greenTopRight
    /// GRBG or GBRG: greens at top-left and bottom-right.
    case greenTopLeft
}

public enum PixelExtract {
    /// Sum the two greens of every 2x2 Bayer block inside a rectangle.
    ///
    /// `base` points at 16-bit sensor values (at most 14 bits used), `bytesPerRow`
    /// is the stride. The sum is exact: nothing is scaled, averaged or rounded.
    /// Returns nil if the rectangle does not lie inside the green plane.
    public static func greenSum(
        bayer base: UnsafeRawPointer,
        bytesPerRow: Int,
        sensorWidth: Int,
        sensorHeight: Int,
        pattern: BayerPattern,
        crop: CropRect,
        saturation: Int
    ) -> GreenExtract? {
        guard crop.fits(frameWidth: sensorWidth / 2, frameHeight: sensorHeight / 2), bytesPerRow >= 2 * sensorWidth else {
            return nil
        }
        let width = crop.width
        let height = crop.height
        let topOffset = pattern == .greenTopRight ? 1 : 0
        let bottomOffset = 1 - topOffset
        var output = Data(count: width * height * 2)
        var maxValue: UInt16 = 0
        var saturated = 0
        output.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            guard let out = destination.bindMemory(to: UInt16.self).baseAddress else { return }
            for row in 0..<height {
                let top = base.advanced(by: 2 * (crop.y + row) * bytesPerRow).assumingMemoryBound(to: UInt16.self)
                let bottom = base.advanced(by: (2 * (crop.y + row) + 1) * bytesPerRow).assumingMemoryBound(to: UInt16.self)
                let target = out.advanced(by: row * width)
                for column in 0..<width {
                    let x = 2 * (crop.x + column)
                    let value = top[x + topOffset] &+ bottom[x + bottomOffset]
                    target[column] = value.littleEndian
                    if value > maxValue { maxValue = value }
                    if Int(value) >= saturation { saturated += 1 }
                }
            }
        }
        return GreenExtract(pixels: output, maxValue: maxValue, saturatedCount: saturated)
    }
}

/// Holds the newest frame and lets a request wait for the next one.
///
/// Waiting matters: the computer asks for frames one after another, faster than
/// the camera makes them. Without it the same frame would be handed out twice
/// and counted as two measurements.
public final class FrameStore: @unchecked Sendable {
    private struct Waiter {
        let after: UInt64?
        let completion: (GreenFrame?) -> Void
    }

    private let lock = NSLock()
    private var newest: GreenFrame?
    private var _repeatedFrames = 0
    private var waiters: [UInt64: Waiter] = [:]
    private var nextWaiterID: UInt64 = 0
    private var lastRequest = Date.distantPast
    private let timeoutQueue = DispatchQueue(label: "senxe.dosecamera.framestore.timeout")

    public init() {}

    public var latest: GreenFrame? {
        lock.lock()
        defer { lock.unlock() }
        return newest
    }

    /// Whether anybody asked for a frame lately. The phone photographs at full
    /// speed only then, so that it does not heat up between puffs.
    public func wanted(within seconds: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !waiters.isEmpty || Date().timeIntervalSince(lastRequest) < seconds
    }

    /// How many frames were refused because the camera delivered a frame that was
    /// not newer than the one before. iOS can hand the same exposure out twice.
    public var repeatedFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return _repeatedFrames
    }

    /// Hand a frame to whoever waits for one. Returns false, and keeps nothing, when the
    /// frame was exposed no later than the newest one: that is a repeat, not new light.
    @discardableResult
    public func publish(_ frame: GreenFrame) -> Bool {
        lock.lock()
        if let previous = newest, frame.timestampS <= previous.timestampS {
            _repeatedFrames += 1
            lock.unlock()
            return false
        }
        newest = frame
        var ready: [(GreenFrame?) -> Void] = []
        for (id, waiter) in waiters where FrameStore.satisfies(frame, after: waiter.after) {
            ready.append(waiter.completion)
            waiters[id] = nil
        }
        lock.unlock()
        for completion in ready { completion(frame) }
        return true
    }

    /// Call back with the first frame whose index is above `after` (or any frame
    /// if `after` is nil), or with nil if none arrives within the timeout.
    /// The callback runs exactly once, on an arbitrary thread.
    public func waitForFrame(after: UInt64?, timeoutS: Double, completion: @escaping (GreenFrame?) -> Void) {
        lock.lock()
        lastRequest = Date()
        if let frame = newest, FrameStore.satisfies(frame, after: after) {
            lock.unlock()
            completion(frame)
            return
        }
        let id = nextWaiterID
        nextWaiterID += 1
        waiters[id] = Waiter(after: after, completion: completion)
        lock.unlock()
        timeoutQueue.asyncAfter(deadline: .now() + max(0.0, timeoutS)) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let expired = self.waiters.removeValue(forKey: id)
            self.lock.unlock()
            expired?.completion(nil)
        }
    }

    private static func satisfies(_ frame: GreenFrame, after: UInt64?) -> Bool {
        guard let after else { return true }
        return frame.index > after
    }
}
