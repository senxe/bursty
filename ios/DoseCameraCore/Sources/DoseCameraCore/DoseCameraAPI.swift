import Foundation

/// What the HTTP routes need from a camera. The phone implements it with the
/// real camera; `SimulatedCameraBackend` implements it with synthetic frames.
public protocol DoseCameraBackend: AnyObject {
    var frames: FrameStore { get }

    /// The live state of the camera, or why there is none yet.
    func currentStatus() -> Result<CameraStatus, SettingsError>

    /// Change some settings and lock them. Must refuse values the device
    /// cannot reach exactly rather than quietly using the nearest one.
    func apply(_ patch: SettingsPatch, completion: @escaping (Result<CameraStatus, SettingsError>) -> Void)

    /// Focus once on the middle of the crop, then lock the lens where it ended up.
    /// Completes as soon as focusing has started; `focus.locked` turns true when it is done.
    func autoFocusOnce(completion: @escaping (Result<CameraStatus, SettingsError>) -> Void)
}

/// What the phone's own screen holds that the camera does not: the controls lock
/// and when the app's signature runs out. Safe to use from any thread.
public final class PhoneControls: @unchecked Sendable {
    private let lock = NSLock()
    private var _locked: Bool
    private var _signingExpiresUnixS: Double?
    /// Called (on the HTTP server's queue) after a computer locked or unlocked the controls.
    public var onLockChangedRemotely: ((Bool) -> Void)?

    public init(locked: Bool = false, signingExpiresUnixS: Double? = nil) {
        _locked = locked
        _signingExpiresUnixS = signingExpiresUnixS
    }

    public var locked: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _locked }
        set { lock.lock(); _locked = newValue; lock.unlock() }
    }

    public var signingExpiresUnixS: Double? {
        get { lock.lock(); defer { lock.unlock() }; return _signingExpiresUnixS }
        set { lock.lock(); _signingExpiresUnixS = newValue; lock.unlock() }
    }

    /// Fill in the fields of a status that come from here.
    public func annotate(_ status: CameraStatus) -> CameraStatus {
        var status = status
        lock.lock()
        status.controlsLocked = _locked
        status.signingExpiresUnixS = _signingExpiresUnixS
        lock.unlock()
        return status
    }
}

/// Turns a parsed request into a response. No sockets in here.
public final class DoseCameraAPI {
    public static let defaultFrameTimeoutMs = 2000
    public static let maxFrameTimeoutMs = 10000

    private weak var backend: DoseCameraBackend?
    public let controls: PhoneControls
    public let presets: PresetStore

    public init(backend: DoseCameraBackend, controls: PhoneControls = PhoneControls(), presets: PresetStore = PresetStore()) {
        self.backend = backend
        self.controls = controls
        self.presets = presets
    }

    /// Fill in what the camera itself does not know: the phone's controls and the frame count.
    private func finish(_ status: CameraStatus, _ backend: DoseCameraBackend) -> CameraStatus {
        var status = controls.annotate(status)
        status.repeatedFrames = backend.frames.repeatedFrames
        return status
    }

    static let lockedMessage =
        "the controls are locked on the phone, so nothing may be changed: unlock them there, "
        + "or POST /controls {\"locked\": false} if the person running this said so"

    public func handle(_ request: HTTPRequest, completion: @escaping (HTTPResponse) -> Void) {
        guard let backend else {
            completion(.error("the camera has shut down", status: 503))
            return
        }
        switch (request.method, request.path) {
        case ("GET", "/"):
            completion(.text(DoseCameraAPI.help))
        case ("GET", "/status"):
            switch backend.currentStatus() {
            case .success(let status): completion(.json(self.finish(status, backend).jsonData()))
            case .failure(let error): completion(.error(error.message, status: 503))
            }
        case ("POST", "/lock"):
            lock(request, backend: backend, completion: completion)
        case ("POST", "/autofocus"):
            guard !controls.locked else {
                completion(.error(DoseCameraAPI.lockedMessage, status: 423))
                return
            }
            backend.autoFocusOnce { [self, backend] result in
                switch result {
                case .success(let status): completion(.json(self.finish(status, backend).jsonData()))
                case .failure(let error): completion(.error(error.message, status: 422))
                }
            }
        case ("POST", "/controls"):
            setControls(request, backend: backend, completion: completion)
        case ("GET", "/frame"):
            frame(request, backend: backend, completion: completion)
        case ("GET", "/presets"):
            completion(.json(DoseCameraAPI.encode(["presets": presets.all])))
        case ("POST", "/presets"), ("POST", "/presets/apply"), ("POST", "/presets/rename"), ("POST", "/presets/delete"):
            guard !controls.locked else {
                completion(.error(DoseCameraAPI.lockedMessage, status: 423))
                return
            }
            changePresets(request, backend: backend, completion: completion)
        case (_, "/"), (_, "/status"), (_, "/lock"), (_, "/autofocus"), (_, "/controls"), (_, "/frame"),
             (_, "/presets"), (_, "/presets/apply"), (_, "/presets/rename"), (_, "/presets/delete"):
            completion(.error("\(request.method) is not allowed on \(request.path)", status: 405))
        default:
            completion(.error("no such path: \(request.path)", status: 404))
        }
    }

    private struct PresetRequest: Decodable {
        var name: String?
        var id: String?
        var preset: String?
    }

    private func changePresets(_ request: HTTPRequest, backend: DoseCameraBackend, completion: @escaping (HTTPResponse) -> Void) {
        let body = request.body.isEmpty ? Data("{}".utf8) : request.body
        guard let fields = try? JSONDecoder().decode(PresetRequest.self, from: body) else {
            completion(.error("the body must be a JSON object", status: 400))
            return
        }
        func reply(_ result: Result<CameraPreset, SettingsError>) {
            switch result {
            case .success(let preset): completion(.json(DoseCameraAPI.encode(preset)))
            case .failure(let error): completion(.error(error.message, status: 422))
            }
        }
        switch request.path {
        case "/presets":
            switch backend.currentStatus() {
            case .success(let status): reply(presets.add(name: fields.name, settings: status.settings))
            case .failure(let error): completion(.error(error.message, status: 503))
            }
        case "/presets/apply":
            guard let key = fields.preset ?? fields.id ?? fields.name else {
                completion(.error("say which preset: {\"preset\": \"<id or name>\"}", status: 400))
                return
            }
            switch presets.find(key) {
            case .failure(let error):
                completion(.error(error.message, status: 404))
            case .success(let preset):
                backend.apply(SettingsPatch(preset.settings)) { [self, backend] result in
                    switch result {
                    case .success(let status): completion(.json(self.finish(status, backend).jsonData()))
                    case .failure(let error): completion(.error(error.message, status: 422))
                    }
                }
            }
        case "/presets/rename":
            guard let id = fields.id, let name = fields.name else {
                completion(.error("the body must be {\"id\": \"...\", \"name\": \"...\"}", status: 400))
                return
            }
            reply(presets.rename(id: id, to: name))
        default:  // /presets/delete
            guard let id = fields.id else {
                completion(.error("the body must be {\"id\": \"...\"}", status: 400))
                return
            }
            switch presets.delete(id: id) {
            case .success: completion(.json(DoseCameraAPI.encode(["deleted": id])))
            case .failure(let error): completion(.error(error.message, status: 422))
            }
        }
    }

    static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    private func setControls(_ request: HTTPRequest, backend: DoseCameraBackend, completion: @escaping (HTTPResponse) -> Void) {
        struct Body: Decodable { let locked: Bool }
        guard let body = try? JSONDecoder().decode(Body.self, from: request.body) else {
            completion(.error("the body must be {\"locked\": true} or {\"locked\": false}", status: 400))
            return
        }
        let changed = controls.locked != body.locked
        controls.locked = body.locked
        if changed { controls.onLockChangedRemotely?(body.locked) }
        switch backend.currentStatus() {
        case .success(let status): completion(.json(self.finish(status, backend).jsonData()))
        case .failure(let error): completion(.error(error.message, status: 503))
        }
    }

    private func lock(_ request: HTTPRequest, backend: DoseCameraBackend, completion: @escaping (HTTPResponse) -> Void) {
        guard !controls.locked else {
            completion(.error(DoseCameraAPI.lockedMessage, status: 423))
            return
        }
        let patch: SettingsPatch
        do {
            patch = try SettingsPatch.decode(json: request.body)
        } catch let error as SettingsError {
            completion(.error(error.message, status: 400))
            return
        } catch {
            completion(.error("could not read the body", status: 400))
            return
        }
        backend.apply(patch) { [self, backend] result in
            switch result {
            case .success(let status): completion(.json(self.finish(status, backend).jsonData()))
            case .failure(let error): completion(.error(error.message, status: 422))
            }
        }
    }

    private func frame(_ request: HTTPRequest, backend: DoseCameraBackend, completion: @escaping (HTTPResponse) -> Void) {
        var after: UInt64?
        if let raw = request.query["after"] {
            guard let value = UInt64(raw) else {
                completion(.error("after must be a frame index", status: 400))
                return
            }
            after = value
        }
        var timeoutMs = DoseCameraAPI.defaultFrameTimeoutMs
        if let raw = request.query["timeout_ms"] {
            guard let value = Int(raw), value >= 0 else {
                completion(.error("timeout_ms must be a non-negative whole number", status: 400))
                return
            }
            timeoutMs = min(value, DoseCameraAPI.maxFrameTimeoutMs)
        }
        backend.frames.waitForFrame(after: after, timeoutS: Double(timeoutMs) / 1000.0) { frame in
            guard let frame else {
                let what = after.map { "no frame newer than \($0)" } ?? "no frame"
                completion(.error("\(what) within \(timeoutMs) ms: is the camera running and the app in front?", status: 503))
                return
            }
            completion(DoseCameraAPI.response(for: frame))
        }
    }

    public static func response(for frame: GreenFrame) -> HTTPResponse {
        HTTPResponse(
            status: 200,
            headers: [
                "Content-Type": "application/octet-stream",
                "X-Frame-Index": String(frame.index),
                "X-Frame-Timestamp-S": String(format: "%.6f", frame.timestampS),
                "X-Frame-Unix-S": String(format: "%.6f", frame.unixTimeS),
                "X-Frame-Width": String(frame.crop.width),
                "X-Frame-Height": String(frame.crop.height),
                "X-Frame-Channel": "green_sum",
                "X-Frame-Encoding": "raw-u16le",
                "X-Frame-Max": String(frame.maxValue),
                "X-Frame-Saturated-Fraction": String(format: "%.6f", frame.saturatedFraction),
                "X-Crop": "\(frame.crop.x),\(frame.crop.y),\(frame.crop.width),\(frame.crop.height)",
                "X-Camera-Locked": frame.cameraLocked ? "1" : "0",
                "X-Settings-Revision": String(frame.settingsRevision),
            ],
            body: frame.pixels
        )
    }

    static let help = """
        Senxe dose camera

        GET  /status   locked camera parameters, as JSON. Also: controls_locked (the switch on the
                       phone), signing_expires_unix_s (after this the app will not open until it is
                       installed again; absent if unknown), repeated_frames (frames the camera
                       delivered twice and that were therefore dropped).
        POST /lock     set and lock parameters; JSON body with any of:
                       iso, exposure_duration_s, white_balance_gains {red, green, blue},
                       lens_position, crop {x, y, width, height}
                       423 while controls_locked is true.
        POST /autofocus  focus once on the middle of the crop, then lock the lens there. Returns at
                       once; poll /status until focus.locked is true. 423 while controls_locked.
        POST /controls {"locked": true|false}: the same switch as on the phone. Lock it for a run
                       so nobody changes anything by hand; unlock only if a person said so.
        GET  /presets  saved settings sets (region included), the built-in "default" first.
                       A preset suits the phone it was made on; another phone's sensor differs.
        POST /presets  {"name": "..."}: save the settings in force as a new preset (name optional).
        POST /presets/apply   {"preset": "<id or name>"}: set and lock its values; returns /status.
        POST /presets/rename  {"id": "...", "name": "..."}
        POST /presets/delete  {"id": "..."}
                       The four POSTs answer 423 while controls_locked is true.
        GET  /frame    newest frame: cropped; each value is the sum of the two green sensor pixels of a
                       2x2 block, unprocessed and linear in light, 16-bit little-endian, row by row.
                       ?after=N waits for a frame with an index above N; ?timeout_ms=M bounds the wait.
                       Size, capture time and frame index are in the X-Frame-* response headers.

        """
}
