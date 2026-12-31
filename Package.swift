// swift-tools-version:5.9
import PackageDescription

var products: [Product] = [
    .library(name: "UpdraftCore", targets: ["UpdraftCore"]),
    .executable(name: "updraft-checks", targets: ["UpdraftChecks"]),
    .executable(name: "updraft-bench", targets: ["UpdraftBench"]),
]
var targets: [Target] = [
    // Everything that decides *what* happens. No AppKit, so it can be tested anywhere.
    .target(name: "UpdraftCore"),
    // A plain executable instead of XCTest: works with Command Line Tools alone, no Xcode needed.
    .executableTarget(name: "UpdraftChecks", dependencies: ["UpdraftCore"]),
    .executableTarget(name: "UpdraftBench", dependencies: ["UpdraftCore"]),
]
#if os(macOS)
products.append(.executable(name: "Updraft", targets: ["Updraft"]))
targets.append(.executableTarget(name: "Updraft", dependencies: ["UpdraftCore"]))
#endif

let package = Package(name: "Updraft", platforms: [.macOS(.v14)], products: products, targets: targets)
