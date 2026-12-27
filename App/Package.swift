// swift-tools-version: 5.7
import PackageDescription
let package = Package(name: "LiveUSB", platforms: [.iOS(.v16)],
    products: [.library(name: "LiveUSB", targets: ["LiveUSB"])],
    targets: [.target(name: "LiveUSB", path: "Sources/LiveUSB", publicHeadersPath: "include",
        linkerSettings: ["UIKit","AVFoundation","CoreMedia","AudioToolbox","QuartzCore","Security"].map { .linkedFramework($0) })])
