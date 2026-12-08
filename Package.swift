// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "CodexRelay", platforms: [.macOS(.v14)],
    products: [.executable(name: "CodexRelay", targets: ["CodexRelay"])],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.brew(["sqlite3"]), .apt(["libsqlite3-dev"])]),
        .target(name: "RelayCore", dependencies: ["CSQLite"]),
        .executableTarget(name: "CodexRelay", dependencies: ["RelayCore"]),
        .testTarget(name: "RelayCoreTests", dependencies: ["RelayCore", "CodexRelay", "CSQLite"])
    ]
)
