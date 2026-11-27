// swift-tools-version:5.9
import PackageDescription

// Everything that does not need a camera lives here, so it can be built and
// tested on a Mac: settings, cropping, the green-channel extraction, the HTTP
// parser, the request router and the Network-framework server.
let package = Package(
    name: "DoseCameraCore",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "DoseCameraCore", targets: ["DoseCameraCore"]),
    ],
    targets: [
        .target(name: "DoseCameraCore"),
        // A Mac-only stand-in for the phone: same server, synthetic frames.
        .executableTarget(name: "dose-camera-sim", dependencies: ["DoseCameraCore"]),
        .testTarget(name: "DoseCameraCoreTests", dependencies: ["DoseCameraCore"]),
    ]
)
