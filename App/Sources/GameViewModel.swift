// GameViewModel.swift — wires the host chess model to StockfishAIController.
//
// Clean-room host code: modes map to the controller's offline contexts.
// Online contexts are never used by this app (there is no online play), so
// the controller's hard offline-only guard is never even approached.

import Foundation
import Combine
#if canImport(NativeStockfishCore)
import NativeStockfishCore
#endif
#if canImport(NativeStockfish)
import NativeStockfish
#endif

public enum HostGameMode: String, CaseIterable {
    case vsComputer = "Human vs AI"
    case passAndPlay = "Pass & Play"
    case aiVsAi = "AI vs AI"
    case analysis = "Analysis"
}

public enum HostStrength: String, CaseIterable {
    case casual = "Casual"
    case normal = "Normal"
    case strong = "Strong"
    var depth: Int { self == .casual ? 6 : (self == .normal ? 12 : 16) }
    var skill: Int { self == .casual ? 10 : 20 }
    var movetimeMs: Int { self == .casual ? 300 : (self == .normal ? 800 : 1500) }
}

@MainActor
public final class GameViewModel: ObservableObject {
    public let model = ChessModel()

    @Published public var mode: HostGameMode = .vsComputer { didSet { if oldValue != mode { applyModeChange() } } }
    @Published public var strength: HostStrength = .normal { didSet { applyStrength() } }
    @Published public var flipped: Bool = false
    @Published public var engineReady: Bool = false
    @Published public var engineError: String? = nil
    @Published public var thinking: Bool = false
    @Published public var lastRejection: String? = nil
    @Published public var selectedSquare: Int? = nil
    @Published public var pendingPromotion: (from: Int, to: Int)? = nil
    @Published public var fenInput: String = ""

    #if canImport(NativeStockfishCore)
    private var controller: StockfishAIController?
    #endif
    private var startedEngine = false

    public init() {}

    // No deinit teardown needed: StockfishAIController terminates its
    // engine in its own dealloc, and shutdownEngine() handles mode switches.

    // MARK: Engine lifecycle

    public func startEngineIfNeeded() {
        // Under hosted unit tests the test bundle lives in this app's process.
        // SFUCIClient redirects the process stdio (fd 0/1) to its pipes, so
        // an auto-started app engine would fight the tests' own SFUCIClient
        // instances over the same fds and deadlock the handshake. Skip
        // auto-start in that environment; tests drive their own clients.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        #if canImport(NativeStockfishCore)
        guard controller == nil else { return }
        ensureController()
        let netPath = Self.bundledNetPath()
        controller?.startEngine(withEvalFilePath: netPath) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.engineReady = false
                    self.engineError = "Engine start failed: \(error.localizedDescription)"
                } else {
                    self.engineReady = true
                    self.engineError = nil
                    self.startedEngine = true
                    self.controller?.notifyPositionChanged()
                }
            }
        }
        #endif
    }

    public func shutdownEngine() {
        #if canImport(NativeStockfishCore)
        controller?.cancelPendingMove()
        controller?.terminateEngine()
        #endif
        engineReady = false
        startedEngine = false
    }

    private func ensureController() {
        #if canImport(NativeStockfishCore)
        guard controller == nil else { return }
        let context: SFGameContext =
            switch mode {
            case .vsComputer: .vsComputerOffline
            case .passAndPlay, .aiVsAi: .passAndPlay
            case .analysis: .analysisBoard
            }
        let c = StockfishAIController(gameModel: model, context: context)
        controller = c
        applyStrength(to: c)
        applyAIColors(to: c)
        #endif
    }

    private func applyAIColors(to controller: StockfishAIController) {
        switch mode {
        case .vsComputer, .analysis:
            controller.aiColors = [.black]
        case .passAndPlay:
            controller.aiColors = SFColorOptions(rawValue: 0)
        case .aiVsAi:
            controller.aiColors = [.white, .black]
        }
    }

    private func applyStrength(to controller: StockfishAIController) {
        controller.options.depth = strength.depth
        controller.options.skillLevel = strength.skill
        controller.options.movetimeMs = strength.movetimeMs
        controller.options.searchTimeoutSeconds = 20
        controller.options.moveDelaySeconds = mode == .aiVsAi ? 0.5 : 0.25
    }

    private func applyStrength() {
        #if canImport(NativeStockfishCore)
        if let controller { applyStrength(to: controller) }
        #endif
    }

    private func applyModeChange() {
        // Context is fixed per controller instance; rebuild it for the mode.
        shutdownEngine()
        #if canImport(NativeStockfishCore)
        controller = nil
        #endif
        selectedSquare = nil
        pendingPromotion = nil
        model.reset()
        startEngineIfNeeded()
    }

    /// Called after every applied move (human or AI) via the model's revision.
    public func positionChanged() {
        refreshEngineState()
        #if canImport(NativeStockfishCore)
        if engineReady {
            controller?.notifyPositionChanged()
        }
        #endif
    }

    public func refreshEngineState() {
        #if canImport(NativeStockfishCore)
        thinking = controller?.isSearchInFlight ?? false
        lastRejection = controller?.lastRejectionReason
        #endif
    }

    public func newGame() {
        selectedSquare = nil
        pendingPromotion = nil
        model.reset()
        positionChanged()
    }

    public func loadFENFromInput() {
        guard model.loadFEN(fenInput) else {
            engineError = "Invalid FEN — position unchanged."
            return
        }
        selectedSquare = nil
        pendingPromotion = nil
        engineError = nil
        positionChanged()
    }

    // MARK: Human input

    public func humanControlsSide(white: Bool) -> Bool {
        switch mode {
        case .passAndPlay:
            return true
        case .aiVsAi:
            return false
        case .vsComputer, .analysis:
            return white // human plays White; AI (Black) via StockfishAIController
        }
    }

    public var canAcceptHumanInput: Bool {
        guard pendingPromotion == nil, !thinking, !model.isGameOver else { return false }
        return humanControlsSide(white: model.whiteToMove)
    }

    public func tap(square: Int) {
        guard canAcceptHumanInput else { selectedSquare = nil; return }
        if let sel = selectedSquare, sel != square {
            let candidates = model.legalMoves(from: sel).filter { $0.to == square }
            if let first = candidates.first {
                if first.promotion != nil {
                    pendingPromotion = (from: sel, to: square)
                    return
                }
                selectedSquare = nil
                model.apply(first)
                return
            }
        }
        if let piece = model.piece(at: square), piece.isWhite == model.whiteToMove {
            selectedSquare = (selectedSquare == square) ? nil : square
        } else {
            selectedSquare = nil
        }
    }

    public func completePromotion(kind: Character) {
        guard let pending = pendingPromotion else { return }
        pendingPromotion = nil
        selectedSquare = nil
        let uci = HostPosition.squareName(pending.from) + HostPosition.squareName(pending.to) + String(kind)
        model.applyUCI(uci)
    }

    public func cancelPromotion() {
        pendingPromotion = nil
        selectedSquare = nil
    }

    public var legalTargetsForSelected: [Int] {
        guard let sel = selectedSquare else { return [] }
        return Array(Set(model.legalMoves(from: sel).map { $0.to })).sorted()
    }

    public var statusText: String {
        if let result = model.resultText { return result }
        let side = model.whiteToMove ? "White" : "Black"
        let check = model.position.sideToMoveInCheck ? " — check!" : ""
        if thinking { return "\(side) to move — engine thinking…" }
        return "\(side) to move\(check)"
    }

    /// Absolute path of the bundled NNUE net (StockfishLib default net copied
    /// into App/Resources at build time), or nil to use the net embedded in
    /// libstockfish.a (INCBIN in Stockfish's network.cpp).
    public static func bundledNetPath() -> String? {
        if let p = Bundle.main.path(forResource: "nn-1a298aa575a0", ofType: "nnue") { return p }
        let dir = Bundle.main.resourcePath ?? ""
        if let files = try? FileManager.default.contentsOfDirectory(atPath: dir) {
            if let net = files.first(where: { $0.hasSuffix(".nnue") }) {
                return (dir as NSString).appendingPathComponent(net)
            }
        }
        return nil
    }
}
