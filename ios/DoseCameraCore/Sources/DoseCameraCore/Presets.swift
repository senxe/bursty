import Foundation

/// A named set of camera settings, region included. Values that suit one phone do not
/// necessarily suit another: sensors differ, so a preset belongs to the phone it was made on.
public struct CameraPreset: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var settings: CameraSettings

    public init(id: String = UUID().uuidString, name: String, settings: CameraSettings) {
        self.id = id
        self.name = name
        self.settings = settings
    }

    /// The settings the app starts with. Always there; cannot be renamed or deleted.
    public static let defaultID = "default"
}

/// The presets, shared by the screen and the HTTP routes. Safe to use from any thread.
public final class PresetStore: @unchecked Sendable {
    private let lock = NSLock()
    private var _presets: [CameraPreset]
    /// Called after every change, on the thread that made it, with the user's presets.
    public var onChange: (([CameraPreset]) -> Void)?

    public static let maxNameLength = 40

    public init(presets: [CameraPreset] = []) {
        _presets = presets.filter { $0.id != CameraPreset.defaultID }
    }

    /// The built-in default first, then the user's own, oldest first.
    public var all: [CameraPreset] {
        lock.lock()
        defer { lock.unlock() }
        return [PresetStore.builtIn] + _presets
    }

    /// The user's own presets only.
    public var saved: [CameraPreset] {
        lock.lock()
        defer { lock.unlock() }
        return _presets
    }

    public static let builtIn = CameraPreset(id: CameraPreset.defaultID, name: "Default", settings: .initial)

    /// Find a preset by id, or by name when exactly one has it.
    public func find(_ key: String) -> Result<CameraPreset, SettingsError> {
        let presets = all
        if let match = presets.first(where: { $0.id == key }) { return .success(match) }
        let named = presets.filter { $0.name == key }
        switch named.count {
        case 1: return .success(named[0])
        case 0: return .failure(SettingsError("no preset with the id or name \"\(key)\""))
        default: return .failure(SettingsError("\(named.count) presets are called \"\(key)\": use the id"))
        }
    }

    /// Add a preset. An empty name becomes the next free "Preset N".
    @discardableResult
    public func add(name: String?, settings: CameraSettings, defaultName: (Int) -> String = { "Preset \($0)" })
        -> Result<CameraPreset, SettingsError>
    {
        lock.lock()
        var finalName = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if finalName.isEmpty {
            let used = Set(_presets.map(\.name))
            var number = _presets.count + 1
            while used.contains(defaultName(number)) { number += 1 }
            finalName = defaultName(number)
        }
        guard finalName.count <= PresetStore.maxNameLength else {
            lock.unlock()
            return .failure(SettingsError("a preset name can have at most \(PresetStore.maxNameLength) characters"))
        }
        let preset = CameraPreset(name: finalName, settings: settings)
        _presets.append(preset)
        let snapshot = _presets
        lock.unlock()
        onChange?(snapshot)
        return .success(preset)
    }

    public func rename(id: String, to name: String) -> Result<CameraPreset, SettingsError> {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(SettingsError("the new name is empty")) }
        guard trimmed.count <= PresetStore.maxNameLength else {
            return .failure(SettingsError("a preset name can have at most \(PresetStore.maxNameLength) characters"))
        }
        guard id != CameraPreset.defaultID else { return .failure(SettingsError("the default preset cannot be renamed")) }
        lock.lock()
        guard let index = _presets.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return .failure(SettingsError("no preset with the id \"\(id)\""))
        }
        _presets[index].name = trimmed
        let renamed = _presets[index]
        let snapshot = _presets
        lock.unlock()
        onChange?(snapshot)
        return .success(renamed)
    }

    public func delete(id: String) -> Result<Void, SettingsError> {
        guard id != CameraPreset.defaultID else { return .failure(SettingsError("the default preset cannot be deleted")) }
        lock.lock()
        guard let index = _presets.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return .failure(SettingsError("no preset with the id \"\(id)\""))
        }
        _presets.remove(at: index)
        let snapshot = _presets
        lock.unlock()
        onChange?(snapshot)
        return .success(())
    }
}

extension CameraStatus {
    /// The settings in force, as a preset would keep them.
    public var settings: CameraSettings {
        CameraSettings(
            iso: exposure.iso,
            exposureDurationS: exposure.durationS,
            whiteBalanceGains: whiteBalance.gains,
            lensPosition: focus.lensPosition,
            crop: crop
        )
    }
}

extension SettingsPatch {
    /// Every value of `settings`.
    public init(_ settings: CameraSettings) {
        self.init(
            iso: settings.iso,
            exposureDurationS: settings.exposureDurationS,
            whiteBalanceGains: settings.whiteBalanceGains,
            lensPosition: settings.lensPosition,
            crop: settings.crop
        )
    }
}
