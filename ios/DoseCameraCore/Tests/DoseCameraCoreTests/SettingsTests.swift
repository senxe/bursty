import Foundation
import Testing

@testable import DoseCameraCore

private let limits = SimulatedCameraBackend.limits

@Suite struct CropRectTests {
    @Test func fitsOnlyInsideTheFrame() {
        #expect(CropRect(x: 0, y: 0, width: 1280, height: 720).fits(frameWidth: 1280, frameHeight: 720))
        #expect(CropRect(x: 800, y: 240, width: 480, height: 480).fits(frameWidth: 1280, frameHeight: 720))
        #expect(!CropRect(x: 801, y: 240, width: 480, height: 480).fits(frameWidth: 1280, frameHeight: 720))
        #expect(!CropRect(x: 0, y: 241, width: 480, height: 480).fits(frameWidth: 1280, frameHeight: 720))
        #expect(!CropRect(x: -1, y: 0, width: 10, height: 10).fits(frameWidth: 1280, frameHeight: 720))
        #expect(!CropRect(x: 0, y: 0, width: 0, height: 10).fits(frameWidth: 1280, frameHeight: 720))
    }

    @Test func centeredAndClampedStayInside() {
        #expect(
            CropRect.centered(width: 480, height: 480, frameWidth: 1280, frameHeight: 720)
                == CropRect(x: 400, y: 120, width: 480, height: 480)
        )
        #expect(
            CropRect.centered(width: 5000, height: 5000, frameWidth: 1280, frameHeight: 720)
                == CropRect(x: 0, y: 0, width: 1280, height: 720)
        )
        #expect(
            CropRect(x: 1200, y: -30, width: 480, height: 900).clamped(frameWidth: 1280, frameHeight: 720)
                == CropRect(x: 800, y: 0, width: 480, height: 720)
        )
    }

    @Test func recenteringKeepsTheSizeAndStaysInside() {
        let crop = CropRect(x: 0, y: 0, width: 200, height: 100)
        #expect(
            crop.recentered(atX: 640, y: 360, frameWidth: 1280, frameHeight: 720)
                == CropRect(x: 540, y: 310, width: 200, height: 100)
        )
        #expect(
            crop.recentered(atX: 1279, y: 0, frameWidth: 1280, frameHeight: 720)
                == CropRect(x: 1080, y: 0, width: 200, height: 100)
        )
    }
}

@Suite struct CameraSettingsTests {
    @Test func initialSettingsAreValidForTheSimulatedCamera() throws {
        try CameraSettings.initial.validate(against: limits)
    }

    @Test func outOfRangeValuesAreRefusedWithTheRange() {
        var settings = CameraSettings.initial
        settings.iso = 5000
        #expect(throws: SettingsError("iso 5000.0 is outside 20.0...176.0")) {
            try settings.validate(against: limits)
        }
        settings = .initial
        settings.exposureDurationS = 0.1  // longer than one frame at 30 fps
        #expect(throws: SettingsError.self) { try settings.validate(against: limits) }
        settings = .initial
        settings.whiteBalanceGains.green = 0.5
        #expect(throws: SettingsError.self) { try settings.validate(against: limits) }
        settings = .initial
        settings.lensPosition = 1.2
        #expect(throws: SettingsError.self) { try settings.validate(against: limits) }
        settings = .initial
        settings.crop = CropRect(x: 1600, y: 0, width: 480, height: 480)
        #expect(throws: SettingsError.self) { try settings.validate(against: limits) }
        settings = .initial
        settings.iso = .nan
        #expect(throws: SettingsError.self) { try settings.validate(against: limits) }
    }

    @Test func clampingAlwaysProducesValidSettings() throws {
        let wild = CameraSettings(
            iso: 1e9,
            exposureDurationS: -3,
            whiteBalanceGains: WhiteBalanceGains(red: 99, green: .nan, blue: 0),
            lensPosition: 7,
            crop: CropRect(x: -50, y: 9000, width: 0, height: 100_000)
        )
        let clamped = wild.clamped(to: limits)
        try clamped.validate(against: limits)
        #expect(clamped.iso == limits.maxISO)
        #expect(clamped.exposureDurationS == limits.minExposureDurationS)
        #expect(clamped.whiteBalanceGains == WhiteBalanceGains(red: 4, green: 1, blue: 1))
        #expect(clamped.lensPosition == 1)
    }

    @Test func settingsSurviveSavingAndLoading() throws {
        let data = try JSONEncoder().encode(CameraSettings.initial)
        #expect(try JSONDecoder().decode(CameraSettings.self, from: data) == .initial)
    }

    @Test func patchChangesOnlyWhatItNames() throws {
        let patch = try SettingsPatch.decode(json: Data(#"{"iso": 120, "crop": {"x": 1, "y": 2, "width": 3, "height": 4}}"#.utf8))
        let next = CameraSettings.initial.applying(patch)
        #expect(next.iso == 120)
        #expect(next.crop == CropRect(x: 1, y: 2, width: 3, height: 4))
        #expect(next.exposureDurationS == CameraSettings.initial.exposureDurationS)
        #expect(next.whiteBalanceGains == CameraSettings.initial.whiteBalanceGains)
        #expect(next.lensPosition == CameraSettings.initial.lensPosition)
    }

    @Test func patchRefusesMisspeltKeysAndWrongTypes() {
        #expect(throws: SettingsError.self) { try SettingsPatch.decode(json: Data(#"{"ISO": 320}"#.utf8)) }
        #expect(throws: SettingsError.self) { try SettingsPatch.decode(json: Data(#"{"iso": "bright"}"#.utf8)) }
        #expect(throws: SettingsError.self) { try SettingsPatch.decode(json: Data(#"[1, 2]"#.utf8)) }
        #expect(throws: SettingsError.self) { try SettingsPatch.decode(json: Data("not json".utf8)) }
        #expect(throws: SettingsError.self) {
            try SettingsPatch.decode(json: Data(#"{"white_balance_gains": {"red": 2}}"#.utf8))
        }
    }
}

@Suite struct CameraStatusTests {
    @Test func jsonUsesTheNamesTheComputerSideReads() throws {
        let backend = SimulatedCameraBackend()
        backend.emitFrame()
        let status = try backend.currentStatus().get()
        let object = try #require(try JSONSerialization.jsonObject(with: status.jsonData()) as? [String: Any])
        #expect(object["app"] as? String == "senxe-dose-camera")
        #expect(object["api_version"] as? Int == 4)
        let exposure = try #require(object["exposure"] as? [String: Any])
        #expect(exposure["locked"] as? Bool == true)
        #expect(exposure["adjusting"] as? Bool == false)
        #expect(exposure["iso"] as? Double == 100)
        #expect(exposure["duration_s"] as? Double == 1.0 / 60.0)
        let whiteBalance = try #require(object["white_balance"] as? [String: Any])
        #expect(whiteBalance["locked"] as? Bool == true)
        #expect((whiteBalance["gains"] as? [String: Any])?["green"] as? Double == 1.0)
        let focus = try #require(object["focus"] as? [String: Any])
        #expect(focus["locked"] as? Bool == true)
        #expect(focus["lens_position"] as? Double == 0.5)
        #expect(object["frame_rate_fps"] as? Double == 30)
        #expect(object["frame_rate_fixed"] as? Bool == true)
        #expect(object["video_hdr"] as? Bool == false)
        #expect(object["auto_video_hdr"] as? Bool == false)
        #expect(object["stabilization"] as? String == "off")
        #expect(object["torch"] as? Bool == false)
        #expect(object["channel"] as? String == "green_sum")
        #expect(object["bit_depth"] as? Int == 15)
        #expect(object["saturation_level"] as? Int == 31338)
        #expect(object["settings_revision"] as? Int == 1)
        let crop = try #require(object["crop"] as? [String: Any])
        #expect(crop["width"] as? Int == 480)
        let lastFrame = try #require(object["last_frame"] as? [String: Any])
        #expect(lastFrame["index"] as? Int == 1)
        #expect(status.allLocked)
    }

    @Test func anySingleUnlockedOrMovingPartMeansNotLocked() throws {
        let base = try SimulatedCameraBackend().currentStatus().get()
        var status = base
        status.exposure.locked = false
        #expect(!status.allLocked)
        status = base
        status.whiteBalance.locked = false
        #expect(!status.allLocked)
        status = base
        status.focus.locked = false
        #expect(!status.allLocked)
        status = base
        status.focus.adjusting = true
        #expect(!status.allLocked)
    }
}

@Suite struct PreviewGeometryTests {
    @Test func aspectFitLetterboxesAWideFrame() {
        let fit = PreviewGeometry.aspectFit(frameWidth: 1280, frameHeight: 720, in: CGSize(width: 640, height: 640))
        #expect(fit == CGRect(x: 0, y: 140, width: 640, height: 360))
    }

    @Test func cropRectAndPixelLookupAgree() throws {
        let view = CGSize(width: 640, height: 640)
        let crop = CropRect(x: 400, y: 120, width: 480, height: 480)
        let rect = PreviewGeometry.viewRect(for: crop, frameWidth: 1280, frameHeight: 720, in: view)
        #expect(rect == CGRect(x: 200, y: 200, width: 240, height: 240))
        let pixel = try #require(
            PreviewGeometry.framePixel(at: CGPoint(x: rect.midX, y: rect.midY), frameWidth: 1280, frameHeight: 720, in: view)
        )
        #expect(pixel.x == 640)
        #expect(pixel.y == 360)
        #expect(PreviewGeometry.framePixel(at: CGPoint(x: 10, y: 10), frameWidth: 1280, frameHeight: 720, in: view) == nil)
    }
}
