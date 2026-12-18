// ContentView.swift — clean-room SwiftUI board for the Chess44 Host app.
// Board and pieces are drawn entirely by this code (Unicode chess glyphs);
// no Chess.com artwork, fonts, sounds, or other assets are used.

import SwiftUI

private let pieceGlyphs: [Character: String] = [
    "k": "♚", "q": "♛", "r": "♜", "b": "♝", "n": "♞", "p": "♟",
]

struct ContentView: View {
    @StateObject private var viewModel = GameViewModel()
    @State private var showPromotionPicker = false

    var body: some View {
        VStack(spacing: 10) {
            Text("Chess44 Host")
                .font(.title2.bold())
            Text("Standalone clean-room host app with embedded Stockfish 19 — not the Chess.com app.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            Picker("Mode", selection: $viewModel.mode) {
                ForEach(HostGameMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)

            board
                .padding(.horizontal)

            HStack {
                Text(viewModel.statusText)
                    .font(.headline)
                if viewModel.thinking {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                if let last = viewModel.model.lastMoveUCI {
                    Text("Last: \(last)").font(.callout.monospaced())
                }
            }
            .padding(.horizontal)

            if let error = viewModel.engineError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            } else if let rejection = viewModel.lastRejection {
                Text("Engine: \(rejection)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            Picker("Strength", selection: $viewModel.strength) {
                ForEach(HostStrength.allCases, id: \.self) { s in
                    Text(s.rawValue).tag(s)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)

            if viewModel.mode == .analysis {
                HStack {
                    TextField("FEN", text: $viewModel.fenInput)
                        .font(.callout.monospaced())
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                    Button("Load") { viewModel.loadFENFromInput() }
                        .buttonStyle(.bordered)
                }
                .padding(.horizontal)
            }

            HStack(spacing: 12) {
                Button("New Game") { viewModel.newGame() }
                    .buttonStyle(.borderedProminent)
                Button("Flip Board") { viewModel.flipped.toggle() }
                    .buttonStyle(.bordered)
                Button(viewModel.engineReady ? "Engine Ready" : "Start Engine") {
                    viewModel.startEngineIfNeeded()
                }
                .buttonStyle(.bordered)
                .disabled(viewModel.engineReady)
            }

            Text(viewModel.model.fen)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .padding(.horizontal)

            Spacer()
        }
        .padding(.top, 8)
        .onAppear { viewModel.startEngineIfNeeded() }
        .onChange(of: viewModel.model.revision) { _, _ in
            viewModel.positionChanged()
        }
        .task {
            while !Task.isCancelled {
                viewModel.refreshEngineState()
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        .sheet(isPresented: promotionBinding) {
            promotionSheet
        }
    }

    private var promotionBinding: Binding<Bool> {
        Binding(
            get: { viewModel.pendingPromotion != nil },
            set: { if !$0 { viewModel.cancelPromotion() } }
        )
    }

    private var promotionSheet: some View {
        VStack(spacing: 14) {
            Text("Promote to").font(.headline)
            HStack(spacing: 18) {
                ForEach(["q", "r", "b", "n"], id: \.self) { kind in
                    Button {
                        viewModel.completePromotion(kind: Character(kind))
                    } label: {
                        Text(pieceGlyphs[Character(kind)] ?? "?")
                            .font(.system(size: 44))
                    }
                }
            }
        }
        .padding(24)
        .presentationDetents([.fraction(0.28)])
    }

    private var board: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let cell = side / 8
            VStack(spacing: 0) {
                ForEach(displayRanks, id: \.self) { rank in
                    HStack(spacing: 0) {
                        ForEach(displayFiles, id: \.self) { file in
                            square(rank: rank, file: file, cell: cell)
                        }
                    }
                }
            }
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.primary.opacity(0.35), lineWidth: 1)
            )
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private var displayRanks: [Int] {
        viewModel.flipped ? Array(0...7) : Array((0...7).reversed())
    }

    private var displayFiles: [Int] {
        viewModel.flipped ? Array((0...7).reversed()) : Array(0...7)
    }

    @ViewBuilder
    private func square(rank: Int, file: Int, cell: CGFloat) -> some View {
        let sq = rank * 8 + file
        let isLight = (file + rank) % 2 == 1
        let isSelected = viewModel.selectedSquare == sq
        let isTarget = viewModel.legalTargetsForSelected.contains(sq)
        let piece = viewModel.model.piece(at: sq)
        ZStack {
            (isLight ? Color(red: 0.93, green: 0.87, blue: 0.72) : Color(red: 0.45, green: 0.55, blue: 0.38))
                .overlay(isSelected ? Color.yellow.opacity(0.55) : Color.clear)
            if isTarget {
                Circle()
                    .fill(Color.primary.opacity(piece == nil ? 0.22 : 0.0))
                    .overlay(Circle().stroke(Color.primary.opacity(piece == nil ? 0 : 0.45), lineWidth: 3))
                    .frame(width: cell * (piece == nil ? 0.34 : 0.92), height: cell * (piece == nil ? 0.34 : 0.92))
            }
            if let piece {
                Text(pieceGlyphs[piece.kind] ?? "?")
                    .font(.system(size: cell * 0.72))
                    .foregroundStyle(piece.isWhite ? Color.white : Color.black)
                    .shadow(color: piece.isWhite ? .black.opacity(0.75) : .white.opacity(0.35), radius: 1.1, x: 0, y: 1)
            }
            VStack {
                HStack {
                    if file == displayFiles.first {
                        Text("\(rank + 1)").font(.system(size: cell * 0.22)).padding(.leading, 2)
                    }
                    Spacer()
                    if rank == displayRanks.last {
                        Text(String(Array("abcdefgh")[file]))
                            .font(.system(size: cell * 0.22)).padding(.trailing, 2)
                    }
                }
                Spacer()
            }
            .foregroundStyle(isLight ? Color(red: 0.45, green: 0.55, blue: 0.38) : Color(red: 0.93, green: 0.87, blue: 0.72))
        }
        .frame(width: cell, height: cell)
        .contentShape(Rectangle())
        .onTapGesture { viewModel.tap(square: sq) }
    }
}
