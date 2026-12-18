// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Stow",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "Stow", targets: ["Stow"])
    ],
    targets: [
        .executableTarget(
            name: "Stow",
            path: "Sources/Stow"
        )
    ]
)
