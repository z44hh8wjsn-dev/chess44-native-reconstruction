// StockfishAIControllerSwift.swift — thin Swift convenience wrapper over the
// public StockfishAIController API (NativeStockfish module / app target).
//
// This facade deliberately contains NO Chess.com types and NO factory calls:
// creation/binding to CHBoardView/CHGame happens in the Obj-C glue
// (StockfishAIController_CHGameGlue.mm, category on StockfishAIController),
// which Swift callers invoke through the app target's Obj-C visibility.
// From Swift, obtain the controller via that glue (one line in the owning
// view controller), then optionally wrap it with this class for OptionSet
// ergonomics and a single detach() teardown call.
//
// COMPILE STATUS: not compiled in the assembling environment (no Mac/Xcode).
// Written against SFUCIClient.h/StockfishAIController.h public API only.

import Foundation
#if canImport(NativeStockfishCore)
import NativeStockfishCore
#endif

/// Which sides the AI controls, Swift-spelled mirror of SFColorOptions bits.
public struct SFColorOptionSet: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let white = SFColorOptionSet(rawValue: 1 << 0)
    public static let black = SFColorOptionSet(rawValue: 1 << 1)
    public static let both: SFColorOptionSet = [.white, .black]
}

public final class StockfishAIAttach {
    public let controller: StockfishAIController

    /// Wrap a controller created by the Obj-C glue factory
    /// (+[StockfishAIController sf_controllerForBoardView:owner:context:]).
    /// A nil controller (online owner / unavailable game) yields nil here too.
    public init?(_ controller: StockfishAIController?) {
        guard let controller else { return nil }
        self.controller = controller
    }

    /// Sides controlled by the AI. Set before/after start; takes effect on
    /// the next notifyPositionChanged().
    public var aiColorOptions: SFColorOptionSet {
        get { SFColorOptionSet(rawValue: controller.aiColors.rawValue) }
        set { controller.aiColors = SFColorOptions(rawValue: newValue.rawValue) }
    }

    /// Start the embedded engine with the bundled NNUE net's absolute path
    /// (nil = Stockfish default net name next to the executable).
    public func start(netPath: String?, completion: @escaping (Error?) -> Void = { _ in }) {
        controller.startEngine(withEvalFilePath: netPath) { error in
            completion(error)
        }
    }

    /// Forward the project's real "position changed" callback here after
    /// setup and after every applied move.
    public func notifyPositionChanged() {
        controller.notifyPositionChanged()
    }

    /// Cancel pending AI work and terminate the engine. Restoring the board's
    /// allow-user flags is glue's job (sf_setBoardHumanInputEnabled:… in the
    /// Obj-C glue) because board types live there, not in this facade.
    public func detach() {
        controller.cancelPendingMove()
        controller.terminateEngine()
    }
}
