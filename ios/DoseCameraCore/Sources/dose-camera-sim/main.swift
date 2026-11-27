import DoseCameraCore
import Foundation

// A stand-in for the phone, for a Mac: the same HTTP server and routes, with
// made-up frames. Use it to try the computer side without the phone:
//
//   swift run dose-camera-sim 8080
//   bursty-check http://127.0.0.1:8080  (from the python/ folder)
//
// Pass `unlocked` as a second argument to imitate a camera left on automatic.

let arguments = CommandLine.arguments
let port = arguments.count > 1 ? UInt16(arguments[1]) ?? 8080 : 8080
let locked = !(arguments.count > 2 && arguments[2] == "unlocked")

let backend = SimulatedCameraBackend(locked: locked)
let api = DoseCameraAPI(backend: backend)
let server = HTTPServer(port: port) { request, respond in
    api.handle(request, completion: respond)
}
backend.start()
server.start { state in
    switch state {
    case .ready(let port):
        print("SIMULATED dose camera (no real camera) on http://127.0.0.1:\(port)  locked=\(locked)")
        fflush(stdout)
    case .failed(let reason):
        print("failed: \(reason)")
        exit(1)
    default:
        break
    }
}
dispatchMain()
