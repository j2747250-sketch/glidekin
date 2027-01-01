// swift-tools-version:6.2
// Used by Swift 6.2 and later. Adds FluidAudio (Parakeet speech) with everything but speech recognition left out.
// Package.swift serves older toolchains and builds the app with Apple's recogniser only.
import PackageDescription

var products: [Product] = [
    .library(name: "GlidekinCore", targets: ["GlidekinCore"]),
    .executable(name: "glidekin-checks", targets: ["GlidekinChecks"]),
    .executable(name: "glidekin-bench", targets: ["GlidekinBench"]),
]
var targets: [Target] = [
    .target(name: "GlidekinCore"),
    .executableTarget(name: "GlidekinChecks", dependencies: ["GlidekinCore"]),
    .executableTarget(name: "GlidekinBench", dependencies: ["GlidekinCore"]),
]
var dependencies: [Package.Dependency] = []
#if os(macOS)
dependencies.append(.package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.8", traits: []))
products.append(.executable(name: "Glidekin", targets: ["Glidekin"]))
targets.append(.executableTarget(name: "Glidekin", dependencies: ["GlidekinCore", .product(name: "FluidAudio", package: "FluidAudio")]))
#endif

let package = Package(name: "Glidekin", platforms: [.macOS(.v14)], products: products, dependencies: dependencies, targets: targets, swiftLanguageModes: [.v5])
