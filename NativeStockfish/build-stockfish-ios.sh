#!/bin/bash
# build-stockfish-ios.sh — build Stockfish 19 (official tag sf_19) as a static
# library for iOS ARM64, for embedding via SFUCIClient.
#
# STATUS: NOT executed in the environment that assembled this package (no Mac,
# Xcode, or iOS SDK there). Flags/source list are copied from the official
# Stockfish sf_19 Makefile (citations in STOCKFISH-NATIVE.md). First run on a
# Mac may need minor fixes — by design this script fails loudly (set -euo).
#
# Why not `make ARCH=...`? The sf_19 Makefile has no iOS target: its closest
# arch, apple-silicon, is macOS ARM64 (Makefile:397-404), and its Darwin branch
# injects -mmacosx-version-min=10.15 (Makefile:598-606), which must not reach
# an iOS compile. So this script compiles the Makefile's own SRCS list
# (Makefile:79-84, minus main.cpp) directly with clang++ for the iOS target,
# reusing the apple-silicon flag set exactly:
#   -DUSE_POPCNT            (Makefile:773-774, arm64)
#   -DUSE_NEON=8            (Makefile:858, arm_version=8)
#   -march=armv8.2-a+dotprod -DUSE_NEON_DOTPROD   (Makefile:868-869)
#   -O3 -funroll-loops      (Makefile:728-730), -DNDEBUG (Makefile:715)
#   -fno-exceptions -std=c++17 (Makefile:501)
#
# Usage:
#   ./build-stockfish-ios.sh                  # device slice arm64-apple-ios17.0
#   SF_SLICE=simulator ./build-stockfish-ios.sh
# Outputs (in ./StockfishLib/):
#   libstockfish.a                            # static library for chosen slice
#   Stockfish-sf_19/src/**                    # headers needed by SFUCIClient.mm
#   nn-*.nnue                                 # nets (bundle ONE into the app)

set -euo pipefail

SF_TAG="${SF_TAG:-sf_19}"
SLICE="${SF_SLICE:-device}"
HERE="$(cd "$(dirname "$0")" && pwd)"
LIBDIR="$HERE/StockfishLib"
SRCDIR="$LIBDIR/Stockfish-${SF_TAG}/src"
OBJDIR="$LIBDIR/obj-${SLICE}"
ZIPURL="https://github.com/official-stockfish/Stockfish/archive/refs/tags/${SF_TAG}.zip"

case "$SLICE" in
  device)    SDK_NAME="iphoneos";       TARGET="arm64-apple-ios17.0" ;;
  simulator) SDK_NAME="iphonesimulator"; TARGET="arm64-apple-ios17.0-simulator" ;;
  *) echo "unknown SF_SLICE=$SLICE (device|simulator)" >&2; exit 1 ;;
esac

command -v xcrun >/dev/null || { echo "xcrun not found — run on a Mac with Xcode" >&2; exit 1; }
SDKROOT="$(xcrun --sdk "$SDK_NAME" --show-sdk-path)"
echo "== Stockfish ${SF_TAG} for ${SLICE} (target ${TARGET})"
echo "== SDK: $SDKROOT"

mkdir -p "$LIBDIR" "$OBJDIR"

# 1) Fetch official source (pinned tag) if needed.
if [ ! -d "$SRCDIR" ]; then
  echo "== downloading ${ZIPURL}"
  curl -fsSL -o "$LIBDIR/${SF_TAG}.zip" "$ZIPURL"
  (cd "$LIBDIR" && (ditto -x -k "${SF_TAG}.zip" . 2>/dev/null || unzip -qo "${SF_TAG}.zip"))
fi
[ -f "$SRCDIR/uci.cpp" ] || { echo "source layout unexpected: $SRCDIR/uci.cpp missing" >&2; exit 1; }

# 2) Fetch the default NNUE nets with Stockfish's own target
#    (`make net`, Makefile help:1019; net names from evaluate.h, Makefile:1120).
#    The git archive deliberately does not contain the nets.
if ! ls "$SRCDIR"/nn-*.nnue >/dev/null 2>&1; then
  echo "== downloading NNUE nets (make net)"
  make -C "$SRCDIR" net
fi
ls "$SRCDIR"/nn-*.nnue

# 3) Compile the Makefile SRCS (minus main.cpp — SFUCIClient provides the
#    entry point replicating main(), see SFUCIClient.mm) into a static lib.
CXXFLAGS=(
  -target "$TARGET"
  -isysroot "$SDKROOT"
  -O3 -funroll-loops -DNDEBUG
  -std=c++17 -fno-exceptions
  -Wall -Wcast-qual -pedantic -Wextra -Wshadow -Wmissing-prototypes
  -DUSE_POPCNT -DUSE_NEON=8 -DUSE_NEON_DOTPROD
  -march=armv8.2-a+dotprod
  -I"$SRCDIR"
  -c
)

SRCS=(
  attacks.cpp benchmark.cpp bitboard.cpp evaluate.cpp
  misc.cpp movegen.cpp movepick.cpp position.cpp
  search.cpp thread.cpp timeman.cpp tt.cpp uci.cpp ucioption.cpp tune.cpp
  syzygy/tbprobe.cpp
  nnue/nnue_accumulator.cpp nnue/nnue_misc.cpp nnue/network.cpp
  nnue/features/half_ka_v2_hm.cpp nnue/features/full_threats.cpp nnue/features/pp_3wide.cpp
  engine.cpp score.cpp memory.cpp
)

OBJS=()
for src in "${SRCS[@]}"; do
  obj="$OBJDIR/$(echo "$src" | tr '/' '_').o"
  echo "== clang++ $src"
  # shellcheck disable=SC2086
  clang++ "${CXXFLAGS[@]}" "$SRCDIR/$src" -o "$obj"
  OBJS+=("$obj")
done

echo "== archiving libstockfish.a (${#OBJS[@]} objects)"
rm -f "$LIBDIR/libstockfish.a"
ar rcs "$LIBDIR/libstockfish.a" "${OBJS[@]}"
ranlib "$LIBDIR/libstockfish.a" 2>/dev/null || true

# 4) Verify: arch + the UCI loop symbol SFUCIClient depends on.
echo "== verify"
lipo -info "$LIBDIR/libstockfish.a" || file "$LIBDIR/libstockfish.a"
nm -C "$LIBDIR/libstockfish.a" 2>/dev/null | grep -m1 "Stockfish::UCIEngine::loop" \
  || { echo "WARNING: Stockfish::UCIEngine::loop symbol not found — check build log" >&2; }

echo "== done: $LIBDIR/libstockfish.a"
echo "Bundle ONE net from $SRCDIR (nn-*.nnue) as an app resource and pass its"
echo "path to SFUCIClient startWithEvalFilePath:, or use the default net name."
echo "Stockfish is GPLv3 — see STOCKFISH-NATIVE.md before distributing."
