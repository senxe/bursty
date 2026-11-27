import Foundation
import Testing

@testable import DoseCameraCore

/// A Bayer image with padded rows. Red and blue hold a value that would be
/// noticed at once if it leaked into a sum.
private func makeBayer(
    width: Int, height: Int, paddingBytes: Int, pattern: BayerPattern, green: (Int, Int) -> UInt16
) -> (words: [UInt16], bytesPerRow: Int) {
    let wordsPerRow = width + paddingBytes / 2
    var words = [UInt16](repeating: 0xEEEE, count: wordsPerRow * height)
    for y in 0..<height {
        for x in 0..<width {
            let isGreen = ((x + y) % 2 == 1) == (pattern == .greenTopRight)
            words[y * wordsPerRow + x] = isGreen ? green(x, y) : 13000
        }
    }
    return (words, wordsPerRow * 2)
}

private func values(_ data: Data) -> [UInt16] {
    stride(from: 0, to: data.count, by: 2).map { UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8 }
}

@Suite struct PixelExtractTests {
    @Test(arguments: [BayerPattern.greenTopRight, .greenTopLeft])
    func sumsExactlyTheTwoGreensOfEachBlock(pattern: BayerPattern) throws {
        let image = makeBayer(width: 8, height: 6, paddingBytes: 12, pattern: pattern) { x, y in UInt16(100 * y + x) }
        let crop = CropRect(x: 1, y: 1, width: 3, height: 2)
        let extract = try #require(
            image.words.withUnsafeBytes { buffer in
                PixelExtract.greenSum(
                    bayer: buffer.baseAddress!, bytesPerRow: image.bytesPerRow, sensorWidth: 8, sensorHeight: 6,
                    pattern: pattern, crop: crop, saturation: 30000
                )
            }
        )
        // Block (bx, by): its greens are at columns 2bx and 2bx+1, rows 2by and 2by+1, whichever way round.
        var expected: [UInt16] = []
        for by in 1...2 {
            for bx in 1...3 {
                let rows = 100 * (2 * by) + 100 * (2 * by + 1)
                let columns = 2 * bx + (2 * bx + 1)
                expected.append(UInt16(rows + columns))
            }
        }
        #expect(values(extract.pixels) == expected)
        #expect(extract.maxValue == expected.max())
        #expect(extract.saturatedCount == 0)
    }

    @Test func fullScaleFitsAndSaturationIsCountedFromTheLevel() throws {
        let range = SampleRange(sensorBlack: 2112, sensorWhite: 16383)
        #expect(range.black == 4224 && range.white == 32766 && range.saturation == 31338)
        #expect(range.fraction(of: 4224) == 0 && range.fraction(of: 32766) == 1)
        let level = UInt16(range.saturation)
        // Four blocks: both greens clipped, exactly at the level, just below it, dark.
        let perPixel: [(UInt16, UInt16)] = [(16383, 16383), (level / 2, level / 2), (level / 2, level / 2 - 1), (2112, 2112)]
        let image = makeBayer(width: 8, height: 2, paddingBytes: 0, pattern: .greenTopRight) { x, y in
            y == 0 ? perPixel[x / 2].0 : perPixel[x / 2].1
        }
        let extract = try #require(
            image.words.withUnsafeBytes { buffer in
                PixelExtract.greenSum(
                    bayer: buffer.baseAddress!, bytesPerRow: image.bytesPerRow, sensorWidth: 8, sensorHeight: 2,
                    pattern: .greenTopRight, crop: CropRect(x: 0, y: 0, width: 4, height: 1), saturation: range.saturation
                )
            }
        )
        #expect(values(extract.pixels) == [32766, level, level - 1, 4224])
        #expect(extract.maxValue == 32766)
        #expect(extract.saturatedCount == 2)
    }

    @Test func aRectangleOutsideTheGreenPlaneGivesNothing() {
        let image = makeBayer(width: 8, height: 8, paddingBytes: 0, pattern: .greenTopRight) { _, _ in 1 }
        let result = image.words.withUnsafeBytes { buffer in
            PixelExtract.greenSum(
                bayer: buffer.baseAddress!, bytesPerRow: image.bytesPerRow, sensorWidth: 8, sensorHeight: 8,
                pattern: .greenTopRight, crop: CropRect(x: 2, y: 2, width: 3, height: 1), saturation: 10
            )
        }
        #expect(result == nil)
    }
}

private func frame(_ index: UInt64) -> GreenFrame {
    GreenFrame(
        index: index, timestampS: Double(index) / 30.0, unixTimeS: 0,
        crop: CropRect(x: 0, y: 0, width: 2, height: 1), pixels: Data([1, 0, 2, 0]),
        maxValue: 2, saturatedCount: 0, cameraLocked: true, settingsRevision: 1
    )
}

@Suite struct FrameStoreTests {
    @Test func saturatedFractionIsAShareOfThePixels() {
        let half = GreenFrame(
            index: 1, timestampS: 0, unixTimeS: 0, crop: CropRect(x: 0, y: 0, width: 2, height: 1),
            pixels: Data([255, 127, 3, 0]), maxValue: 32767, saturatedCount: 1, cameraLocked: true, settingsRevision: 1
        )
        #expect(half.saturatedFraction == 0.5)
    }

    @Test func aNewerFrameIsHandedOutAtOnce() async {
        let store = FrameStore()
        store.publish(frame(5))
        let got = await withCheckedContinuation { continuation in
            store.waitForFrame(after: 4, timeoutS: 1) { continuation.resume(returning: $0) }
        }
        #expect(got?.index == 5)
        let any = await withCheckedContinuation { continuation in
            store.waitForFrame(after: nil, timeoutS: 1) { continuation.resume(returning: $0) }
        }
        #expect(any?.index == 5)
    }

    @Test func theSameFrameIsNeverHandedOutTwice() async {
        let store = FrameStore()
        store.publish(frame(5))
        let waiting = Task {
            await withCheckedContinuation { continuation in
                store.waitForFrame(after: 5, timeoutS: 5) { continuation.resume(returning: $0) }
            }
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        store.publish(frame(6))
        #expect(await waiting.value?.index == 6)
    }

    @Test func aFrameNoNewerThanTheLastIsRefusedAndCounted() {
        let store = FrameStore()
        #expect(store.publish(frame(1)))
        // The camera handed the same exposure out again, under a new index.
        let repeated = GreenFrame(
            index: 2, timestampS: frame(1).timestampS, unixTimeS: 0,
            crop: CropRect(x: 0, y: 0, width: 2, height: 1), pixels: Data([1, 0, 2, 0]),
            maxValue: 2, saturatedCount: 0, cameraLocked: true, settingsRevision: 1
        )
        #expect(store.publish(repeated) == false)
        #expect(store.latest?.index == 1)
        #expect(store.repeatedFrames == 1)
        #expect(store.publish(frame(3)))
        #expect(store.latest?.index == 3)
    }

    @Test func knowsWhetherFramesAreWanted() {
        let store = FrameStore()
        #expect(!store.wanted(within: 5))
        store.publish(frame(1))
        store.waitForFrame(after: nil, timeoutS: 1) { _ in }
        #expect(store.wanted(within: 5))
        #expect(!store.wanted(within: 0))
    }

    @Test func waitingGivesUpAfterTheTimeout() async {
        let store = FrameStore()
        store.publish(frame(5))
        let started = Date()
        let got = await withCheckedContinuation { continuation in
            store.waitForFrame(after: 5, timeoutS: 0.1) { continuation.resume(returning: $0) }
        }
        #expect(got == nil)
        #expect(Date().timeIntervalSince(started) >= 0.09)
        // A frame that arrives after the timeout must not call back a second time.
        store.publish(frame(6))
    }
}
