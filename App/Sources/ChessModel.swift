// ChessModel.swift — clean-room chess model for the Chess44 Host app.
//
// This is ORIGINAL code written for this standalone host application. It is
// NOT Chess.com source code and contains no Chess.com assets. It implements
// the SFGameModel protocol (NativeStockfishCore) so the delivered
// StockfishAIController can drive this model exactly as it would drive the
// recovered CHGame model in the original app.
//
// Coordinate convention (host-defined, learned by the controller's probe):
//   rank/file passed to sf_isValidMove…/sf_applyMove… are 0-based:
//   file 0 = 'a' … 7 = 'h'; rank 0 = rank 1 … 7 = rank 8.
// `sf_allLegalMovesLAN` returns UCI strings (e.g. "e2e4", "e7e8q"), which the
// controller membership-checks against the engine's bestmove.
// Promotion char in sf_applyMove… is the UCI letter ('q','r','b','n') or 0.

import Foundation
import Combine
#if canImport(NativeStockfishCore)
import NativeStockfishCore
#endif

// MARK: - Value-type position with complete legal move generation

public struct HostPiece: Equatable {
    /// Lowercase kind letter: p n b r q k.
    public var kind: Character
    public var isWhite: Bool
    public var uciLetter: String { isWhite ? String(kind).uppercased() : String(kind) }
}

public struct HostMove: Equatable {
    public var from: Int          // 0-based square index: rank * 8 + file (rank 0 = rank 1)
    public var to: Int
    public var promotion: Character? = nil  // lowercase q/r/b/n
    public var isEnPassant: Bool = false
    public var isCastle: Bool = false
    public var isDoublePush: Bool = false

    public var uci: String {
        HostPosition.squareName(from) + HostPosition.squareName(to) + (promotion.map(String.init) ?? "")
    }
}

public struct HostPosition: Equatable {
    /// board[rank * 8 + file], rank 0 = rank "1", file 0 = "a".
    public var board: [HostPiece?]
    public var whiteToMove: Bool
    /// Castling rights bitmask: 1 = K, 2 = Q, 4 = k, 8 = q.
    public var castling: Int
    /// En-passant target square index, or -1.
    public var enPassantSquare: Int
    public var halfmoveClock: Int
    public var fullmoveNumber: Int

    public init(board: [HostPiece?], whiteToMove: Bool, castling: Int, enPassantSquare: Int, halfmoveClock: Int, fullmoveNumber: Int) {
        self.board = board
        self.whiteToMove = whiteToMove
        self.castling = castling
        self.enPassantSquare = enPassantSquare
        self.halfmoveClock = halfmoveClock
        self.fullmoveNumber = fullmoveNumber
    }

    public static func squareName(_ sq: Int) -> String {
        let f = sq % 8, r = sq / 8
        let files = Array("abcdefgh"); return "\(files[f])\(r + 1)"
    }

    public static func squareIndex(file: Int, rank: Int) -> Int { rank * 8 + file }

    public static let startFEN = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"

    public static func initial() -> HostPosition {
        loadFEN(startFEN)! // known-good constant
    }

    // MARK: FEN

    public func fen() -> String {
        var rows: [String] = []
        for rank in stride(from: 7, through: 0, by: -1) {
            var row = ""
            var empty = 0
            for file in 0..<8 {
                if let p = board[rank * 8 + file] {
                    if empty > 0 { row += String(empty); empty = 0 }
                    row += p.uciLetter
                } else {
                    empty += 1
                }
            }
            if empty > 0 { row += String(empty) }
            rows.append(row)
        }
        var cast = ""
        if castling & 1 != 0 { cast += "K" }
        if castling & 2 != 0 { cast += "Q" }
        if castling & 4 != 0 { cast += "k" }
        if castling & 8 != 0 { cast += "q" }
        if cast.isEmpty { cast = "-" }
        let ep = enPassantSquare >= 0 ? HostPosition.squareName(enPassantSquare) : "-"
        return "\(rows.joined(separator: "/")) \(whiteToMove ? "w" : "b") \(cast) \(ep) \(halfmoveClock) \(fullmoveNumber)"
    }

    public static func loadFEN(_ fen: String) -> HostPosition? {
        let fields = fen.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard fields.count >= 1 else { return nil }
        let ranks = fields[0].split(separator: "/")
        guard ranks.count == 8 else { return nil }
        var board: [HostPiece?] = Array(repeating: nil, count: 64)
        for (rowIdx, rowStr) in ranks.enumerated() {
            let rank = 7 - rowIdx
            var file = 0
            for ch in rowStr {
                if let d = Int(String(ch)) {
                    file += d
                } else {
                    guard file < 8 else { return nil }
                    let isWhite = ch.isUppercase
                    let kind = Character(String(ch).lowercased())
                    guard "pnbrqk".contains(kind) else { return nil }
                    board[rank * 8 + file] = HostPiece(kind: kind, isWhite: isWhite)
                    file += 1
                }
            }
            guard file == 8 else { return nil }
        }
        let white = fields.count < 2 || fields[1] != "b"
        var castling = 0
        if fields.count >= 3 {
            if fields[2].contains("K") { castling |= 1 }
            if fields[2].contains("Q") { castling |= 2 }
            if fields[2].contains("k") { castling |= 4 }
            if fields[2].contains("q") { castling |= 8 }
        }
        var ep = -1
        if fields.count >= 4 && fields[3] != "-" && fields[3].count == 2 {
            let chars = Array(fields[3])
            if let f = chars[0].asciiValue, let r = chars[1].asciiValue, (97...104).contains(f), (49...56).contains(r) {
                ep = Int(r - 49) * 8 + Int(f - 97)
            }
        }
        let half = fields.count >= 5 ? (Int(fields[4]) ?? 0) : 0
        let full = fields.count >= 6 ? (Int(fields[5]) ?? 1) : 1
        return HostPosition(board: board, whiteToMove: white, castling: castling,
                            enPassantSquare: ep, halfmoveClock: half, fullmoveNumber: full)
    }

    // MARK: Attack / check detection

    public func isSquareAttacked(_ sq: Int, byWhite: Bool) -> Bool {
        let file = sq % 8, rank = sq / 8
        // Pawns: a white pawn attacks from one rank below the target.
        let pawnKind: Character = "p"
        let pawnRank = rank + (byWhite ? -1 : 1)
        if (0..<8).contains(pawnRank) {
            for df in [-1, 1] {
                let pf = file + df
                if (0..<8).contains(pf), let p = board[pawnRank * 8 + pf], p.kind == pawnKind, p.isWhite == byWhite {
                    return true
                }
            }
        }
        // Knights
        for (df, dr) in [(1, 2), (2, 1), (2, -1), (1, -2), (-1, -2), (-2, -1), (-2, 1), (-1, 2)] {
            let f = file + df, r = rank + dr
            if (0..<8).contains(f), (0..<8).contains(r), let p = board[r * 8 + f], p.kind == "n", p.isWhite == byWhite {
                return true
            }
        }
        // King
        for df in -1...1 {
            for dr in -1...1 where !(df == 0 && dr == 0) {
                let f = file + df, r = rank + dr
                if (0..<8).contains(f), (0..<8).contains(r), let p = board[r * 8 + f], p.kind == "k", p.isWhite == byWhite {
                    return true
                }
            }
        }
        // Sliders
        let rays: [(Int, Int, [Character])] = [
            (1, 0, ["r", "q"]), (-1, 0, ["r", "q"]), (0, 1, ["r", "q"]), (0, -1, ["r", "q"]),
            (1, 1, ["b", "q"]), (1, -1, ["b", "q"]), (-1, 1, ["b", "q"]), (-1, -1, ["b", "q"]),
        ]
        for (df, dr, kinds) in rays {
            var f = file + df, r = rank + dr
            while (0..<8).contains(f), (0..<8).contains(r) {
                if let p = board[r * 8 + f] {
                    if p.isWhite == byWhite && kinds.contains(p.kind) { return true }
                    break
                }
                f += df; r += dr
            }
        }
        return false
    }

    public func kingSquare(white: Bool) -> Int? {
        for i in 0..<64 {
            if let p = board[i], p.kind == "k", p.isWhite == white { return i }
        }
        return nil
    }

    public var sideToMoveInCheck: Bool {
        guard let k = kingSquare(white: whiteToMove) else { return false }
        return isSquareAttacked(k, byWhite: !whiteToMove)
    }

    // MARK: Move generation

    public func legalMoves() -> [HostMove] {
        pseudoLegalMoves().filter { move in
            var copy = self
            copy.apply(move)
            guard let k = copy.kingSquare(white: whiteToMove) else { return false }
            return !copy.isSquareAttacked(k, byWhite: !whiteToMove)
        }
    }

    public func pseudoLegalMoves() -> [HostMove] {
        var moves: [HostMove] = []
        let white = whiteToMove
        for sq in 0..<64 {
            guard let piece = board[sq], piece.isWhite == white else { continue }
            let f = sq % 8, r = sq / 8
            switch piece.kind {
            case "p":
                let dir = white ? 1 : -1
                let startRank = white ? 1 : 6
                let promoRank = white ? 7 : 0
                let oneR = r + dir
                if (0..<8).contains(oneR) {
                    let one = oneR * 8 + f
                    if board[one] == nil {
                        addPawnMove(&moves, from: sq, to: one, promoRank: promoRank)
                        if r == startRank {
                            let two = (r + 2 * dir) * 8 + f
                            if board[two] == nil {
                                moves.append(HostMove(from: sq, to: two, isDoublePush: true))
                            }
                        }
                    }
                    for df in [-1, 1] {
                        let tf = f + df
                        guard (0..<8).contains(tf) else { continue }
                        let to = oneR * 8 + tf
                        if let target = board[to], target.isWhite != white {
                            addPawnMove(&moves, from: sq, to: to, promoRank: promoRank)
                        } else if to == enPassantSquare {
                            moves.append(HostMove(from: sq, to: to, isEnPassant: true))
                        }
                    }
                }
            case "n", "k":
                var offsets: [(Int, Int)] = piece.kind == "n"
                    ? [(1, 2), (2, 1), (2, -1), (1, -2), (-1, -2), (-2, -1), (-2, 1), (-1, 2)]
                    : [(1, 0), (-1, 0), (0, 1), (0, -1), (1, 1), (1, -1), (-1, 1), (-1, -1)]
                if piece.kind == "k" { offsets += [(2, 0), (-2, 0)] } // castling handled below, targets filtered there
                for (df, dr) in offsets {
                    let tf = f + df, tr = r + dr
                    guard (0..<8).contains(tf), (0..<8).contains(tr) else { continue }
                    let to = tr * 8 + tf
                    let isCastleJump = piece.kind == "k" && abs(df) == 2
                    if isCastleJump { continue } // handled separately below
                    if let target = board[to] {
                        if target.isWhite != white { moves.append(HostMove(from: sq, to: to)) }
                    } else {
                        moves.append(HostMove(from: sq, to: to))
                    }
                }
                if piece.kind == "k" { addCastling(&moves, white: white, from: sq) }
            case "b", "r", "q":
                var dirs: [(Int, Int)] = []
                if piece.kind != "r" { dirs += [(1, 1), (1, -1), (-1, 1), (-1, -1)] }
                if piece.kind != "b" { dirs += [(1, 0), (-1, 0), (0, 1), (0, -1)] }
                for (df, dr) in dirs {
                    var tf = f + df, tr = r + dr
                    while (0..<8).contains(tf), (0..<8).contains(tr) {
                        let to = tr * 8 + tf
                        if let target = board[to] {
                            if target.isWhite != white { moves.append(HostMove(from: sq, to: to)) }
                            break
                        }
                        moves.append(HostMove(from: sq, to: to))
                        tf += df; tr += dr
                    }
                }
            default:
                break
            }
        }
        return moves
    }

    private func addPawnMove(_ moves: inout [HostMove], from: Int, to: Int, promoRank: Int) {
        if to / 8 == promoRank {
            for promo: Character in ["q", "r", "b", "n"] {
                moves.append(HostMove(from: from, to: to, promotion: promo))
            }
        } else {
            moves.append(HostMove(from: from, to: to))
        }
    }

    private func addCastling(_ moves: inout [HostMove], white: Bool, from kingSq: Int) {
        let homeRank = white ? 0 : 7
        guard kingSq == homeRank * 8 + 4 else { return }
        let enemy = !white
        // Kingside
        let kRight = white ? 1 : 4
        if castling & kRight != 0,
           board[homeRank * 8 + 5] == nil, board[homeRank * 8 + 6] == nil,
           board[homeRank * 8 + 7].map({ $0.kind == "r" && $0.isWhite == white }) ?? false,
           ![4, 5, 6].contains(where: { isSquareAttacked(homeRank * 8 + $0, byWhite: enemy) }) {
            moves.append(HostMove(from: kingSq, to: homeRank * 8 + 6, isCastle: true))
        }
        // Queenside
        let qRight = white ? 2 : 8
        if castling & qRight != 0,
           board[homeRank * 8 + 3] == nil, board[homeRank * 8 + 2] == nil, board[homeRank * 8 + 1] == nil,
           board[homeRank * 8 + 0].map({ $0.kind == "r" && $0.isWhite == white }) ?? false,
           ![4, 3, 2].contains(where: { isSquareAttacked(homeRank * 8 + $0, byWhite: enemy) }) {
            moves.append(HostMove(from: kingSq, to: homeRank * 8 + 2, isCastle: true))
        }
    }

    // MARK: Apply

    public mutating func apply(_ move: HostMove) {
        guard let piece = board[move.from] else { return }
        let wasCapture = board[move.to] != nil || move.isEnPassant

        // Castling-rights bookkeeping.
        if piece.kind == "k" {
            castling &= piece.isWhite ? ~3 : ~12
        }
        // Rook leaves its home square, or is captured on it.
        func clearRight(forHomeSquare sq: Int) {
            switch sq {
            case 0: castling &= ~2     // a1 -> Q
            case 7: castling &= ~1     // h1 -> K
            case 56: castling &= ~8    // a8 -> q
            case 63: castling &= ~4    // h8 -> k
            default: break
            }
        }
        clearRight(forHomeSquare: move.from)
        clearRight(forHomeSquare: move.to)

        board[move.from] = nil
        if move.isEnPassant {
            let capturedSq = (move.from / 8) * 8 + (move.to % 8)
            board[capturedSq] = nil
        }
        if let promo = move.promotion {
            board[move.to] = HostPiece(kind: promo, isWhite: piece.isWhite)
        } else {
            board[move.to] = piece
        }
        if move.isCastle {
            let rank = move.from / 8
            if move.to % 8 == 6 {          // kingside: rook h->f
                board[rank * 8 + 5] = board[rank * 8 + 7]
                board[rank * 8 + 7] = nil
            } else {                        // queenside: rook a->d
                board[rank * 8 + 3] = board[rank * 8 + 0]
                board[rank * 8 + 0] = nil
            }
        }
        enPassantSquare = move.isDoublePush ? (move.from + move.to) / 2 : -1
        halfmoveClock = (piece.kind == "p" || wasCapture) ? 0 : halfmoveClock + 1
        if !whiteToMove { fullmoveNumber += 1 }
        whiteToMove.toggle()
    }

    /// Standard perft node count (each promotion counts separately).
    public func perft(depth: Int) -> Int {
        if depth == 0 { return 1 }
        var nodes = 0
        for move in legalMoves() {
            var copy = self
            copy.apply(move)
            nodes += copy.perft(depth: depth - 1)
        }
        return nodes
    }

    public var isCheckmate: Bool { legalMoves().isEmpty && sideToMoveInCheck }
    public var isStalemate: Bool { legalMoves().isEmpty && !sideToMoveInCheck }
}

// MARK: - Observable model adapting HostPosition to SFGameModel

public final class ChessModel: NSObject, ObservableObject {
    @Published public private(set) var revision: Int = 0
    @Published public private(set) var position: HostPosition
    @Published public private(set) var lastMoveUCI: String? = nil
    @Published public private(set) var moveHistory: [String] = []

    public override init() {
        position = HostPosition.initial()
        super.init()
    }

    public var plyCount: Int { moveHistory.count }
    public var fen: String { position.fen() }
    public var whiteToMove: Bool { position.whiteToMove }
    public func piece(at square: Int) -> HostPiece? { position.board[square] }
    public var legalMoves: [HostMove] { position.legalMoves() }

    public func reset() {
        position = HostPosition.initial()
        lastMoveUCI = nil
        moveHistory = []
        revision += 1
    }

    public func loadFEN(_ fen: String) -> Bool {
        guard let pos = HostPosition.loadFEN(fen) else { return false }
        position = pos
        lastMoveUCI = nil
        moveHistory = []
        revision += 1
        return true
    }

    /// Apply a UCI move string ("e2e4" / "e7e8q") if legal. Returns success.
    @discardableResult
    public func applyUCI(_ uci: String) -> Bool {
        guard let move = position.legalMoves().first(where: { $0.uci == uci.lowercased() }) else { return false }
        apply(move)
        return true
    }

    public func apply(_ move: HostMove) {
        position.apply(move)
        lastMoveUCI = move.uci
        moveHistory.append(move.uci)
        revision += 1
    }

    public func legalMoves(from square: Int) -> [HostMove] {
        position.legalMoves().filter { $0.from == square }
    }

    public var isGameOver: Bool { position.legalMoves().isEmpty }
    public var resultText: String? {
        if position.isCheckmate {
            return position.whiteToMove ? "0–1  Black wins by checkmate" : "1–0  White wins by checkmate"
        }
        if position.isStalemate { return "½–½  Stalemate" }
        return nil
    }
}

#if canImport(NativeStockfishCore)
extension ChessModel: SFGameModel {
    public func sf_fenForCurrentPosition() -> String? { position.fen() }
    public func sf_whiteToMove() -> Bool { position.whiteToMove }
    public func sf_blackToMove() -> Bool { !position.whiteToMove }
    public func sf_hasLegalMoves() -> Bool { !position.legalMoves().isEmpty }
    public func sf_isGameOver() -> Bool { position.legalMoves().isEmpty }
    public func sf_allLegalMovesLAN() -> [String]? { position.legalMoves().map { $0.uci } }

    // Rank/file arrive 0-based (file 0='a'…, rank 0=rank1…): the controller
    // converts from UCI letters through the basis it probed with this model.
    public func sf_isValidMove(fromRank sourceRank: Int8, file sourceFile: Int8, destRank: Int8, file destFile: Int8) -> Bool {
        guard (0...7).contains(sourceRank), (0...7).contains(sourceFile),
              (0...7).contains(destRank), (0...7).contains(destFile) else { return false }
        let from = Int(sourceRank) * 8 + Int(sourceFile)
        let to = Int(destRank) * 8 + Int(destFile)
        return position.legalMoves().contains { $0.from == from && $0.to == to }
    }

    public func sf_applyMove(fromRank sourceRank: Int8, file sourceFile: Int8, destRank: Int8, file destFile: Int8, promotedPiece: Int8) -> Bool {
        guard (0...7).contains(sourceRank), (0...7).contains(sourceFile),
              (0...7).contains(destRank), (0...7).contains(destFile) else { return false }
        let from = Int(sourceRank) * 8 + Int(sourceFile)
        let to = Int(destRank) * 8 + Int(destFile)
        let promo: Character? = [Int8(113): "q", Int8(114): "r", Int8(98): "b", Int8(110): "n"][promotedPiece].flatMap { $0.first }
        guard let move = position.legalMoves().first(where: { $0.from == from && $0.to == to && $0.promotion == promo })
            ?? position.legalMoves().first(where: { $0.from == from && $0.to == to }) else { return false }
        apply(move)
        return true
    }
}
#endif
