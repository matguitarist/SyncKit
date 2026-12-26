// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SyncKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        // One app's data on all of a person's devices, through their own Google Drive, a bucket or a folder. No SwiftUI.
        .library(name: "SyncKit", targets: ["SyncKit"]),
    ],
    dependencies: [.package(url: "https://github.com/matguitarist/FileKit", from: "0.5.0")],
    targets: [
        .target(name: "SyncKit", dependencies: ["FileKit"]),
        .testTarget(name: "SyncKitTests", dependencies: ["SyncKit"]),
    ]
)
