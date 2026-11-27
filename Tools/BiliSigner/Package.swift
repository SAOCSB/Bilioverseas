// swift-tools-version:5.9
// 「Bilioverseas 续签」: the Mac menu-bar app and command-line tool that keeps a free-provisioned copy of the app signed
// and up to date on the owner's iPhone. See README.md in this folder.
import PackageDescription

let package = Package(
    name: "BiliSigner",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "BiliSigner", targets: ["BiliSigner"]),
    ],
    targets: [
        // All the logic; every outside effect (commands, Xcode's preferences, the session's lock state) is behind a
        // protocol, so the tests run it against fakes.
        .target(name: "BiliSignerCore"),
        // The menu-bar app (no arguments) and the command-line tool (a subcommand).
        .executableTarget(name: "BiliSigner", dependencies: ["BiliSignerCore"]),
        .testTarget(name: "BiliSignerCoreTests", dependencies: ["BiliSignerCore"]),
    ],
    swiftLanguageVersions: [.v5]
)
