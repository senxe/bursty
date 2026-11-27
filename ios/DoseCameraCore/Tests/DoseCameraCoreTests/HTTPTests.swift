import Foundation
import Testing

@testable import DoseCameraCore

@Suite struct HTTPParserTests {
    @Test func parsesAGetWithAQuery() {
        let raw = Data("GET /frame?after=12&timeout_ms=500 HTTP/1.1\r\nHost: phone:8080\r\nAccept: */*\r\n\r\n".utf8)
        #expect(
            HTTPParser.parse(raw)
                == .complete(
                    HTTPRequest(
                        method: "GET", path: "/frame", query: ["after": "12", "timeout_ms": "500"],
                        headers: ["host": "phone:8080", "accept": "*/*"]
                    ),
                    consumed: raw.count
                )
        )
    }

    @Test func waitsForTheWholeBody() {
        let head = "POST /lock HTTP/1.1\r\nContent-Length: 12\r\nContent-Type: application/json\r\n\r\n"
        #expect(HTTPParser.parse(Data("POST /lock HTT".utf8)) == .incomplete)
        #expect(HTTPParser.parse(Data((head + "{\"iso\"").utf8)) == .incomplete)
        guard case .complete(let request, _) = HTTPParser.parse(Data((head + "{\"iso\": 100}").utf8)) else {
            Issue.record("expected a complete request")
            return
        }
        #expect(request.method == "POST")
        #expect(request.path == "/lock")
        #expect(request.body == Data("{\"iso\": 100}".utf8))
    }

    @Test func worksOnASliceThatDoesNotStartAtZero() {
        let padded = Data("xxxxGET /status HTTP/1.1\r\n\r\n".utf8)
        guard case .complete(let request, _) = HTTPParser.parse(padded[4...]) else {
            Issue.record("expected a complete request")
            return
        }
        #expect(request.path == "/status")
    }

    @Test func saysWhereTheNextRequestStarts() {
        let first = Data("POST /lock HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}".utf8)
        let both = first + Data("GET /status HTTP/1.1\r\nConnection: close\r\n\r\n".utf8)
        guard case .complete(let one, let used) = HTTPParser.parse(both),
            case .complete(let two, _) = HTTPParser.parse(Data(both.dropFirst(used)))
        else {
            Issue.record("expected two complete requests")
            return
        }
        #expect(used == first.count)
        #expect(one.path == "/lock" && one.wantsKeepAlive)
        #expect(two.path == "/status" && !two.wantsKeepAlive)
    }

    @Test func refusesMalformedAndOversizedRequests() {
        #expect(HTTPParser.parse(Data("nonsense\r\n\r\n".utf8)) == .invalid("malformed request line"))
        #expect(HTTPParser.parse(Data("GET / HTTP/1.1\r\nbroken\r\n\r\n".utf8)) == .invalid("malformed header line"))
        #expect(
            HTTPParser.parse(Data("POST /lock HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n".utf8))
                == .invalid("request body too large")
        )
        #expect(
            HTTPParser.parse(Data("POST /lock HTTP/1.1\r\nContent-Length: -4\r\n\r\n".utf8)) == .invalid("bad Content-Length")
        )
        #expect(
            HTTPParser.parse(Data("POST /lock HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
                == .invalid("chunked request bodies are not supported")
        )
        #expect(HTTPParser.parse(Data(repeating: 65, count: 20_000)) == .invalid("request header too large"))
    }

    @Test func responseCarriesLengthAndClosesTheConnection() throws {
        let wire = HTTPResponse(status: 200, headers: ["X-Frame-Index": "7"], body: Data([1, 2, 3])).serialized()
        let split = try #require(wire.range(of: Data("\r\n\r\n".utf8)))
        let head = try #require(String(data: wire[..<split.lowerBound], encoding: .utf8))
        #expect(head.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(head.contains("Content-Length: 3"))
        #expect(head.contains("Connection: close"))
        #expect(String(decoding: HTTPResponse(status: 200).serialized(keepAlive: true), as: UTF8.self).contains("Connection: keep-alive"))
        #expect(head.contains("Cache-Control: no-store"))
        #expect(head.contains("X-Frame-Index: 7"))
        #expect([UInt8](wire[split.upperBound...]) == [1, 2, 3])
    }
}

private func send(_ api: DoseCameraAPI, _ request: HTTPRequest) async -> HTTPResponse {
    await withCheckedContinuation { continuation in
        api.handle(request) { continuation.resume(returning: $0) }
    }
}

private func errorMessage(_ response: HTTPResponse) -> String? {
    (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["error"] as? String
}

@Suite struct DoseCameraAPITests {
    @Test func statusReportsTheLockedCamera() async throws {
        let backend = SimulatedCameraBackend()
        let api = DoseCameraAPI(backend: backend)
        let response = await send(api, HTTPRequest(method: "GET", path: "/status"))
        #expect(response.status == 200)
        #expect(response.headers["Content-Type"] == "application/json")
        let status = try JSONDecoder().decode(CameraStatus.self, from: response.body)
        #expect(status.allLocked)
        #expect(status.exposure.iso == 100)
        #expect(status.repeatedFrames == 0)
    }

    @Test func frameIsTheCroppedGreenBytesWithItsTimestampAndIndex() async throws {
        let backend = SimulatedCameraBackend()
        let api = DoseCameraAPI(backend: backend)
        let crop = CropRect(x: 5, y: 9, width: 4, height: 3)
        let locked = await send(
            api,
            HTTPRequest(method: "POST", path: "/lock", body: try JSONEncoder().encode(SettingsPatch(crop: crop)))
        )
        #expect(locked.status == 200)
        let sent = backend.emitFrame()
        let response = await send(api, HTTPRequest(method: "GET", path: "/frame"))
        #expect(response.status == 200)
        #expect(response.headers["Content-Type"] == "application/octet-stream")
        #expect(response.headers["X-Frame-Index"] == "1")
        #expect(response.headers["X-Frame-Width"] == "4")
        #expect(response.headers["X-Frame-Height"] == "3")
        #expect(response.headers["X-Frame-Channel"] == "green_sum")
        #expect(response.headers["X-Frame-Encoding"] == "raw-u16le")
        #expect(response.headers["X-Crop"] == "5,9,4,3")
        #expect(response.headers["X-Camera-Locked"] == "1")
        #expect(response.headers["X-Settings-Revision"] == "2")
        #expect(response.headers["X-Frame-Timestamp-S"] == String(format: "%.6f", sent.timestampS))
        var expected: [UInt16] = []
        for y in 9..<12 {
            for x in 5..<9 { expected.append(SimulatedCameraBackend.pixelValue(x: x, y: y)) }
        }
        #expect(response.body == expected.reduce(into: Data()) { $0.append(contentsOf: [UInt8($1 & 255), UInt8($1 >> 8)]) })
    }

    @Test func frameAfterWaitsForTheNextFrameAndTimesOutWith503() async {
        let backend = SimulatedCameraBackend()
        let api = DoseCameraAPI(backend: backend)
        backend.emitFrame()
        let stale = await send(api, HTTPRequest(method: "GET", path: "/frame", query: ["after": "1", "timeout_ms": "50"]))
        #expect(stale.status == 503)
        #expect(errorMessage(stale)?.contains("no frame newer than 1") == true)
        let waiting = Task { await send(api, HTTPRequest(method: "GET", path: "/frame", query: ["after": "1"])) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        backend.emitFrame()
        #expect(await waiting.value.headers["X-Frame-Index"] == "2")
    }

    @Test func anUnlockedCameraIsFlaggedOnEveryFrame() async {
        let backend = SimulatedCameraBackend(locked: false)
        let api = DoseCameraAPI(backend: backend)
        backend.emitFrame()
        let response = await send(api, HTTPRequest(method: "GET", path: "/frame"))
        #expect(response.headers["X-Camera-Locked"] == "0")
    }

    @Test func lockSetsValuesLocksAndBumpsTheRevision() async throws {
        let backend = SimulatedCameraBackend(locked: false)
        let api = DoseCameraAPI(backend: backend)
        let body = Data(#"{"iso": 150, "exposure_duration_s": 0.004, "lens_position": 0.25}"#.utf8)
        let response = await send(api, HTTPRequest(method: "POST", path: "/lock", body: body))
        #expect(response.status == 200)
        let status = try JSONDecoder().decode(CameraStatus.self, from: response.body)
        #expect(status.allLocked)
        #expect(status.exposure.iso == 150)
        #expect(status.exposure.durationS == 0.004)
        #expect(status.focus.lensPosition == 0.25)
        #expect(status.settingsRevision == 2)
    }

    @Test func lockRefusesWhatTheCameraCannotDo() async throws {
        let backend = SimulatedCameraBackend()
        let api = DoseCameraAPI(backend: backend)
        let tooBright = await send(api, HTTPRequest(method: "POST", path: "/lock", body: Data(#"{"iso": 99999}"#.utf8)))
        #expect(tooBright.status == 422)
        #expect(errorMessage(tooBright)?.contains("iso") == true)
        let misspelt = await send(api, HTTPRequest(method: "POST", path: "/lock", body: Data(#"{"isoo": 100}"#.utf8)))
        #expect(misspelt.status == 400)
        let notJSON = await send(api, HTTPRequest(method: "POST", path: "/lock", body: Data("iso=100".utf8)))
        #expect(notJSON.status == 400)
        // Nothing changed.
        #expect(try backend.currentStatus().get().settingsRevision == 1)
    }

    @Test func lockedControlsRefuseChangesAndShowInTheStatus() async throws {
        let backend = SimulatedCameraBackend()
        let controls = PhoneControls(locked: true, signingExpiresUnixS: 1_800_000_000)
        let api = DoseCameraAPI(backend: backend, controls: controls)
        let status = try JSONDecoder().decode(
            CameraStatus.self, from: await send(api, HTTPRequest(method: "GET", path: "/status")).body)
        #expect(status.controlsLocked)
        #expect(status.signingExpiresUnixS == 1_800_000_000)
        let refused = await send(api, HTTPRequest(method: "POST", path: "/lock", body: Data(#"{"iso": 150}"#.utf8)))
        #expect(refused.status == 423)
        #expect(errorMessage(refused)?.contains("locked") == true)
        #expect(await send(api, HTTPRequest(method: "POST", path: "/autofocus")).status == 423)
        #expect(try backend.currentStatus().get().settingsRevision == 1)
    }

    @Test func controlsCanBeLockedAndUnlockedFromTheComputer() async throws {
        let backend = SimulatedCameraBackend()
        let controls = PhoneControls()
        var told: [Bool] = []
        controls.onLockChangedRemotely = { told.append($0) }
        let api = DoseCameraAPI(backend: backend, controls: controls)
        let on = await send(api, HTTPRequest(method: "POST", path: "/controls", body: Data(#"{"locked": true}"#.utf8)))
        #expect(on.status == 200)
        #expect(try JSONDecoder().decode(CameraStatus.self, from: on.body).controlsLocked)
        #expect(controls.locked)
        let off = await send(api, HTTPRequest(method: "POST", path: "/controls", body: Data(#"{"locked": false}"#.utf8)))
        #expect(try JSONDecoder().decode(CameraStatus.self, from: off.body).controlsLocked == false)
        #expect(told == [true, false])
        #expect(await send(api, HTTPRequest(method: "POST", path: "/controls", body: Data("{}".utf8))).status == 400)
        #expect(await send(api, HTTPRequest(method: "GET", path: "/controls")).status == 405)
    }

    @Test func autofocusLocksTheCamera() async throws {
        let backend = SimulatedCameraBackend(locked: false)
        let api = DoseCameraAPI(backend: backend)
        let response = await send(api, HTTPRequest(method: "POST", path: "/autofocus"))
        #expect(response.status == 200)
        #expect(try JSONDecoder().decode(CameraStatus.self, from: response.body).focus.locked)
        #expect(await send(api, HTTPRequest(method: "GET", path: "/autofocus")).status == 405)
    }

    @Test func presetsCanBeSavedListedAppliedRenamedAndDeleted() async throws {
        let backend = SimulatedCameraBackend()
        let store = PresetStore()
        var changes = 0
        store.onChange = { _ in changes += 1 }
        let api = DoseCameraAPI(backend: backend, presets: store)
        func json(_ response: HTTPResponse) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        }

        // Save the settings in force under a name.
        _ = await send(api, HTTPRequest(method: "POST", path: "/lock", body: Data(#"{"iso": 150}"#.utf8)))
        let saved = await send(api, HTTPRequest(method: "POST", path: "/presets", body: Data(#"{"name": "Fluorescein plate"}"#.utf8)))
        #expect(saved.status == 200)
        let preset = try JSONDecoder().decode(CameraPreset.self, from: saved.body)
        #expect(preset.name == "Fluorescein plate")
        #expect(preset.settings.iso == 150)
        // Without a name it gets the next free one.
        let unnamed = try JSONDecoder().decode(
            CameraPreset.self, from: await send(api, HTTPRequest(method: "POST", path: "/presets")).body)
        #expect(unnamed.name == "Preset 2")

        // Listed after the built-in default.
        let list = try json(await send(api, HTTPRequest(method: "GET", path: "/presets")))
        let names = (list["presets"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        #expect(names == ["Default", "Fluorescein plate", "Preset 2"])

        // Apply the default, then the saved one by name.
        let toDefault = await send(api, HTTPRequest(method: "POST", path: "/presets/apply", body: Data(#"{"preset": "default"}"#.utf8)))
        #expect(try JSONDecoder().decode(CameraStatus.self, from: toDefault.body).exposure.iso == 100)
        let back = await send(api, HTTPRequest(method: "POST", path: "/presets/apply", body: Data(#"{"preset": "Fluorescein plate"}"#.utf8)))
        #expect(try JSONDecoder().decode(CameraStatus.self, from: back.body).exposure.iso == 150)
        let missing = await send(api, HTTPRequest(method: "POST", path: "/presets/apply", body: Data(#"{"preset": "nope"}"#.utf8)))
        #expect(missing.status == 404)

        // Rename and delete; the default can be neither.
        let renamed = await send(api, HTTPRequest(
            method: "POST", path: "/presets/rename", body: Data(#"{"id": "\#(preset.id)", "name": "FITC"}"#.utf8)))
        #expect(try JSONDecoder().decode(CameraPreset.self, from: renamed.body).name == "FITC")
        #expect(await send(api, HTTPRequest(
            method: "POST", path: "/presets/rename", body: Data(#"{"id": "default", "name": "x"}"#.utf8))).status == 422)
        #expect(await send(api, HTTPRequest(
            method: "POST", path: "/presets/delete", body: Data(#"{"id": "\#(unnamed.id)"}"#.utf8))).status == 200)
        #expect(store.saved.map(\.name) == ["FITC"])
        #expect(changes == 4)

        // Locked controls refuse every change, reading still works.
        api.controls.locked = true
        #expect(await send(api, HTTPRequest(method: "POST", path: "/presets")).status == 423)
        #expect(await send(api, HTTPRequest(
            method: "POST", path: "/presets/apply", body: Data(#"{"preset": "default"}"#.utf8))).status == 423)
        #expect(await send(api, HTTPRequest(method: "GET", path: "/presets")).status == 200)
        #expect(await send(api, HTTPRequest(method: "GET", path: "/presets/apply")).status == 405)
    }

    @Test func wrongPathsMethodsAndQueriesAreRefused() async {
        let backend = SimulatedCameraBackend()
        let api = DoseCameraAPI(backend: backend)
        #expect(await send(api, HTTPRequest(method: "GET", path: "/nope")).status == 404)
        #expect(await send(api, HTTPRequest(method: "GET", path: "/lock")).status == 405)
        #expect(await send(api, HTTPRequest(method: "POST", path: "/frame")).status == 405)
        #expect(await send(api, HTTPRequest(method: "GET", path: "/frame", query: ["after": "soon"])).status == 400)
        #expect(await send(api, HTTPRequest(method: "GET", path: "/frame", query: ["timeout_ms": "-1"])).status == 400)
        #expect(await send(api, HTTPRequest(method: "GET", path: "/")).status == 200)
    }
}

/// The real server on a real loopback socket, asked by URLSession.
@Suite(.serialized) struct HTTPServerTests {
    private func startServer(_ backend: SimulatedCameraBackend) async throws -> (HTTPServer, DoseCameraAPI, URL) {
        let api = DoseCameraAPI(backend: backend)
        let server = HTTPServer(port: 0) { request, respond in
            api.handle(request, completion: respond)
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            server.start { state in
                guard !resumed else { return }
                switch state {
                case .ready(let port):
                    resumed = true
                    continuation.resume(returning: port)
                case .failed(let reason):
                    resumed = true
                    continuation.resume(throwing: SettingsError(reason))
                default:
                    break
                }
            }
        }
        return (server, api, try #require(URL(string: "http://127.0.0.1:\(port)")))
    }

    @Test func servesStatusFrameAndLockOverTCP() async throws {
        let backend = SimulatedCameraBackend()
        let (server, api, base) = try await startServer(backend)
        defer { server.stop() }
        _ = api
        backend.emitFrame()

        let (statusBody, statusResponse) = try await URLSession.shared.data(from: base.appendingPathComponent("status"))
        #expect((statusResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(try JSONDecoder().decode(CameraStatus.self, from: statusBody).allLocked)

        var lock = URLRequest(url: base.appendingPathComponent("lock"))
        lock.httpMethod = "POST"
        lock.httpBody = Data(#"{"crop": {"x": 0, "y": 0, "width": 640, "height": 400}}"#.utf8)
        let (_, lockResponse) = try await URLSession.shared.data(for: lock)
        #expect((lockResponse as? HTTPURLResponse)?.statusCode == 200)

        // 512 000 bytes: far more than one TCP segment, so this checks the body is sent whole.
        let sent = backend.emitFrame()
        let (frameBody, frameResponse) = try await URLSession.shared.data(from: base.appendingPathComponent("frame"))
        let http = try #require(frameResponse as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "X-Frame-Index") == "2")
        #expect(http.value(forHTTPHeaderField: "X-Frame-Width") == "640")
        #expect(http.value(forHTTPHeaderField: "X-Frame-Height") == "400")
        #expect(frameBody == sent.pixels)

        let (_, missing) = try await URLSession.shared.data(from: base.appendingPathComponent("nothing"))
        #expect((missing as? HTTPURLResponse)?.statusCode == 404)
    }

    @Test func oneConnectionServesManyRequestsAndClosesWhenAsked() async throws {
        let backend = SimulatedCameraBackend()
        let (server, api, base) = try await startServer(backend)
        defer {
            server.stop()
            _ = (backend, api)
        }
        var input: InputStream?
        var output: OutputStream?
        Stream.getStreamsToHost(
            withName: "127.0.0.1", port: try #require(base.port), inputStream: &input, outputStream: &output
        )
        let reader = try #require(input)
        let writer = try #require(output)
        reader.open()
        writer.open()
        defer {
            reader.close()
            writer.close()
        }
        // Three requests sent back to back on one connection; only the last asks to close.
        let raw = [UInt8](
            "GET /a HTTP/1.1\r\n\r\nGET /b HTTP/1.1\r\n\r\nGET /c HTTP/1.1\r\nConnection: close\r\n\r\n".utf8
        )
        #expect(writer.write(raw, maxLength: raw.count) == raw.count)
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = reader.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }  // the server closed after the last answer
            received.append(contentsOf: buffer[..<count])
        }
        let text = String(decoding: received, as: UTF8.self)
        #expect(text.components(separatedBy: "HTTP/1.1 404").count == 4)
        // JSON may escape the slash, so look for the letter only.
        for letter in ["a", "b", "c"] { #expect(text.contains("/\(letter)\"")) }
    }

    @Test func aNonHTTPClientGetsA400() async throws {
        let (server, api, base) = try await startServer(SimulatedCameraBackend())
        defer { server.stop() }
        _ = api
        let port = try #require(base.port)
        var input: InputStream?
        var output: OutputStream?
        Stream.getStreamsToHost(withName: "127.0.0.1", port: port, inputStream: &input, outputStream: &output)
        let reader = try #require(input)
        let writer = try #require(output)
        reader.open()
        writer.open()
        defer {
            reader.close()
            writer.close()
        }
        let garbage = [UInt8]("hello there\r\n\r\n".utf8)
        #expect(writer.write(garbage, maxLength: garbage.count) == garbage.count)
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = reader.read(&buffer, maxLength: buffer.count)
        #expect(count > 0)
        #expect(String(decoding: buffer[..<max(count, 0)], as: UTF8.self).hasPrefix("HTTP/1.1 400 Bad Request"))
    }
}
