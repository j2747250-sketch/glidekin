// swift-tools-version:5.9
import PackageDescription

var products: [Product] = [
    .library(name: "GlidekinCore", targets: ["GlidekinCore"]),
    .executable(name: "glidekin-checks", targets: ["GlidekinChecks"]),
    .executable(name: "glidekin-bench", targets: ["GlidekinBench"]),
]
var targets: [Target] = [
    // Everything that decides *what* happens. No AppKit, so it can be tested anywhere.
    .target(name: "GlidekinCore"),
    // A plain executable instead of XCTest: works with Command Line Tools alone, no Xcode needed.
    .executableTarget(name: "GlidekinChecks", dependencies: ["GlidekinCore"]),
    .executableTarget(name: "GlidekinBench", dependencies: ["GlidekinCore"]),
]
#if os(macOS)
products.append(.executable(name: "Glidekin", targets: ["Glidekin"]))
targets.append(.executableTarget(name: "Glidekin", dependencies: ["GlidekinCore"]))
#endif

let package = Package(name: "Glidekin", platforms: [.macOS(.v14)], products: products, targets: targets)
