// swift-tools-version: 5.9
// NativeStockfish — standalone module manifest (verification aid).
//
// IMPORTANT: this package builds ONLY the Stockfish adapter module
// (SFUCIClient + StockfishAIController + Swift facade). It is NOT the
// Chess.com app. The controller's CHGame binding lives in
// NativeStockfish/StockfishAIController_CHGameGlue.mm, which compiles only
// inside the original app target (it references CHGame/CHBoardView) and is
// therefore excluded from this package's sources below.
//
// Prerequisite: NativeStockfish/StockfishLib/libstockfish.a produced by
// NativeStockfish/build-stockfish-ios.sh (official Stockfish sf_19,
// arm64-apple-ios), plus the Stockfish src/ headers (header search path
// below). On a Mac: `./NativeStockfish/build-stockfish-ios.sh && swift build`
// verifies the module. Unsafe linker flags are used because the static
// library is a local build artifact; intentional for a verification manifest.
//
// Layout note (learned from a real macOS CI failure): SwiftPM targets cannot
// mix Swift and Objective-C++ sources ("mixed language source files"), so
// the ObjC++ core lives in NativeStockfishCore and the Swift facade in
// NativeStockfish, which depends on it.
import PackageDescription

let package = Package(
    name: "NativeStockfish",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "NativeStockfish", targets: ["NativeStockfish", "NativeStockfishCore"])
    ],
    targets: [
        .target(
            name: "NativeStockfishCore",
            path: "NativeStockfish",
            sources: [
                "SFUCIClient.mm",
                "StockfishAIController.mm",
            ],
            // Public headers live in NativeStockfish/include/ (SwiftPM layout).
            cxxSettings: [
                .headerSearchPath("StockfishLib/Stockfish-sf_19/src"),
                .define("USE_POPCNT"),
                .define("USE_NEON", to: "8"),
                .define("USE_NEON_DOTPROD"),
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-LNativeStockfish/StockfishLib",
                    "-lstockfish",
                ]),
                .linkedLibrary("c++"),
            ]
        ),
        .target(
            name: "NativeStockfish",
            dependencies: ["NativeStockfishCore"],
            path: "NativeStockfishSwift",
            sources: [
                "StockfishAIControllerSwift.swift",
            ]
        ),
    ],
    cxxLanguageStandard: .cxx17
)
