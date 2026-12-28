// swift-tools-version: 6.0
import PackageDescription

// YmuxProtocol (the host API's wire format and client, Foundation only) builds on macOS,
// iOS and Linux; YmuxCore and its tests build on macOS and Linux, as do ymuxd and ymux-agy
// (docs/architecture.md, "Module layout and portability"). The manifest is
// evaluated on the build host, so Linux sees only the portable targets.
//
// `ymuxd`, the headless host for a Linux server (docs/ymuxd.md), builds on both. Its static
// Linux build (scripts/build-ymuxd-linux.sh) sets YMUX_VENDORED_SQLITE and compiles the
// SQLite amalgamation that script puts in Vendor/sqlite; otherwise CSQLite is the system's.
let sqlite: Target = Context.environment["YMUX_VENDORED_SQLITE"] == nil
    ? .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])])
    : .target(name: "CSQLite", path: "Vendor/sqlite", cSettings: [.define("SQLITE_THREADSAFE", to: "1"), .define("SQLITE_OMIT_LOAD_EXTENSION")])
// Phone access (the iPhone app, docs/ios.md) is optional (#310). By default the package has
// YmuxPairing (the pairing link and the phone's WebSocket connection, which the iPhone app
// uses too) and, on macOS, YmuxPhone (the Mac's phone listener and Settings → Phone), and
// the app and ymux-probe link them. With YMUX_NO_PHONE=1 neither target exists, so nothing
// built has any phone code (docs/development.md, "Builds without phone access").
let phone = ["", "0"].contains(Context.environment["YMUX_NO_PHONE"] ?? "")
var products: [Product] = [.library(name: "YmuxProtocol", targets: ["YmuxProtocol"]), .executable(name: "ymuxd", targets: ["ymuxd"])]
products.append(.executable(name: "ymux-agy", targets: ["YmuxAgy"]))
var targets: [Target] = [
    .executableTarget(name: "YmuxAgy", dependencies: ["YmuxAgyHooks"]),
    sqlite,
    .target(name: "YmuxProtocol"),
    .target(name: "YmuxAgyHooks"),
    // What ymux sends agents, as Markdown (prompts/README.md, #507). The files are compiled into the
    // code, not a resource bundle: neither the app nor the static ymuxd carries SwiftPM's bundles.
    .target(name: "YmuxPrompts", path: "prompts", exclude: ["README.md", "rendered"], sources: ["loader"],
            resources: ["sessions", "guides", "notes", "shared"].map { .embedInCode($0) }),
    .target(name: "YmuxCore", dependencies: ["CSQLite", "YmuxProtocol", "YmuxPrompts"]),
    // musl, which the static Linux build uses, gives every thread but the main one a 128 KiB
    // stack unless the binary asks for more; a deep call on one of ymuxd's dispatch or Swift
    // concurrency threads ends the server with SIGSEGV and nothing in its log (#429). The ELF's
    // PT_GNU_STACK size sets musl's default (glibc builds ignore it and use 8 MiB already).
    //
    // Its crash log (CYmuxdCrashLog, docs/ymuxd.md "Crash records") needs every thread to have an
    // alternate signal stack, so that a thread whose stack overflowed can still run the handler:
    // --wrap=pthread_create sends every pthread_create linked into ymuxd (all of them in the static
    // build) through the one that sets it up. The C target keeps frame pointers for its backtraces.
    .target(name: "CYmuxdCrashLog", cSettings: [.unsafeFlags(["-fno-omit-frame-pointer"])]),
    .executableTarget(name: "ymuxd", dependencies: ["YmuxCore", "YmuxProtocol", "CYmuxdCrashLog", "YmuxAgyHooks"],
                      linkerSettings: [.unsafeFlags(["-Xlinker", "-z", "-Xlinker", "stack-size=8388608", "-Xlinker", "--wrap=pthread_create"], .when(platforms: [.linux]))]),
    .testTarget(name: "YmuxProtocolTests", dependencies: ["YmuxProtocol"]),
]
if phone {
    products += [.library(name: "YmuxPairing", targets: ["YmuxPairing"])]
    targets += [.target(name: "YmuxPairing", dependencies: ["YmuxProtocol"])]
}
#if os(macOS)
products += [
    // The inline apps' sandbox (#356), WebKit on macOS and iOS: the app and the iPhone app use it.
    .library(name: "YmuxInlineApps", targets: ["YmuxInlineApps"]),
    .executable(name: "ymux", targets: ["YmuxMain"]),
    .executable(name: "ymux-probe", targets: ["YmuxProbe"])
]
// What the app and the probe add for phone access: the modules, and YMUX_PHONE for the one
// place in each that names them (YmuxMain's PhoneExtension.swift, YmuxProbe's main.swift).
// Everything else is the same with and without it, so both variants share its compiled modules.
let phoneDependencies: [Target.Dependency] = phone ? ["YmuxPhone", "YmuxPairing"] : []
let phoneSettings: [SwiftSetting] = phone ? [.define("YMUX_PHONE")] : []
targets += [
    .binaryTarget(name: "GhosttyKit", path: "Vendor/GhosttyKit.xcframework"),
    // Desktop integrations (AppKit, WebKit, UniformTypeIdentifiers, libproc) that YmuxCore reaches through injected closures.
    .target(name: "YmuxMac", dependencies: ["YmuxCore", "YmuxProtocol"]),
    .target(name: "YmuxCanvas"),
    .target(name: "YmuxInlineApps", dependencies: ["YmuxProtocol"]),
    // The ymux executable: YmuxApp plus phone access where the build has it.
    .executableTarget(name: "YmuxMain", dependencies: ["YmuxApp", "YmuxCore", "YmuxProtocol"] + phoneDependencies, swiftSettings: phoneSettings),
    .target(name: "YmuxApp", dependencies: ["YmuxCore", "YmuxProtocol", "YmuxMac", "YmuxCanvas", "YmuxInlineApps", "GhosttyKit"],
        linkerSettings: [.linkedLibrary("c++"), .linkedFramework("Metal"), .linkedFramework("QuartzCore"), .linkedFramework("IOSurface"), .linkedFramework("UniformTypeIdentifiers"), .linkedFramework("Carbon"),
        // libghostty's Breakpad handler finds this through dlsym when a child process crashes; a release
        // build dead-strips it and ymux then exits(1) (#196). Keep it; a test checks the built binary.
        .unsafeFlags(["-Xlinker", "-u", "-Xlinker", "_catch_exception_raise"])]),
    // The phone fixture (`--phone-fixture`, docs/ios.md) is in Phone/, left out without phone access.
    .executableTarget(name: "YmuxProbe", dependencies: ["YmuxCore", "YmuxMac", "YmuxProtocol"] + phoneDependencies,
        exclude: phone ? [] : ["Phone"], swiftSettings: phoneSettings),
    // On macOS the core tests also cover YmuxMac; those parts are `#if os(macOS)`.
    .testTarget(name: "YmuxCoreTests", dependencies: ["YmuxCore", "YmuxAgyHooks", "YmuxMac", "YmuxPrompts"]),
    .testTarget(name: "YmuxAppTests", dependencies: ["YmuxApp"]),
    .testTarget(name: "YmuxCanvasTests", dependencies: ["YmuxCanvas"]),
    .testTarget(name: "YmuxInlineAppsTests", dependencies: ["YmuxInlineApps", "YmuxProtocol"])
]
if phone {
    targets += [
        // The Mac side of phone access: the Tailscale-only listener and Settings → Phone.
        .target(name: "YmuxPhone", dependencies: ["YmuxCore", "YmuxProtocol", "YmuxPairing"]),
        .testTarget(name: "YmuxPhoneTests", dependencies: ["YmuxPhone", "YmuxCore", "YmuxProtocol", "YmuxPairing"])
    ]
}
#else
targets += [.testTarget(name: "YmuxCoreTests", dependencies: ["YmuxCore", "YmuxAgyHooks", "YmuxPrompts"])]
#endif

let package = Package(name: "ymux", platforms: [.macOS(.v14), .iOS(.v17)], products: products, targets: targets, swiftLanguageModes: [.v5])
