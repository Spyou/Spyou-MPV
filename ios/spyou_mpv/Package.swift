// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "spyou_mpv",
    // MPVKit needs iOS 15.
    platforms: [.iOS("15.0")],
    products: [
        .library(name: "spyou-mpv", targets: ["spyou_mpv"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        // LGPL build of mpv + FFmpeg. This fork carries a libmpv patch that hands decoded
        // VideoToolbox frames to the host app, which is what makes Picture in Picture
        // possible. Pinned: bump on purpose after testing.
        .package(url: "https://github.com/luqmanfadlli/MPVKit.git", exact: "0.41.0-n8.1.2-nuvio.7"),
    ],
    targets: [
        .target(
            name: "spyou_mpv",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "MPVKit", package: "MPVKit"),
            ],
            resources: [
                // Noto Sans (SIL OFL), the subtitle font libass falls back to.
                .copy("Fonts"),
            ]
        )
    ]
)
