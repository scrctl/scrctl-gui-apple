// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ScrctlGuiXdb",
    platforms: [.macOS(.v15)],
    products: [.library(name: "ScrctlGuiXdb", targets: ["ScrctlGuiXdb"])],
    targets: [
        .target(name: "xdb_ffiFFI", publicHeadersPath: "include"),
        .target(
            name: "ScrctlGuiXdb",
            dependencies: ["xdb_ffiFFI"],
            linkerSettings: [.linkedLibrary("xdb_ffi")]
        ),
    ]
)
