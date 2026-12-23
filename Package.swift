// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ChromaSDR",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ChromaSDRCore", targets: ["ChromaSDRCore"]),
        .library(name: "ChromaSDRHardware", targets: ["ChromaSDRHardware"]),
        .library(name: "ChromaSDRFeatures", targets: ["ChromaSDRFeatures"]),
        .library(name: "ChromaSDRScripting", targets: ["ChromaSDRScripting"]),
        .executable(name: "ChromaSDR", targets: ["ChromaSDRLauncher"]),
        .executable(name: "ChromaSDRProbe", targets: ["ChromaSDRProbe"]),
        .executable(name: "ChromaSDRControlCLI", targets: ["ChromaSDRControlCLI"]),
        .executable(name: "ChromaSDRStress", targets: ["ChromaSDRStress"]),
        .executable(name: "ChromaSDRDuplexProbe", targets: ["ChromaSDRDuplexProbe"]),
        .executable(name: "ChromaSDRAudioProbe", targets: ["ChromaSDRAudioProbe"]),
    ],
    targets: [
        .systemLibrary(name: "CSoapyABI"),
        .target(name: "CSGP4", exclude: ["LICENSE", "NOTICE"]),
        .target(
            name: "ChromaSDRCore",
            linkerSettings: [.linkedFramework("Accelerate")]
        ),
        .target(
            name: "ChromaSDRHardware",
            dependencies: ["ChromaSDRCore", "CSoapyABI"]
        ),
        .target(
            name: "ChromaSDRFixtures",
            dependencies: ["ChromaSDRCore", "ChromaSDRHardware"]
        ),
        .target(
            name: "ChromaSDRStressKit",
            dependencies: ["ChromaSDRCore"],
            path: "Sources/ChromaSDRStress",
            exclude: ["Main.swift"],
            sources: ["StressOptions.swift"]
        ),
        .target(
            name: "ChromaSDRDuplexProbeKit",
            dependencies: ["ChromaSDRCore", "ChromaSDRHardware"],
            path: "Sources/ChromaSDRDuplexProbe",
            exclude: ["Main.swift"],
            sources: ["Options.swift", "ProbeSession.swift"]
        ),
        .target(
            name: "ChromaSDRFeatures",
            dependencies: ["ChromaSDRCore", "CSGP4"]
        ),
        .target(
            name: "ChromaSDRScripting"
        ),
        .target(
            name: "ChromaSDRApp",
            dependencies: ["ChromaSDRCore", "ChromaSDRHardware", "ChromaSDRFeatures", "ChromaSDRScripting"],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("MetalKit"),
                .linkedFramework("AVFoundation"),
            ]
        ),
        .target(name: "RTLOscillatorPack", dependencies: ["ChromaSDRApp"]),
        .target(name: "ChannelsPack", dependencies: ["ChromaSDRApp"]),
        .target(name: "SatellitePack", dependencies: ["ChromaSDRApp"]),
        .target(name: "AnalysisPack", dependencies: ["ChromaSDRApp"]),
        .target(name: "TrafficPack", dependencies: ["ChromaSDRApp"]),
        .target(name: "ControlPack", dependencies: ["ChromaSDRApp"]),
        .target(name: "PythonPack", dependencies: ["ChromaSDRApp"]),
        .target(name: "ChromaSDRBuiltins", dependencies: [
            "ChromaSDRApp", "ChannelsPack", "SatellitePack", "AnalysisPack", "TrafficPack", "ControlPack", "PythonPack", "RTLOscillatorPack"
        ]),
        .executableTarget(
            name: "ChromaSDRHost", dependencies: ["ChromaSDRApp", "ChromaSDRScripting"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-export_dynamic"])]
        ),
        .executableTarget(name: "ChromaSDRLauncher", dependencies: ["ChromaSDRApp", "ChromaSDRScripting", "ChromaSDRBuiltins"]),
        .executableTarget(
            name: "ChromaSDRTests",
            dependencies: [
                "ChromaSDRCore", "ChromaSDRHardware", "ChromaSDRFixtures", "ChromaSDRFeatures", "ChromaSDRScripting",
                "ChromaSDRStressKit", "ChromaSDRDuplexProbeKit", "ChromaSDRApp", "ChromaSDRControlCLI", "ChromaSDRBuiltins", "ControlPack", "PythonPack", "RTLOscillatorPack"
            ]
        ),
        .executableTarget(
            name: "ChromaSDRProbe",
            dependencies: ["ChromaSDRCore", "ChromaSDRHardware", "ChromaSDRFixtures"]
        ),
        .executableTarget(
            name: "ChromaSDRControlCLI",
            dependencies: ["ChromaSDRCore", "ChromaSDRFeatures"]
        ),
        .executableTarget(
            name: "ChromaSDRStress",
            dependencies: ["ChromaSDRCore", "ChromaSDRHardware", "ChromaSDRFixtures", "ChromaSDRFeatures", "ChromaSDRStressKit"],
            path: "Sources/ChromaSDRStress",
            exclude: ["StressOptions.swift"]
        ),
        .executableTarget(
            name: "ChromaSDRDuplexProbe",
            dependencies: ["ChromaSDRCore", "ChromaSDRHardware", "ChromaSDRDuplexProbeKit"],
            exclude: ["Options.swift", "ProbeSession.swift"]
        ),
        .executableTarget(
            name: "ChromaSDRAudioProbe",
            dependencies: ["ChromaSDRCore", "ChromaSDRHardware", "ChromaSDRFixtures", "ChromaSDRFeatures"],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
            ]
        ),
    ]
)
