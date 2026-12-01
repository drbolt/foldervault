// swift-tools-version: 6.2
import PackageDescription

// Everything that doesn't need a window lives here: Google sign-in, the Drive
// REST client, and the backup engine. Keeping it in a package means the logic
// can be tested with `swift test` without launching the app.
let package = Package(
    name: "FolderVaultCore",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "FolderVaultCore", targets: ["FolderVaultCore"]),
    ],
    targets: [
        .target(name: "FolderVaultCore"),
        .testTarget(name: "FolderVaultCoreTests", dependencies: ["FolderVaultCore"]),
    ]
)
