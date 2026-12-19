// Chess44HostTests.swift — automated tests for the host app + engine.
//
// Rules tests assert standard perft node counts. Engine tests run the REAL
// embedded Stockfish 19 (SFUCIClient, in-process UCI loop) against the host
// model: start/bestmove legality, stopSearch cancellation + stale drain,
// terminate/restart, controller AI reply, AI-vs-AI chaining, and the
// position-changed-during-search stale-move guard.

import XCTest
#if canImport(NativeStockfishCore)
import NativeStockfishCore
#endif
@testable import Chess44Host

private func bundledNetPathForTest() -> String? {
    if let p = Bundle.main.path(forResource: "nn-1a298aa575a0", ofType: "nnue") { return p }
    let dir = Bundle.main.resourcePath ?? ""
    if let files = try? FileManager.default.contentsOfDirectory(atPath: dir),
       let net = files.first(where: { $0.hasSuffix(".nnue") }) {
        return (dir as NSString).appendingPathComponent(net)
    }
    return nil
}

private func waitUntil(timeout: TimeInterval = 60, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
    return condition()
}

final class Chess44HostRulesTests: XCTestCase {
    func testPerftStartPosition() {
        let pos = HostPosition.initial()
        XCTAssertEqual(pos.perft(depth: 2), 400)
        XCTAssertEqual(pos.perft(depth: 3), 8902)
    }

    func testPerftKiwipete() {
        let pos = HostPosition.loadFEN("r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 1")!
        XCTAssertEqual(pos.perft(depth: 2), 2039)
    }

    func testPerftEnPassantAndPins() {
        let pos = HostPosition.loadFEN("8/2p5/3p4/KP5r/1R3p1k/8/4P1P1/8 w - - 0 1")!
        XCTAssertEqual(pos.perft(depth: 3), 2812)
    }

    func testPerftPromotionsAndCastling() {
        let pos = HostPosition.loadFEN("r3k2r/Pppp1ppp/1b3nbN/nP6/BBP1P3/q4N2/Pp1P2PP/R2Q1RK1 w kq - 0 1")!
        XCTAssertEqual(pos.perft(depth: 1), 6)
        XCTAssertEqual(pos.perft(depth: 2), 264)
    }

    func testFENRoundTripAndMoveApplication() {
        let model = ChessModel()
        XCTAssertEqual(model.fen, HostPosition.startFEN)
        XCTAssertTrue(model.applyUCI("e2e4"))
        XCTAssertEqual(model.fen, "rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq e3 0 1")
        XCTAssertTrue(model.applyUCI("e7e5"))
        XCTAssertEqual(model.fen, "rnbqkbnr/pppp1ppp/8/4p3/4P3/8/PPPP1PPP/RNBQKBNR w KQkq e6 0 2")
        XCTAssertFalse(model.applyUCI("e2e5")) // illegal: no such pawn move from this position
    }

    func testFoolsMateIsCheckmate() {
        let model = ChessModel()
        XCTAssertTrue(model.applyUCI("f2f3"))
        XCTAssertTrue(model.applyUCI("e7e5"))
        XCTAssertTrue(model.applyUCI("g2g4"))
        XCTAssertTrue(model.applyUCI("d8h4"))
        XCTAssertTrue(model.position.isCheckmate)
        XCTAssertTrue(model.position.legalMoves().isEmpty)
        XCTAssertNotNil(model.resultText)
    }

    func testCastlingThroughCheckIsIllegal() {
        let open = ChessModel()
        XCTAssertTrue(open.loadFEN("r3k2r/8/8/8/8/8/8/R3K2R w KQkq - 0 1"))
        let openUCI = Set(open.position.legalMoves().map { $0.uci })
        XCTAssertTrue(openUCI.contains("e1g1"))
        XCTAssertTrue(openUCI.contains("e1c1"))

        let threatened = ChessModel()
        XCTAssertTrue(threatened.loadFEN("r3k2r/8/8/8/8/5r2/8/R3K2R w KQ - 0 1")) // rook attacks f1
        let uci = Set(threatened.position.legalMoves().map { $0.uci })
        XCTAssertFalse(uci.contains("e1g1")) // passes through attacked f1
        XCTAssertTrue(uci.contains("e1c1"))
    }
}

#if canImport(NativeStockfishCore)
final class Chess44HostEngineTests: XCTestCase {
    private func makeClient() -> SFUCIClient { SFUCIClient() }

    private func start(_ client: SFUCIClient) async throws -> Error? {
        let net = bundledNetPathForTest()
        XCTAssertNotNil(net, "Bundled NNUE net missing from app bundle (CI must stage App/Resources before xcodegen)")
        return await withCheckedContinuation { cont in
            client.start(withEvalFilePath: net) { error in cont.resume(returning: error) }
        }
    }

    private func bestMove(_ client: SFUCIClient, fen: String, depth: Int, timeout: TimeInterval = 30)
        async -> (best: String?, ponder: String?, error: Error?)
    {
        let opts = SFUCIOptions()
        opts.depth = depth
        opts.movetimeMs = 5000
        return await withCheckedContinuation { cont in
            client.requestBestMove(forFEN: fen, options: opts, newGame: true, timeoutSeconds: timeout) { best, ponder, error in
                cont.resume(returning: (best, ponder, error))
            }
        }
    }

    func testEngineStartAndLegalBestmoveFromStartpos() async throws {
        let client = makeClient()
        defer { client.terminate() }
        let startError = try await start(client)
        XCTAssertNil(startError)
        XCTAssertTrue(client.isStarted)
        let legal = Set(HostPosition.initial().legalMoves().map { $0.uci })
        let result = await bestMove(client, fen: HostPosition.startFEN, depth: 6)
        XCTAssertNil(result.error)
        XCTAssertNotNil(result.best)
        if let best = result.best { XCTAssertTrue(legal.contains(best), "engine move \(best) not legal") }
    }

    func testEngineBestmoveIsLegalPromotionPosition() async throws {
        let client = makeClient()
        defer { client.terminate() }
        let _startError0 = try await start(client); XCTAssertNil(_startError0)
        let fen = "8/P7/8/8/8/8/k6K/8 w - - 0 1"
        let legal = Set(HostPosition.loadFEN(fen)!.legalMoves().map { $0.uci })
        let result = await bestMove(client, fen: fen, depth: 8)
        XCTAssertNil(result.error)
        if let best = result.best {
            XCTAssertTrue(legal.contains(best), "engine move \(best) not in legal set \(legal)")
        } else {
            XCTFail("no bestmove returned")
        }
    }

    func testEngineStartWithEmbeddedNetNilPath() async throws {
        // The injected tweak starts the engine with a nil EvalFile path and
        // relies on the default net embedded in libstockfish.a (INCBIN).
        // Verify that mode works: start with nil, legal bestmove returned.
        let client = makeClient()
        defer { client.terminate() }
        let startError = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            client.start(withEvalFilePath: nil) { error in cont.resume(returning: error) }
        }
        XCTAssertNil(startError)
        let legal = Set(HostPosition.initial().legalMoves().map { $0.uci })
        let result = await bestMove(client, fen: HostPosition.startFEN, depth: 6)
        XCTAssertNil(result.error)
        if let best = result.best { XCTAssertTrue(legal.contains(best), "embedded-net move \(best) not legal") }
        else { XCTFail("no bestmove with embedded net") }
    }

    func testStopSearchCancelsAndNextRequestIsClean() async throws {
        let client = makeClient()
        defer { client.terminate() }
        let _startError1 = try await start(client); XCTAssertNil(_startError1)
        // Long search, then stop it mid-flight.
        let opts = SFUCIOptions(); opts.depth = 24; opts.movetimeMs = 60_000
        let searchTask = Task { () -> (String?, String?, Error?) in
            await withCheckedContinuation { (cont: CheckedContinuation<(String?, String?, Error?), Never>) in
                client.requestBestMove(forFEN: HostPosition.startFEN, options: opts, newGame: true, timeoutSeconds: 30) { best, ponder, error in
                    cont.resume(returning: (best, ponder, error))
                }
            }
        }
        try? await Task.sleep(nanoseconds: 700_000_000)
        client.stopSearch()
        let cancelled = await searchTask.value
        XCTAssertNil(cancelled.0)
        XCTAssertNotNil(cancelled.2, "stopped search must complete with an error, not a move")
        // The engine's late bestmove must have been drained: next request clean.
        let legal = Set(HostPosition.initial().legalMoves().map { $0.uci })
        let next = await bestMove(client, fen: HostPosition.startFEN, depth: 6)
        XCTAssertNil(next.error)
        if let best = next.best { XCTAssertTrue(legal.contains(best)) } else { XCTFail("no bestmove after stop") }
    }

    func testTerminateThenRestart() async throws {
        let client = makeClient()
        let _startError2 = try await start(client); XCTAssertNil(_startError2)
        let first = await bestMove(client, fen: HostPosition.startFEN, depth: 6)
        XCTAssertNotNil(first.best)
        client.terminate()
        XCTAssertFalse(client.isStarted)
        let _startError3 = try await start(client); XCTAssertNil(_startError3)
        XCTAssertTrue(client.isStarted)
        let second = await bestMove(client, fen: HostPosition.startFEN, depth: 6)
        XCTAssertNil(second.error)
        XCTAssertNotNil(second.best)
        client.terminate()
    }

    func testControllerAIReplyAndAIVsAIChain() async throws {
        let model = ChessModel()
        let controller = StockfishAIController(gameModel: model, context: .passAndPlay)
        defer { controller.terminateEngine() }
        controller.aiColors = [.white, .black] // AI vs AI, offline
        controller.options.depth = 6
        controller.options.movetimeMs = 3000
        controller.options.searchTimeoutSeconds = 20
        controller.options.moveDelaySeconds = 0

        let startError = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            controller.startEngine(withEvalFilePath: bundledNetPathForTest()) { error in cont.resume(returning: error) }
        }
        XCTAssertNil(startError)
        XCTAssertNotNil(bundledNetPathForTest())
        controller.notifyPositionChanged()

        let advanced = await waitUntil(timeout: 90) { model.plyCount >= 4 }
        XCTAssertTrue(advanced, "AI-vs-AI should advance at least 4 plies, got \(model.plyCount): \(model.moveHistory)")
        controller.cancelPendingMove()
        // Every applied move must have been legal (model only applies legal ones,
        // and the controller validates before applying).
        XCTAssertGreaterThanOrEqual(model.plyCount, 4)
    }

    func testPositionChangedDuringSearchDropsEngineMove() async throws {
        let model = ChessModel()
        XCTAssertTrue(model.loadFEN("rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq - 0 1")) // after 1.e4, Black to move
        let controller = StockfishAIController(gameModel: model, context: .vsComputerOffline)
        defer { controller.terminateEngine() }
        controller.aiColors = [.black]
        controller.options.depth = 24 // long search so we can intervene
        controller.options.movetimeMs = 60_000
        controller.options.searchTimeoutSeconds = 30
        controller.options.moveDelaySeconds = 0

        let startError = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            controller.startEngine(withEvalFilePath: bundledNetPathForTest()) { error in cont.resume(returning: error) }
        }
        XCTAssertNil(startError)
        controller.notifyPositionChanged()
        let inFlight = await waitUntil(timeout: 10) { controller.isSearchInFlight }
        XCTAssertTrue(inFlight, "AI search should be in flight")
        // Human intervenes: play a Black move ourselves, changing the position.
        XCTAssertTrue(model.applyUCI("e7e5"))
        XCTAssertEqual(model.plyCount, 1)
        // Engine reply for the old FEN must be dropped, never applied.
        let settled = await waitUntil(timeout: 60) { !controller.isSearchInFlight }
        XCTAssertTrue(settled)
        try? await Task.sleep(nanoseconds: 1_000_000_000) // allow any stale application attempt
        XCTAssertEqual(model.plyCount, 1, "stale engine move must not modify the newer position; history=\(model.moveHistory)")
        XCTAssertEqual(model.moveHistory, ["e7e5"])
    }
}
#endif
