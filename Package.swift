// swift-tools-version:5.9
// Only for running the editing-logic tests with `swift test`. The app itself is Cutboard.xcodeproj.
import PackageDescription

let package = Package(
    name: "CutboardCore",
    targets: [
        .target(name: "CutboardCore", path: "Cutboard/Core"),
        .testTarget(name: "CoreTests", dependencies: ["CutboardCore"], path: "Tests/CoreTests"),
    ]
)
