// swift-tools-version: 5.7
import PackageDescription
import Foundation
let prefix = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("deps/install").path
let frameworks = ["UIKit","Foundation","AVFoundation","CoreMedia","CoreVideo","AudioToolbox","QuartzCore","Security","VideoToolbox","CoreImage","Metal","ImageIO"]
let libs = ["avformat","avcodec","swresample","avutil","srt","ssl","crypto","c++","z","bz2","iconv"]
let link: [LinkerSetting] = [.unsafeFlags(["-L", prefix + "/lib"])] +
    frameworks.map { LinkerSetting.linkedFramework($0) } +
    libs.map { LinkerSetting.linkedLibrary($0) }
let package = Package(name: "LiveUSB", platforms: [.iOS(.v16)],
    products: [.library(name: "LiveUSB", targets: ["LiveUSB"])],
    targets: [.target(name: "LiveUSB", path: "Sources/LiveUSB", publicHeadersPath: "include",
        cSettings: [.unsafeFlags(["-I", prefix + "/include"])], linkerSettings: link)])
