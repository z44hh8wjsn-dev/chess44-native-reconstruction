// CH44Tweak.mm — Chess44 AI tweak (injected dylib) for the decrypted
// Chess.com 4.10.44 binary. PERSONAL, OFFLINE-ONLY MOD.
//
// This is original code written for this project. It contains no Chess.com
// code or assets. It dynamically bridges to the app's own CHGame/CHBoardView
// objects using only selectors recovered from Mach-O metadata (see
// NATIVE_INVESTIGATION.md), and drives them with the delivered
// StockfishAIController (NativeStockfish), whose hard offline-context guard
// is preserved: in online live/daily games — or any context that cannot be
// positively identified as offline — the AI refuses to act.
//
// Injection model: this .dylib is linked into a locally decrypted, locally
// re-signed copy of the app (see Tweak/inject.sh). It is never part of the
// App Store binary and must not be redistributed with the app.
//
// Notify model: instead of swizzling unknown-signature apply methods, the
// tweak polls the model FEN on a timer while enabled and calls
// notifyPositionChanged when it changes (the controller is idempotent and
// generation-guarded, so redundant notifications are harmless).

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <string.h>
#import <ctype.h>
#import <stdlib.h>
#import <limits.h>

#import "SFUCIClient.h"
#import "StockfishAIController.h"
#import "CH44IconData.h"

// Floating-button artwork (embedded JPEG, decoded once) — the user's gold
// flower-of-life image, same artwork as the Universal Mod Menu icon.
static UIImage *CH44IconImage(void) {
    static UIImage *img;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *data = [NSData dataWithBytes:kCH44IconJpeg length:kCH44IconJpegLen];
        img = [UIImage imageWithData:data];
    });
    return img;
}

// ---------------------------------------------------------------------------
// Dynamic-call helpers (the app's classes are never linked against; every
// call is by selector string recovered from the binary's metadata).
// ---------------------------------------------------------------------------

static id CH44ObjectCall(id target, SEL sel) {
    if (!target || !sel || ![target respondsToSelector:sel]) return nil;
    @try {
        // Only call when the declared return type is an object. Calling an
        // id-returning cast on a struct/primitive-returning method (e.g. a
        // CGPoint `position` accessor) is undefined behaviour and can crash;
        // such selectors are silently skipped instead.
        NSMethodSignature *sig = [target methodSignatureForSelector:sel];
        if (sig) {
            const char *rt = sig.methodReturnType;
            if (!rt || rt[0] != '@') return nil;
        }
        return ((id (*)(id, SEL))objc_msgSend)(target, sel);
    } @catch (id e) {
        return nil;
    }
}

static BOOL CH44BoolCall(id target, SEL sel) {
    if (!target || !sel || ![target respondsToSelector:sel]) return NO;
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(target, sel);
    } @catch (id e) {
        return NO;
    }
}

static BOOL CH44IsKind(id obj, Class cls) { return cls && obj && [obj isKindOfClass:cls]; }

// Foundation value objects (collections/strings/numbers) are never game
// facades; discovery must not send accessors to them (v19 crash fix — a
// __NSSingleObjectArrayI hop deep in the responder chain was being poked).
static BOOL CH44IsFoundationValue(id v);

static BOOL CH44IsKnightSquares(int from, int to) {
    int df = abs(from % 8 - to % 8), dr = abs(from / 8 - to / 8);
    return (df == 1 && dr == 2) || (df == 2 && dr == 1);
}

static BOOL CH44LooksLikeUCI(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length < 4 || s.length > 5) return NO;
    const char *c = s.UTF8String;
    if (!(c[0] >= 'a' && c[0] <= 'h' && c[2] >= 'a' && c[2] <= 'h')) return NO;
    if (!(c[1] >= '1' && c[1] <= '8' && c[3] >= '1' && c[3] <= '8')) return NO;
    if (s.length == 5 && !(c[4] == 'q' || c[4] == 'r' || c[4] == 'b' || c[4] == 'n')) return NO;
    return YES;
}

// FEN shape: 8 rank fields separated by '/', then side-to-move field "w"/"b".
static BOOL CH44LooksLikeFEN(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length < 10) return NO;
    NSArray *parts = [s componentsSeparatedByString:@" "];
    if (parts.count < 2) return NO;
    NSString *board = parts[0];
    NSUInteger slashes = 0;
    for (NSUInteger i = 0; i < board.length; i++) {
        if ([board characterAtIndex:i] == '/') slashes++;
    }
    if (slashes != 7) return NO;
    NSString *side = parts[1];
    return [side isEqualToString:@"w"] || [side isEqualToString:@"b"];
}

// Signature-checked dynamic-call helpers for facades we do not control
// (SwiftUI-era boards). A selector is only invoked when its declared
// argument types match exactly what we are about to pass — this prevents
// ever sending a char where an object pointer is expected (or vice versa).
static NSMethodSignature *CH44Sig(id obj, SEL sel) {
    if (!obj || !sel) return nil;
    @try {
        if ([obj respondsToSelector:sel]) return [obj methodSignatureForSelector:sel];
    } @catch (id e) {}
    return nil;
}

// Argument-type probe via the runtime (NSMethodSignature's
// argumentTypeAtIndex: is not exposed in the iOS SDK headers).
static BOOL CH44ArgTypeIs(id obj, SEL sel, NSUInteger idx, char want) {
    if (!obj || !sel) return NO;
    Method m = class_getInstanceMethod([obj class], sel);
    if (!m) return NO;
    char *t = method_copyArgumentType(m, idx);
    BOOL ok = t && t[0] == want;
    free(t);
    return ok;
}

static BOOL CH44CallStringArg(id obj, SEL sel, NSString *s, BOOL *boolOut) {
    NSMethodSignature *sig = CH44Sig(obj, sel);
    if (!sig || sig.numberOfArguments != 3) return NO;
    if (!CH44ArgTypeIs(obj, sel, 2, '@')) return NO;
    const char *rt = sig.methodReturnType;
    @try {
        if (rt && (rt[0] == 'B' || rt[0] == 'c')) {
            BOOL r = ((BOOL (*)(id, SEL, id))objc_msgSend)(obj, sel, s);
            if (boolOut) *boolOut = r;
        } else {
            ((void (*)(id, SEL, id))objc_msgSend)(obj, sel, s);
            if (boolOut) *boolOut = YES; // void apply: position poll verifies
        }
        return YES;
    } @catch (id e) { return NO; }
}

static BOOL CH44CallTwoStringArgs(id obj, SEL sel, NSString *a, NSString *b, BOOL *boolOut) {
    NSMethodSignature *sig = CH44Sig(obj, sel);
    if (!sig || sig.numberOfArguments != 4) return NO;
    if (!CH44ArgTypeIs(obj, sel, 2, '@') || !CH44ArgTypeIs(obj, sel, 3, '@')) return NO;
    const char *rt = sig.methodReturnType;
    @try {
        if (rt && (rt[0] == 'B' || rt[0] == 'c')) {
            BOOL r = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(obj, sel, a, b);
            if (boolOut) *boolOut = r;
        } else {
            ((void (*)(id, SEL, id, id))objc_msgSend)(obj, sel, a, b);
            if (boolOut) *boolOut = YES;
        }
        return YES;
    } @catch (id e) { return NO; }
}

static BOOL CH44CallCharMove(id obj, SEL sel, char sr, char sf, char dr, char df, BOOL *boolOut) {
    NSMethodSignature *sig = CH44Sig(obj, sel);
    if (!sig || sig.numberOfArguments != 6) return NO;
    for (NSUInteger i = 2; i < 6; i++) {
        if (!CH44ArgTypeIs(obj, sel, i, 'c')) return NO;
    }
    const char *rt = sig.methodReturnType;
    @try {
        if (rt && (rt[0] == 'B' || rt[0] == 'c')) {
            BOOL r = ((BOOL (*)(id, SEL, char, char, char, char))objc_msgSend)(obj, sel, sr, sf, dr, df);
            if (boolOut) *boolOut = r;
        } else {
            ((void (*)(id, SEL, char, char, char, char))objc_msgSend)(obj, sel, sr, sf, dr, df);
            if (boolOut) *boolOut = YES;
        }
        return YES;
    } @catch (id e) { return NO; }
}

static NSArray *CH44UCIApplySelectors(void) {
    return @[@"applyMove:", @"playMove:", @"makeMove:", @"performMove:", @"submitMove:",
             @"commitMove:", @"applyUCIMove:", @"playUCIMove:", @"moveWithUCI:", @"applyUCI:",
             @"playUCI:", @"doMove:", @"executeMove:", @"applyMoveUCI:"];
}

static NSArray *CH44SquareApplySelectors(void) {
    return @[@"moveFrom:to:", @"makeMoveFrom:to:", @"applyMoveFrom:to:",
             @"moveFromSquare:toSquare:", @"makeMoveFromSquare:toSquare:"];
}

static BOOL CH44HasUCIApply(id obj) {
    if (!obj) return NO;
    @try {
        for (NSString *n in CH44UCIApplySelectors()) {
            SEL sel = NSSelectorFromString(n);
            NSMethodSignature *sig = CH44Sig(obj, sel);
            if (sig && sig.numberOfArguments == 3 && CH44ArgTypeIs(obj, sel, 2, '@')) return YES;
        }
        for (NSString *n in CH44SquareApplySelectors()) {
            SEL sel = NSSelectorFromString(n);
            NSMethodSignature *sig = CH44Sig(obj, sel);
            if (sig && sig.numberOfArguments == 4 && CH44ArgTypeIs(obj, sel, 2, '@')) return YES;
        }
    } @catch (id e) { return NO; }
    return NO;
}

// Normalise a rank/file char pair from either candidate basis ('a'/'1' or
// 0/0 — also mixed) to 0-based file/rank. The two encodings occupy disjoint
// ranges, so each axis can be normalised independently and unambiguously.
static BOOL CH44NormalizeSquare(char fileCh, char rankCh, int *fileOut, int *rankOut) {
    int f = (fileCh >= 'a' && fileCh <= 'h') ? fileCh - 'a' : (fileCh >= 0 && fileCh <= 7) ? fileCh : -1;
    int r = (rankCh >= '1' && rankCh <= '8') ? rankCh - '1' : (rankCh >= 0 && rankCh <= 7) ? rankCh : -1;
    if (f < 0 || r < 0) return NO;
    *fileOut = f;
    *rankOut = r;
    return YES;
}

// Ask an arbitrary object for its position FEN under every spelling the
// app's boards/models are known to use; validate the result's shape.
static NSString *CH44FENFromObject(id obj) {
    if (!obj) return nil;
    @try {
        SEL flipped = NSSelectorFromString(@"fenForCurrentPosition:flipped:");
        NSMethodSignature *fsig = CH44Sig(obj, flipped);
        if (fsig && fsig.numberOfArguments == 4 && fsig.methodReturnType && fsig.methodReturnType[0] == '@') {
            id fen = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(obj, flipped, NO, NO);
            if ([fen isKindOfClass:[NSString class]] && CH44LooksLikeFEN((NSString *)fen)) return (NSString *)fen;
        }
        NSArray *names = @[@"fen", @"currentFEN", @"fenString", @"positionFEN", @"currentPositionFEN",
                           @"currentFen", @"fenPosition", @"positionString"];
        for (NSString *n in names) {
            SEL sel = NSSelectorFromString(n);
            NSMethodSignature *sig = CH44Sig(obj, sel);
            if (!sig || sig.numberOfArguments != 2) continue;
            id fen = CH44ObjectCall(obj, sel);
            if ([fen isKindOfClass:[NSString class]] && CH44LooksLikeFEN((NSString *)fen)) return (NSString *)fen;
        }
    } @catch (id e) {}
    return nil;
}

// Extract a validated all-UCI legal-move list from an arbitrary game-shaped
// object, under every accessor/element spelling in use. Returns nil unless
// EVERY element is a UCI-shaped string (fail closed, as before).
static NSArray<NSString *> *CH44LegalMovesFromObject(id obj) {
    if (!obj) return nil;
    @try {
        NSArray *names = @[@"allLegalMoves", @"legalMoves", @"validMoves", @"possibleMoves",
                           @"allowedMoves", @"legalUCIMoves", @"uciMoves", @"movesLAN", @"allMovesLAN"];
        NSArray *props = @[@"lanMove", @"uci", @"uciString", @"uciMove", @"moveString", @"lan", @"stringValue"];
        for (NSString *n in names) {
            id v = CH44ObjectCall(obj, NSSelectorFromString(n));
            if (![v isKindOfClass:[NSArray class]] || [(NSArray *)v count] == 0) continue;
            NSMutableArray *out = [NSMutableArray array];
            BOOL ok = YES;
            for (id el in (NSArray *)v) {
                NSString *uci = nil;
                if ([el isKindOfClass:[NSString class]]) {
                    uci = (NSString *)el;
                } else if ([el isKindOfClass:[NSDictionary class]]) {
                    for (NSString *k in @[@"uci", @"lan", @"move", @"lanMove"]) {
                        id val = ((NSDictionary *)el)[k];
                        if ([val isKindOfClass:[NSString class]]) { uci = (NSString *)val; break; }
                    }
                } else {
                    for (NSString *p in props) {
                        id val = CH44ObjectCall(el, NSSelectorFromString(p));
                        if ([val isKindOfClass:[NSString class]]) { uci = (NSString *)val; break; }
                    }
                }
                if (!CH44LooksLikeUCI(uci)) { ok = NO; break; }
                [out addObject:uci];
            }
            if (ok) return [out copy];
        }
    } @catch (id e) {}
    return nil;
}

// ---------------------------------------------------------------------------
// Reconstructed-position engine (SwiftUI bot boards): the position is read
// from the 64 SwiftChessBoard square views' accessibility labels
// (device-verified format: "Black Rook h8"), legal moves are generated
// locally, and moves are applied by tapping the source/destination
// squares. Board index: rank*8+file, rank 0 = rank 1, file 0 = file a.
// ---------------------------------------------------------------------------

typedef struct { int from, to; char promo; BOOL isEP; BOOL castleK; BOOL castleQ; } CH44Move;

static void CH44AddMove(CH44Move *ms, int *n, int cap, int from, int to, char promo, BOOL ep, BOOL ck, BOOL cq) {
    if (*n < cap) {
        CH44Move m;
        m.from = from;
        m.to = to;
        m.promo = promo;
        m.isEP = ep;
        m.castleK = ck;
        m.castleQ = cq;
        ms[*n] = m;
        (*n)++;
    }
}

static BOOL CH44SqAttacked(const char b[64], int sq, BOOL byWhite) {
    int f = sq % 8, r = sq / 8;
    int pr = byWhite ? r - 1 : r + 1;
    for (int df = -1; df <= 1; df += 2) {
        int pf = f + df;
        if (pf >= 0 && pf < 8 && pr >= 0 && pr < 8 && b[pr * 8 + pf] == (byWhite ? 'P' : 'p')) return YES;
    }
    static const int kN[8][2] = {{1,2},{2,1},{2,-1},{1,-2},{-1,-2},{-2,-1},{-2,1},{-1,2}};
    for (int i = 0; i < 8; i++) {
        int nf = f + kN[i][0], nr = r + kN[i][1];
        if (nf >= 0 && nf < 8 && nr >= 0 && nr < 8 && b[nr * 8 + nf] == (byWhite ? 'N' : 'n')) return YES;
    }
    for (int df = -1; df <= 1; df++) for (int dr = -1; dr <= 1; dr++) {
        if (!df && !dr) continue;
        int nf = f + df, nr = r + dr;
        if (nf >= 0 && nf < 8 && nr >= 0 && nr < 8 && b[nr * 8 + nf] == (byWhite ? 'K' : 'k')) return YES;
    }
    static const int kOrth[4][2] = {{1,0},{-1,0},{0,1},{0,-1}};
    static const int kDiag[4][2] = {{1,1},{1,-1},{-1,1},{-1,-1}};
    for (int d = 0; d < 4; d++) {
        int nf = f, nr = r;
        for (;;) {
            nf += kOrth[d][0]; nr += kOrth[d][1];
            if (nf < 0 || nf > 7 || nr < 0 || nr > 7) break;
            char c = b[nr * 8 + nf];
            if (c == '.') continue;
            if (byWhite ? (c == 'R' || c == 'Q') : (c == 'r' || c == 'q')) return YES;
            break;
        }
        nf = f; nr = r;
        for (;;) {
            nf += kDiag[d][0]; nr += kDiag[d][1];
            if (nf < 0 || nf > 7 || nr < 0 || nr > 7) break;
            char c = b[nr * 8 + nf];
            if (c == '.') continue;
            if (byWhite ? (c == 'B' || c == 'Q') : (c == 'b' || c == 'q')) return YES;
            break;
        }
    }
    return NO;
}

static void CH44ApplyMoveToBoard(const char b[64], CH44Move m, char out[64]) {
    memcpy(out, b, 64);
    char p = out[m.from];
    out[m.from] = '.';
    out[m.to] = m.promo ? (isupper((unsigned char)p) ? toupper((unsigned char)m.promo) : m.promo) : p;
    if (m.isEP) out[(m.from / 8) * 8 + (m.to % 8)] = '.';
    if (m.castleK) {
        int rank = (m.from / 8) * 8;
        out[rank + 5] = out[rank + 7];
        out[rank + 7] = '.';
    }
    if (m.castleQ) {
        int rank = (m.from / 8) * 8;
        out[rank + 3] = out[rank + 0];
        out[rank + 0] = '.';
    }
}

static NSArray<NSString *> *CH44GenLegalMovesLAN(const char b[64], BOOL white, int castling, int epIdx) {
    CH44Move ms[256];
    int n = 0;
    static const int kN[8][2] = {{1,2},{2,1},{2,-1},{1,-2},{-1,-2},{-2,-1},{-2,1},{-1,2}};
    static const int kK[8][2] = {{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}};
    static const int kOrth[4][2] = {{1,0},{-1,0},{0,1},{0,-1}};
    static const int kDiag[4][2] = {{1,1},{1,-1},{-1,1},{-1,-1}};
    for (int sq = 0; sq < 64; sq++) {
        char p = b[sq];
        if (p == '.') continue;
        if (white != (BOOL)isupper((unsigned char)p)) continue;
        int f = sq % 8, r = sq / 8;
        char up = toupper((unsigned char)p);
        if (up == 'P') {
            int dir = white ? 8 : -8;
            int startRank = white ? 1 : 6;
            int promoRank = white ? 7 : 0;
            int one = sq + dir;
            if (one >= 0 && one < 64 && b[one] == '.') {
                if (one / 8 == promoRank) {
                    const char kPromo[4] = {'q', 'r', 'b', 'n'};
                    for (int pi = 0; pi < 4; pi++) CH44AddMove(ms, &n, 256, sq, one, kPromo[pi], NO, NO, NO);
                } else {
                    CH44AddMove(ms, &n, 256, sq, one, 0, NO, NO, NO);
                    int two = sq + dir * 2;
                    if (r == startRank && b[two] == '.') CH44AddMove(ms, &n, 256, sq, two, 0, NO, NO, NO);
                }
            }
            for (int df = -1; df <= 1; df += 2) {
                int nf = f + df;
                if (nf < 0 || nf > 7) continue;
                int to = sq + dir + df;
                if (to < 0 || to >= 64) continue;
                char t = b[to];
                BOOL enemy = t != '.' && (white != (BOOL)isupper((unsigned char)t));
                if (enemy) {
                    if (to / 8 == promoRank) {
                        const char kPromo[4] = {'q', 'r', 'b', 'n'};
                        for (int pi = 0; pi < 4; pi++) CH44AddMove(ms, &n, 256, sq, to, kPromo[pi], NO, NO, NO);
                    } else {
                        CH44AddMove(ms, &n, 256, sq, to, 0, NO, NO, NO);
                    }
                } else if (to == epIdx) {
                    CH44AddMove(ms, &n, 256, sq, to, 0, YES, NO, NO);
                }
            }
        } else if (up == 'N' || up == 'K') {
            const int (*dirs)[2] = (up == 'N') ? kN : kK;
            for (int i = 0; i < 8; i++) {
                int nf = f + dirs[i][0], nr = r + dirs[i][1];
                if (nf < 0 || nf > 7 || nr < 0 || nr > 7) continue;
                char t = b[nr * 8 + nf];
                if (t == '.' || white != (BOOL)isupper((unsigned char)t)) CH44AddMove(ms, &n, 256, sq, nr * 8 + nf, 0, NO, NO, NO);
            }
            if (up == 'K') {
                if (white && sq == 4) {
                    if ((castling & 1) && b[7] == 'R' && b[5] == '.' && b[6] == '.' &&
                        !CH44SqAttacked(b, 4, NO) && !CH44SqAttacked(b, 5, NO) && !CH44SqAttacked(b, 6, NO)) {
                        CH44AddMove(ms, &n, 256, sq, 6, 0, NO, YES, NO);
                    }
                    if ((castling & 2) && b[0] == 'R' && b[3] == '.' && b[2] == '.' && b[1] == '.' &&
                        !CH44SqAttacked(b, 4, NO) && !CH44SqAttacked(b, 3, NO) && !CH44SqAttacked(b, 2, NO)) {
                        CH44AddMove(ms, &n, 256, sq, 2, 0, NO, NO, YES);
                    }
                }
                if (!white && sq == 60) {
                    if ((castling & 4) && b[63] == 'r' && b[61] == '.' && b[62] == '.' &&
                        !CH44SqAttacked(b, 60, YES) && !CH44SqAttacked(b, 61, YES) && !CH44SqAttacked(b, 62, YES)) {
                        CH44AddMove(ms, &n, 256, sq, 62, 0, NO, YES, NO);
                    }
                    if ((castling & 8) && b[56] == 'r' && b[59] == '.' && b[58] == '.' && b[57] == '.' &&
                        !CH44SqAttacked(b, 60, YES) && !CH44SqAttacked(b, 59, YES) && !CH44SqAttacked(b, 58, YES)) {
                        CH44AddMove(ms, &n, 256, sq, 58, 0, NO, NO, YES);
                    }
                }
            }
        } else {
            const int (*sets[2])[2] = {NULL, NULL};
            int setCount = 0;
            if (up == 'B' || up == 'Q') sets[setCount++] = kDiag;
            if (up == 'R' || up == 'Q') sets[setCount++] = kOrth;
            for (int s = 0; s < setCount; s++) {
                for (int d = 0; d < 4; d++) {
                    int nf = f, nr = r;
                    for (;;) {
                        nf += sets[s][d][0];
                        nr += sets[s][d][1];
                        if (nf < 0 || nf > 7 || nr < 0 || nr > 7) break;
                        int to = nr * 8 + nf;
                        char t = b[to];
                        if (t == '.') {
                            CH44AddMove(ms, &n, 256, sq, to, 0, NO, NO, NO);
                        } else {
                            if (white != (BOOL)isupper((unsigned char)t)) CH44AddMove(ms, &n, 256, sq, to, 0, NO, NO, NO);
                            break;
                        }
                    }
                }
            }
        }
    }
    NSMutableArray *out = [NSMutableArray array];
    char kingChar = white ? 'K' : 'k';
    for (int i = 0; i < n; i++) {
        char tgt = b[ms[i].to];
        if (tgt == (white ? 'k' : 'K')) continue; // never "capture" the king
        char nb[64];
        CH44ApplyMoveToBoard(b, ms[i], nb);
        int ksq = -1;
        for (int sq = 0; sq < 64; sq++) if (nb[sq] == kingChar) { ksq = sq; break; }
        if (ksq < 0 || CH44SqAttacked(nb, ksq, !white)) continue;
        NSString *uci = [NSString stringWithFormat:@"%c%c%c%c%@", 'a' + (ms[i].from % 8), '1' + (ms[i].from / 8),
                                                  'a' + (ms[i].to % 8), '1' + (ms[i].to / 8),
                                                  ms[i].promo ? [NSString stringWithFormat:@"%c", ms[i].promo] : @""];
        [out addObject:uci];
    }
    return [out copy];
}

// --- Helpers for threat pairs / brilliant classification (v18) ---
static int CH44PieceValueCp(char p) {
    switch (toupper((unsigned char)p)) {
        case 'P': return 100;
        case 'N': return 320;
        case 'B': return 330;
        case 'R': return 500;
        case 'Q': return 950;
        default: return 0; // king / empty / unknown
    }
}

static int CH44MaterialWhiteCp(const char b[64]) {
    int s = 0;
    for (int i = 0; i < 64; i++) {
        char c = b[i];
        if (c == '.') continue;
        int v = CH44PieceValueCp(c);
        s += isupper((unsigned char)c) ? v : -v;
    }
    return s;
}

static int CH44MoverMaterialCp(const char b[64], BOOL moverWhite) {
    int w = CH44MaterialWhiteCp(b);
    return moverWhite ? w : -w;
}

static int CH44CastlingMaskForBoard(const char b[64]) {
    int m = 0;
    if (b[4] == 'K') { if (b[7] == 'R') m |= 1; if (b[0] == 'R') m |= 2; }
    if (b[60] == 'k') { if (b[63] == 'r') m |= 4; if (b[56] == 'r') m |= 8; }
    return m;
}

static int CH44NextEpIndex(int from, int to, char piece) {
    if (toupper((unsigned char)piece) == 'P' && abs(to / 8 - from / 8) == 2) {
        return (from % 8) + (((from / 8) + (to / 8)) / 2) * 8;
    }
    return -1;
}

// Build a CH44Move from a UCI string on an arbitrary board (EP/castle flags
// inferred from the piece + squares, mirroring the generator's conventions).
static BOOL CH44MoveFromUCIOnBoard(const char b[64], NSString *uci, int epIdx, CH44Move *out) {
    if (![uci isKindOfClass:[NSString class]] || uci.length < 4 || uci.length > 5) return NO;
    int sf = [uci characterAtIndex:0] - 'a', sr = [uci characterAtIndex:1] - '1';
    int df = [uci characterAtIndex:2] - 'a', dr = [uci characterAtIndex:3] - '1';
    if (sf < 0 || sf > 7 || sr < 0 || sr > 7 || df < 0 || df > 7 || dr < 0 || dr > 7) return NO;
    int from = sr * 8 + sf, to = dr * 8 + df;
    char piece = b[from];
    if (piece == '.') return NO;
    memset(out, 0, sizeof(*out));
    out->from = from;
    out->to = to;
    out->promo = uci.length > 4 ? [uci characterAtIndex:4] : 0;
    if (toupper((unsigned char)piece) == 'P' && to == epIdx && b[to] == '.' && sf != df) out->isEP = YES;
    if (toupper((unsigned char)piece) == 'K') {
        if (df == 6 && sf == 4) out->castleK = YES;
        else if (df == 2 && sf == 4) out->castleQ = YES;
    }
    return YES;
}

// Parse a square accessibility label. Device format: "Black Rook h8";
// empty squares carry no piece word (e.g. "Empty e4" or just "e4").
// Returns YES when a square token was found; pieceOut is 0 for empty.
static BOOL CH44ParseSquareLabel(NSString *label, int *sqOut, char *pieceOut) {
    if (![label isKindOfClass:[NSString class]] || !label.length) return NO;
    NSArray *toks = [label componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    int sq = -1;
    BOOL isWhite = NO, sawColor = NO;
    char piece = 0;
    for (NSString *tok in toks) {
        NSString *low = [tok lowercaseString];
        if (tok.length == 2) {
            unichar c0 = [tok characterAtIndex:0], c1 = [tok characterAtIndex:1];
            if (c0 >= 'a' && c0 <= 'h' && c1 >= '1' && c1 <= '8') sq = (c1 - '1') * 8 + (c0 - 'a');
        }
        if ([low isEqualToString:@"white"]) { isWhite = YES; sawColor = YES; }
        if ([low isEqualToString:@"black"]) { isWhite = NO; sawColor = YES; }
        if ([low isEqualToString:@"pawn"]) piece = 'P';
        else if ([low isEqualToString:@"knight"]) piece = 'N';
        else if ([low isEqualToString:@"bishop"]) piece = 'B';
        else if ([low isEqualToString:@"rook"]) piece = 'R';
        else if ([low isEqualToString:@"queen"]) piece = 'Q';
        else if ([low isEqualToString:@"king"]) piece = 'K';
    }
    if (sq < 0) return NO;
    *sqOut = sq;
    *pieceOut = (piece && sawColor) ? (isWhite ? piece : tolower((unsigned char)piece)) : 0;
    return YES;
}

static BOOL CH44SquareIsSelected(id sq) {
    if (!sq) return NO;
    @try {
        if ([sq respondsToSelector:NSSelectorFromString(@"isSelected")]) {
            return CH44BoolCall(sq, NSSelectorFromString(@"isSelected"));
        }
        id v = [sq valueForKey:@"isSelected"];
        if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    } @catch (id e) {}
    return NO;
}

// Synthetic tap through the window's event dispatch (guarded: every
// private selector is existence-checked first — objc_msgSend to an
// unimplemented selector crashes rather than throwing).
static BOOL CH44SyntheticTap(UIView *targetView) {
    if (!targetView) return NO;
    UIWindow *win = targetView.window;
    if (!win) return NO;
    SEL initTouchSel = NSSelectorFromString(@"initAtPoint:inView:");
    SEL setPhaseSel = NSSelectorFromString(@"setPhase:");
    SEL evSel = NSSelectorFromString(@"_initWithTouch:");
    if (![[UITouch class] instancesRespondToSelector:initTouchSel]) return NO;
    if (![[UITouch class] instancesRespondToSelector:setPhaseSel]) return NO;
    if (![[UIEvent class] instancesRespondToSelector:evSel]) {
        evSel = NSSelectorFromString(@"initWithTouch:");
        if (![[UIEvent class] instancesRespondToSelector:evSel]) return NO;
    }
    CGPoint pt = CGPointMake(targetView.bounds.size.width / 2.0, targetView.bounds.size.height / 2.0);
    UITouch *touch = nil;
    @try {
        id touchAlloc = ((id (*)(id, SEL))objc_msgSend)([UITouch class], NSSelectorFromString(@"alloc"));
        touch = ((id (*)(id, SEL, CGPoint, id))objc_msgSend)(touchAlloc, initTouchSel, pt, targetView);
    } @catch (id e) { return NO; }
    if (!touch) return NO;
    __block UITouch *t = touch;
    __block UIWindow *w = win;
    __block SEL ev = evSel;
    void (^sendPhase)(UITouchPhase) = ^(UITouchPhase phase) {
        @try {
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(t, setPhaseSel, (NSInteger)phase);
            @try { [t setValue:@(CACurrentMediaTime()) forKey:@"timestamp"]; } @catch (id e2) {}
            id evAlloc = ((id (*)(id, SEL))objc_msgSend)([UIEvent class], NSSelectorFromString(@"alloc"));
            UIEvent *event = ((id (*)(id, SEL, id))objc_msgSend)(evAlloc, ev, t);
            [w sendEvent:event];
        } @catch (id e) {}
    };
    sendPhase(UITouchPhaseBegan);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        sendPhase(UITouchPhaseEnded);
    });
    return YES;
}

// Synthetic tap delivered the way UIKit itself dispatches touches: hit-test
// the square's window-space centre and attach the touch to the hit view
// (usually the PieceView covering the square, not the SquareView below it)
// at hit-view coordinates. v9-v11 created the touch at the square's own
// bounds centre on the SquareView, which does not match how the window
// routes touches to the board's gesture recognizers.
static BOOL CH44SyntheticTapHitTest(UIView *targetView, NSString **hitClassOut, int *stageOut) {
    if (!targetView) { if (stageOut) *stageOut = 9; return NO; }
    UIWindow *win = targetView.window;
    BOOL fallbackWin = NO;
    if (!win) {
        // LiveContainer guest views may report no window from here; fall back
        // to a scene key window for hit-testing/sending (stage=1 records this).
        fallbackWin = YES;
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            UIWindow *kw = ((UIWindowScene *)sc).keyWindow;
            if (kw) { win = kw; break; }
        }
    }
    SEL initTouchSel = NSSelectorFromString(@"initAtPoint:inView:");
    if (![[UITouch class] instancesRespondToSelector:initTouchSel]) {
        SEL alt = NSSelectorFromString(@"_initAtPoint:inView:");
        if ([[UITouch class] instancesRespondToSelector:alt]) initTouchSel = alt;
        else { if (stageOut) *stageOut = 2; return NO; }
    }
    SEL setPhaseSel = NSSelectorFromString(@"setPhase:");
    if (![[UITouch class] instancesRespondToSelector:setPhaseSel]) { if (stageOut) *stageOut = 3; return NO; }
    SEL evSel = NSSelectorFromString(@"_initWithTouch:");
    if (![[UIEvent class] instancesRespondToSelector:evSel]) {
        evSel = NSSelectorFromString(@"initWithTouch:");
        if (![[UIEvent class] instancesRespondToSelector:evSel]) { if (stageOut) *stageOut = 4; return NO; }
    }
    @try {
        UIView *hit = targetView;
        CGPoint hp = CGPointMake(targetView.bounds.size.width / 2.0, targetView.bounds.size.height / 2.0);
        if (win) {
            CGPoint wp = [targetView convertPoint:hp toView:win];
            hit = [win hitTest:wp withEvent:nil] ?: targetView;
            hp = [hit convertPoint:wp fromView:win];
        }
        if (hitClassOut) *hitClassOut = NSStringFromClass([hit class]);
        UITouch *touch = ((id (*)(id, SEL, CGPoint, id))objc_msgSend)(
            ((id (*)(id, SEL))objc_msgSend)([UITouch class], NSSelectorFromString(@"alloc")), initTouchSel, hp, hit);
        if (!touch) { if (stageOut) *stageOut = 5; return NO; }
        __block UITouch *t = touch;
        __block UIWindow *w = win;
        void (^sendPhase)(UITouchPhase) = ^(UITouchPhase phase) {
            @try {
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(t, setPhaseSel, (NSInteger)phase);
                @try { [t setValue:@(CACurrentMediaTime()) forKey:@"timestamp"]; } @catch (id e2) {}
                id evAlloc = ((id (*)(id, SEL))objc_msgSend)([UIEvent class], NSSelectorFromString(@"alloc"));
                UIEvent *event = ((id (*)(id, SEL, id))objc_msgSend)(evAlloc, evSel, t);
                if (w) [w sendEvent:event];
                else [[UIApplication sharedApplication] sendEvent:event];
            } @catch (id e) {}
        };
        sendPhase(UITouchPhaseBegan);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            sendPhase(UITouchPhaseEnded);
        });
        if (stageOut) *stageOut = fallbackWin ? 1 : 0;
        return YES;
    } @catch (id e) { if (stageOut) *stageOut = 6; return NO; }
}

// Fallback tap: invoke a gesture recognizer's target action directly
// (state forced to Began via KVC; every step @try-guarded).
static int CH44TapRecogCount; // zero-initialised; incremented by the recognizer walk below
static int CH44TapTargetCount;
static BOOL CH44TapViaRecognizers(UIView *v) {
    UIView *cur = v;
    int depth = 0;
    while (cur && depth < 20) {
        for (UIGestureRecognizer *gr in cur.gestureRecognizers) {
            CH44TapRecogCount++;
            @try {
                @try { [gr setValue:@(3) forKey:@"_state"]; } @catch (id e) {}
                @try {
                    Ivar siv = class_getInstanceVariable([gr class], "_state");
                    if (siv) *(NSInteger *)((char *)(__bridge void *)gr + ivar_getOffset(siv)) = 3; // Ended
                } @catch (id e) {}
                @try {
                    SEL ss = NSSelectorFromString(@"setState:");
                    if ([gr respondsToSelector:ss]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(gr, ss, 3);
                } @catch (id e) {}
                BOOL calledAny = NO;
                id targets = nil;
                @try { targets = [gr valueForKey:@"_targets"]; } @catch (id e) {}
                if ([targets isKindOfClass:[NSArray class]]) {
                    for (id info in (NSArray *)targets) {
                        id tgt = nil;
                        SEL act = NULL;
                        @try { tgt = [info valueForKey:@"target"]; } @catch (id e) {}
                        @try {
                            id av = [info valueForKey:@"action"];
                            if ([av isKindOfClass:[NSValue class]]) act = (SEL)[av pointerValue];
                        } @catch (id e) {}
                        if (tgt && act && [tgt respondsToSelector:act]) {
                            ((void (*)(id, SEL, id))objc_msgSend)(tgt, act, gr);
                            CH44TapTargetCount++;
                            calledAny = YES;
                        }
                    }
                }
                if (calledAny) return YES;
                @try {
                    SEL sa = NSSelectorFromString(@"_sendActions");
                    if ([gr respondsToSelector:sa]) {
                        ((void (*)(id, SEL))objc_msgSend)(gr, sa);
                        CH44TapTargetCount++;
                        return YES;
                    }
                } @catch (id e) {}
            } @catch (id e) {}
        }
        cur = cur.superview;
        depth++;
    }
    return NO;
}

static NSString *CH44DiagTap = nil;
static NSString *CH44DiagHint = nil;
static NSString *CH44DiagThreat = nil;
static NSString *CH44DiagEndgame = nil;
static NSString *CH44DiagIcon = nil;
// CH44TapRecogCount is declared above CH44TapViaRecognizers.

// Tap a square by every dispatch path available. v10's synthetic UITouch
// alone did not move the pawn on the SwiftUI bot board (the retry then hit
// the tap-loop guard: "model rejected applying 'e2e4'"), so v11 also fires
// accessibilityActivate and invokes gesture-recognizer targets directly.
// v12: primary path is the hit-test synthetic tap (correct hit view +
// window coordinates). Recognizer-direct and accessibilityActivate are
// staged fallbacks in applyUCIMove, gated on the square actually becoming
// selected — firing every method unconditionally (v11) could toggle a
// selection back off.
static BOOL CH44TapSquare(UIView *v) {
    return CH44SyntheticTapHitTest(v, NULL, NULL);
}

// Reconstructed game state for SwiftUI bot/coach boards whose game object
// is not reachable: FEN is rebuilt from square labels on every poll;
// side-to-move/castling/en-passant/clocks are tracked by diffing
// successive reconstructions (castling rights inferred from king/rook
// home squares — the one unobservable FEN field).
@interface CH44ReconstructedModel : NSObject
@property (nonatomic, strong) NSDictionary *squareViews; // NSNumber(idx) -> UIView
@property (nonatomic, strong) NSString *boardStr;        // 64 chars, a1 = idx 0
@property (nonatomic, assign) BOOL boardReady;
@property (nonatomic, strong) NSString *prevBoardStr;
@property (nonatomic, assign) char sideToMove;           // 'w' / 'b'
@property (nonatomic, assign) BOOL trackerSeeded;
@property (nonatomic, assign) int halfmove;
@property (nonatomic, assign) int fullmove;
@property (nonatomic, assign) int epIdx;
@property (nonatomic, strong) NSString *lastApplyKey;
@property (nonatomic, assign) NSTimeInterval lastApplyTime;
@property (nonatomic, strong) NSString *cachedFEN;
@property (nonatomic, strong) NSString *cachedFENBoard;
@property (nonatomic, assign) NSTimeInterval cachedFENAt;
+ (instancetype)sharedModel;
- (BOOL)updateWithSquareViews:(NSArray *)views;
- (NSString *)currentFEN;
- (NSArray<NSString *> *)legalMovesUCI;
- (UIView *)squareViewAtIndex:(int)idx;
- (char)hintPieceForUCI:(NSString *)uci;
- (NSString *)hintDetailForUCI:(NSString *)uci;
- (NSString *)techniqueDetailForUCI:(NSString *)uci;
- (char)pieceAtSquareIndex:(int)idx;
- (NSArray<NSNumber *> *)threatenedSquares;
- (NSArray<NSArray<NSNumber *> *> *)threatCapturePairs;
- (NSDictionary *)brilliantInfoForUCI:(NSString *)uci;
- (NSArray<NSDictionary<NSString *, id> *> *)gambitOffersAtCurrentPosition;
- (NSString *)endgameOracleDetail;
- (NSString *)opponentMateThreatUCI;
- (BOOL)applyUCIMove:(NSString *)uci;
@end

static BOOL CH44ParseUCI5(NSString *uci, int *fromOut, int *toOut, char *promoOut) {
    if (![uci isKindOfClass:[NSString class]] || uci.length < 4) return NO;
    int sf = [uci characterAtIndex:0] - 'a', sr = [uci characterAtIndex:1] - '1';
    int df = [uci characterAtIndex:2] - 'a', dr = [uci characterAtIndex:3] - '1';
    if (sf < 0 || sf > 7 || sr < 0 || sr > 7 || df < 0 || df > 7 || dr < 0 || dr > 7) return NO;
    *fromOut = sr * 8 + sf;
    *toOut = dr * 8 + df;
    *promoOut = uci.length > 4 ? [uci characterAtIndex:4] : 0;
    return YES;
}

@implementation CH44ReconstructedModel

+ (instancetype)sharedModel {
    static CH44ReconstructedModel *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[CH44ReconstructedModel alloc] init]; });
    return s;
}

- (BOOL)updateWithSquareViews:(NSArray *)views {
    char b[65];
    memset(b, '.', 64);
    b[64] = '\0';
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    for (id v in views) {
        if (![v isKindOfClass:[UIView class]]) continue;
        NSString *label = nil;
        @try { label = ((UIView *)v).accessibilityLabel; } @catch (id e) {}
        int sq = -1;
        char piece = 0;
        if (CH44ParseSquareLabel(label, &sq, &piece)) {
            b[sq] = piece ? piece : '.';
            map[@(sq)] = v;
        }
    }
    BOOL hasK = NO, hask = NO;
    for (int i = 0; i < 64; i++) {
        if (b[i] == 'K') hasK = YES;
        if (b[i] == 'k') hask = YES;
    }
    if (map.count != 64 || !hasK || !hask) {
        _boardReady = NO;
        return NO;
    }
    _squareViews = [map copy];
    _boardStr = [NSString stringWithCString:b encoding:NSASCIIStringEncoding];
    _boardReady = YES;
    // New-game reset: back at the initial position, reseed the tracker
    // (side to move / clocks / ep) instead of diffing against the last game.
    NSString *initial = [NSString stringWithFormat:@"RNBQKBNRPPPPPPPP%@pppppppprnbqkbnr",
                              [@"" stringByPaddingToLength:24 withString:@"." startingAtIndex:0]];
    if ([_boardStr isEqualToString:initial]) {
        _trackerSeeded = NO;
        _prevBoardStr = nil;
    }
    return YES;
}

- (int)castlingMask {
    if (!_boardReady) return 0;
    const char *b = _boardStr.UTF8String;
    int m = 0;
    if (b[4] == 'K') {
        if (b[7] == 'R') m |= 1;
        if (b[0] == 'R') m |= 2;
    }
    if (b[60] == 'k') {
        if (b[63] == 'r') m |= 4;
        if (b[56] == 'r') m |= 8;
    }
    return m;
}

- (NSString *)currentFEN {
    if (!_boardReady) return nil;
    NSTimeInterval nowT = CACurrentMediaTime();
    if (_cachedFEN && nowT - _cachedFENAt < 0.30 && [_cachedFENBoard isEqualToString:_boardStr]) return _cachedFEN;
    const char *cur = _boardStr.UTF8String;
    if (!_trackerSeeded) {
        _sideToMove = 'w';
        // Seed: a selected square belongs to the side to move (the human's
        // own selection); default White (bot games start White to move).
        for (int i = 0; i < 64; i++) {
            if (cur[i] != '.' && CH44SquareIsSelected(_squareViews[@(i)])) {
                _sideToMove = isupper((unsigned char)cur[i]) ? 'w' : 'b';
                break;
            }
        }
        _halfmove = 0;
        _fullmove = 1;
        _epIdx = -1;
        _trackerSeeded = YES;
    } else if (_prevBoardStr && [_prevBoardStr isEqualToString:_boardStr]) {
        // unchanged position: tracker state stands
    } else if (_prevBoardStr) {
        const char *prev = _prevBoardStr.UTF8String;
        char mover = 0;
        BOOL pawnMoved = NO, capture = NO;
        int newEP = -1;
        for (int i = 0; i < 64; i++) {
            if (prev[i] == cur[i]) continue;
            char c = cur[i];
            if (c != '.') {
                mover = isupper((unsigned char)c) ? 'w' : 'b';
                if (prev[i] != '.') capture = YES;
                if (toupper((unsigned char)c) == 'P') {
                    pawnMoved = YES;
                    for (int j = 0; j < 64; j++) {
                        if (prev[j] == c && cur[j] == '.' && (j % 8) == (i % 8) && abs(j / 8 - i / 8) == 2) {
                            newEP = (i % 8) + (((i / 8) + (j / 8)) / 2) * 8;
                        }
                    }
                }
            }
        }
        if (mover) {
            if (pawnMoved && !capture) {
                // possible en-passant capture: pawn arrived diagonally on empty square
                for (int i = 0; i < 64; i++) {
                    if (prev[i] != cur[i] && cur[i] != '.' && toupper((unsigned char)cur[i]) == 'P' && prev[i] == '.') capture = YES;
                }
            }
            _sideToMove = (mover == 'w') ? 'b' : 'w';
            _halfmove = (pawnMoved || capture) ? 0 : _halfmove + 1;
            if (mover == 'b') _fullmove++;
            _epIdx = newEP;
        }
    }
    _prevBoardStr = _boardStr;
    // Build FEN.
    NSMutableString *fen = [NSMutableString string];
    for (int r = 7; r >= 0; r--) {
        int empty = 0;
        for (int f = 0; f < 8; f++) {
            char c = cur[r * 8 + f];
            if (c == '.') {
                empty++;
            } else {
                if (empty) { [fen appendFormat:@"%d", empty]; empty = 0; }
                [fen appendFormat:@"%c", c];
            }
        }
        if (empty) [fen appendFormat:@"%d", empty];
        if (r > 0) [fen appendString:@"/"];
    }
    int mask = [self castlingMask];
    NSMutableString *cast = [NSMutableString string];
    if (mask & 1) [cast appendString:@"K"];
    if (mask & 2) [cast appendString:@"Q"];
    if (mask & 4) [cast appendString:@"k"];
    if (mask & 8) [cast appendString:@"q"];
    NSString *epStr = _epIdx >= 0 ? [NSString stringWithFormat:@"%c%c", 'a' + (_epIdx % 8), '1' + (_epIdx / 8)] : @"-";
    [fen appendFormat:@" %c %@ %@ %d %d", _sideToMove, cast.length ? cast : @"-", epStr, _halfmove, _fullmove];
    NSString *result = [fen copy];
    _cachedFEN = result;
    _cachedFENBoard = _boardStr;
    _cachedFENAt = nowT;
    return result;
}

- (NSArray<NSString *> *)legalMovesUCI {
    if (!_boardReady) return nil;
    (void)[self currentFEN]; // advance the tracker first
    char b[64];
    const char *s = _boardStr.UTF8String;
    for (int i = 0; i < 64; i++) b[i] = s[i];
    return CH44GenLegalMovesLAN(b, _sideToMove == 'w', [self castlingMask], _epIdx);
}

- (UIView *)squareViewAtIndex:(int)idx {
    return (idx >= 0 && idx < 64) ? _squareViews[@(idx)] : nil;
}

- (char)hintPieceForUCI:(NSString *)uci {
    int from = 0, to = 0; char promo = 0;
    if (!_boardReady || !CH44ParseUCI5(uci, &from, &to, &promo)) return 0;
    return _boardStr.UTF8String[from];
}

// Aggressiveness detail for a hint move: which of capture / check /
// promotion apply (castling rook motion is not modelled for check
// detection — it cannot fabricate a check here, only miss rook-blocked
// lines, which only affects the arrow colour, never legality).
- (NSString *)hintDetailForUCI:(NSString *)uci {
    int from = 0, to = 0; char promo = 0;
    if (!_boardReady || !CH44ParseUCI5(uci, &from, &to, &promo)) return @"";
    const char *s = _boardStr.UTF8String;
    char b[64];
    memcpy(b, s, 64);
    char piece = b[from];
    if (piece == '.') return @"";
    BOOL white = isupper((unsigned char)piece) != 0;
    BOOL capture = b[to] != '.';
    CH44Move m;
    memset(&m, 0, sizeof(m));
    m.from = from;
    m.to = to;
    m.promo = promo;
    if (toupper((unsigned char)piece) == 'P' && to == _epIdx && b[to] == '.' && (from % 8) != (to % 8)) {
        m.isEP = YES;
        capture = YES;
    }
    char nb[64];
    CH44ApplyMoveToBoard(b, m, nb);
    char kingChar = white ? 'k' : 'K';
    int ksq = -1;
    for (int i = 0; i < 64; i++) if (nb[i] == kingChar) { ksq = i; break; }
    BOOL check = ksq >= 0 && CH44SqAttacked(nb, ksq, white);
    BOOL mate = NO;
    if (check) {
        // Fastest-mate flag for mate-in-1: opponent has no legal reply.
        int mask2 = 0;
        if (nb[4] == 'K') { if (nb[7] == 'R') mask2 |= 1; if (nb[0] == 'R') mask2 |= 2; }
        if (nb[60] == 'k') { if (nb[63] == 'r') mask2 |= 4; if (nb[56] == 'r') mask2 |= 8; }
        int ep2 = -1;
        if (toupper((unsigned char)piece) == 'P' && abs(to / 8 - from / 8) == 2) ep2 = (from % 8) + (((from / 8) + (to / 8)) / 2) * 8;
        mate = [CH44GenLegalMovesLAN(nb, !white, mask2, ep2) count] == 0;
    }
    NSMutableArray *parts = [NSMutableArray array];
    if (capture) [parts addObject:@"capture"];
    if (mate) [parts addObject:@"CHECKMATE"];
    else if (check) [parts addObject:@"check"];
    if (promo) [parts addObject:[NSString stringWithFormat:@"promote=%c", toupper((unsigned char)promo)]];
    return [parts componentsJoinedByString:@" · "];
}

// Technique labels for the chosen move (M1.1), researched from standard
// chess tactics (Wikipedia: Chess tactic / annotation symbols) and applied
// ONLY when locally provable from the board before/after the move — this
// enriches the explanation, it never changes which move the arrow shows.
// Detected: castling, en passant, discovered check/attack, double check,
// fork, absolute/relative pin, skewer, deflection, desperado,
// zwischenzug (in-between check), prophylaxis (stops a mate-in-1 threat),
// knight outpost, pawn break. Zugzwang/triangulation are left to the
// engine's evaluation (no local proof, so no label).
- (NSString *)techniqueDetailForUCI:(NSString *)uci {
    int from = 0, to = 0; char promo = 0;
    if (!_boardReady || !CH44ParseUCI5(uci, &from, &to, &promo)) return @"";
    (void)[self currentFEN];
    if (!_boardStr || _boardStr.length != 64) return @"";
    char b[64];
    memcpy(b, _boardStr.UTF8String, 64);
    char piece = b[from];
    if (piece == '.') return @"";
    BOOL white = isupper((unsigned char)piece) != 0;
    char up = toupper((unsigned char)piece);
    CH44Move m;
    if (!CH44MoveFromUCIOnBoard(b, uci, _epIdx, &m)) return @"";
    char nb[64];
    CH44ApplyMoveToBoard(b, m, nb);
    char movedUp = toupper((unsigned char)nb[to]);
    BOOL enemyWhite = !white;
    int eKing = -1, oKing = -1;
    for (int i = 0; i < 64; i++) {
        if (nb[i] == (white ? 'k' : 'K')) eKing = i;
        if (nb[i] == (white ? 'K' : 'k')) oKing = i;
    }
    BOOL capture = (b[to] != '.') || m.isEP;
    // Does the piece on fs attack ts on board bd (pseudo-legal geometry)?
    BOOL (^pieceAttacks)(const char *, int, int) = ^BOOL(const char *bd, int fs, int ts) {
        if (fs < 0 || fs > 63 || ts < 0 || ts > 63 || fs == ts) return NO;
        char pc = bd[fs];
        if (pc == '.') return NO;
        int ff = fs % 8, fr = fs / 8, tf = ts % 8, tr = ts / 8;
        int df = tf - ff, dr = tr - fr;
        char pu = toupper((unsigned char)pc);
        BOOL pw = isupper((unsigned char)pc) != 0;
        if (pu == 'P') return dr == (pw ? 1 : -1) && (df == 1 || df == -1);
        if (pu == 'N') return (abs(df) == 1 && abs(dr) == 2) || (abs(df) == 2 && abs(dr) == 1);
        if (pu == 'K') return abs(df) <= 1 && abs(dr) <= 1;
        BOOL diag = (abs(df) == abs(dr) && df != 0);
        BOOL orth = (df == 0 || dr == 0);
        if (pu == 'B' && !diag) return NO;
        if (pu == 'R' && !orth) return NO;
        if (pu == 'Q' && !diag && !orth) return NO;
        if (pu != 'B' && pu != 'R' && pu != 'Q') return NO;
        int sf = (df > 0) - (df < 0), sr = (dr > 0) - (dr < 0);
        int cf = ff + sf, cr = fr + sr;
        while (cf != tf || cr != tr) {
            if (bd[cr * 8 + cf] != '.') return NO;
            cf += sf; cr += sr;
        }
        return YES;
    };
    NSString *(^sqName)(int) = ^NSString *(int sq) {
        return [NSString stringWithFormat:@"%c%c", 'a' + sq % 8, '1' + sq / 8];
    };
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    BOOL givesCheck = eKing >= 0 && CH44SqAttacked(nb, eKing, white);
    BOOL movedAttacksKing = eKing >= 0 && pieceAttacks(nb, to, eKing);
    // Castling / en passant (structural facts of the move itself).
    if (m.castleK) [parts addObject:@"castling kingside"];
    else if (m.castleQ) [parts addObject:@"castling queenside"];
    if (m.isEP) [parts addObject:@"en passant"];
    // Discovered attack/check: a friendly slider whose line to an enemy
    // king/queen was blocked only by a square this move vacates.
    BOOL discoveredKing = NO, discoveredAttack = NO;
    int discTarget = -1;
    int vacated[2] = { from, m.isEP ? ((from / 8) * 8 + (to % 8)) : -1 };
    for (int sq2 = 0; sq2 < 64 && !discoveredKing; sq2++) {
        char pc = nb[sq2];
        if (pc == '.' || sq2 == to || (isupper((unsigned char)pc) != 0) != white) continue;
        char pu2 = toupper((unsigned char)pc);
        if (pu2 != 'B' && pu2 != 'R' && pu2 != 'Q') continue;
        if (b[sq2] != pc) continue; // must be the same slider standing there before
        int targets[2] = { eKing, -1 };
        int nT = 1;
        for (int i = 0; i < 64; i++) if (nb[i] == (white ? 'q' : 'Q')) { targets[nT++] = i; break; }
        for (int ti = 0; ti < nT; ti++) {
            int tg = targets[ti];
            if (tg < 0 || !pieceAttacks(nb, sq2, tg) || pieceAttacks(b, sq2, tg)) continue;
            int ff = sq2 % 8, fr = sq2 / 8, tf = tg % 8, tr = tg / 8;
            int df2 = tf - ff, dr2 = tr - fr;
            if (!(df2 == 0 || dr2 == 0 || abs(df2) == abs(dr2))) continue;
            int sf = (df2 > 0) - (df2 < 0), sr = (dr2 > 0) - (dr2 < 0);
            BOOL throughVacated = NO;
            for (int vi = 0; vi < 2; vi++) {
                int vs = vacated[vi];
                if (vs < 0) continue;
                int vf = vs % 8, vr = vs / 8;
                int stepsFrom = (sf != 0) ? (vf - ff) / sf : (vr - fr) / sr;
                int stepsTo = (sf != 0) ? (tf - ff) / sf : (tr - fr) / sr;
                if (stepsFrom > 0 && stepsFrom < stepsTo && ff + sf * stepsFrom == vf && fr + sr * stepsFrom == vr) throughVacated = YES;
            }
            if (!throughVacated) continue;
            if (tg == eKing) { discoveredKing = YES; discTarget = tg; }
            else if (!discoveredAttack) { discoveredAttack = YES; discTarget = tg; }
        }
    }
    if (discoveredKing && movedAttacksKing) [parts addObject:@"double check"];
    else if (discoveredKing) [parts addObject:@"discovered check"];
    else if (discoveredAttack) [parts addObject:[NSString stringWithFormat:@"discovered attack on %@", sqName(discTarget)]];
    // Fork: the moved piece attacks 2+ valuable enemy targets (or king+piece).
    int forkCount = 0, forkValue = 0; BOOL forkKing = NO;
    NSMutableArray<NSString *> *forkTargets = [NSMutableArray array];
    for (int i = 0; i < 64; i++) {
        char pc = nb[i];
        if (pc == '.' || (isupper((unsigned char)pc) != 0) != enemyWhite) continue;
        if (!pieceAttacks(nb, to, i)) continue;
        int v = CH44PieceValueCp(pc);
        BOOL isKing = toupper((unsigned char)pc) == 'K';
        if (isKing) forkKing = YES;
        if (v >= 100 || isKing) { forkCount++; forkValue += isKing ? 0 : v; [forkTargets addObject:sqName(i)]; }
    }
    if ((forkKing && forkCount >= 2) || (forkCount >= 2 && forkValue >= 600))
        [parts addObject:[NSString stringWithFormat:@"fork (%@)", [forkTargets componentsJoinedByString:@"+"]]];
    // Pin / skewer along the moved slider's rays.
    if (movedUp == 'B' || movedUp == 'R' || movedUp == 'Q') {
        static const int kDirs[8][2] = {{1,0},{-1,0},{0,1},{0,-1},{1,1},{1,-1},{-1,1},{-1,-1}};
        for (int d = 0; d < 8; d++) {
            BOOL diagDir = kDirs[d][0] != 0 && kDirs[d][1] != 0;
            if (movedUp == 'B' && !diagDir) continue;
            if (movedUp == 'R' && diagDir) continue;
            int f1 = -1, f2 = -1;
            int cf = (to % 8) + kDirs[d][0], cr = (to / 8) + kDirs[d][1];
            while (cf >= 0 && cf < 8 && cr >= 0 && cr < 8) {
                int sq2 = cr * 8 + cf;
                char pc = nb[sq2];
                if (pc != '.') {
                    if (f1 < 0) f1 = sq2;
                    else { f2 = sq2; break; }
                }
                cf += kDirs[d][0]; cr += kDirs[d][1];
            }
            if (f1 < 0 || f2 < 0) continue;
            char p1 = nb[f1], p2 = nb[f2];
            BOOL e1enemy = (isupper((unsigned char)p1) != 0) == enemyWhite;
            BOOL e2enemy = (isupper((unsigned char)p2) != 0) == enemyWhite;
            if (!e1enemy || !e2enemy) continue;
            char u1 = toupper((unsigned char)p1), u2 = toupper((unsigned char)p2);
            if (u2 == 'K' && u1 != 'K') [parts addObject:[NSString stringWithFormat:@"pin on %@ (absolute)", sqName(f1)]];
            else if (u1 == 'K' && CH44PieceValueCp(p2) >= 300) [parts addObject:[NSString stringWithFormat:@"skewer behind king: %@", sqName(f2)]];
            else if (CH44PieceValueCp(p1) > CH44PieceValueCp(p2) && CH44PieceValueCp(p2) >= 100) [parts addObject:[NSString stringWithFormat:@"skewer: %@ behind %@", sqName(f2), sqName(f1)]];
            else if (CH44PieceValueCp(p2) > CH44PieceValueCp(p1) && CH44PieceValueCp(p1) >= 100) [parts addObject:[NSString stringWithFormat:@"pin on %@ (relative)", sqName(f1)]];
            break; // one pin/skewer label is enough
        }
    }
    // Deflection: the move attacks (or captures) a defender of the enemy
    // queen, a rook, or a king escape square next to the king.
    for (int i = 0; i < 64; i++) {
        char pc = nb[i];
        if (pc == '.' || (isupper((unsigned char)pc) != 0) != enemyWhite) continue;
        char pu2 = toupper((unsigned char)pc);
        if (pu2 == 'K' || pu2 == 'P') continue;
        if (!pieceAttacks(nb, to, i)) continue;
        BOOL isDefender = NO;
        for (int j = 0; j < 64 && !isDefender; j++) {
            char pc2 = nb[j];
            if (pc2 == '.' || (isupper((unsigned char)pc2) != 0) != enemyWhite || j == i) continue;
            char pu3 = toupper((unsigned char)pc2);
            if (pu3 == 'Q' || pu3 == 'R' || (pu3 == 'K' && abs(j % 8 - eKing % 8) <= 1 && abs(j / 8 - eKing / 8) <= 1)) {
                if (pieceAttacks(nb, i, j)) isDefender = YES;
            }
        }
        if (isDefender) { [parts addObject:[NSString stringWithFormat:@"deflection: %@ guards more", sqName(i)]]; break; }
    }
    if (parts.count == 0 && capture && b[to] != '.') {
        char victim = b[to];
        char vu = toupper((unsigned char)victim);
        if (vu != 'K' && vu != 'P') {
            for (int j = 0; j < 64; j++) {
                char pc2 = nb[j];
                if (pc2 == '.' || (isupper((unsigned char)pc2) != 0) != enemyWhite) continue;
                char pu3 = toupper((unsigned char)pc2);
                if ((pu3 == 'Q' || pu3 == 'R') && pieceAttacks(b, to, j)) {
                    [parts addObject:[NSString stringWithFormat:@"deflection: captured defender of %@", sqName(j)]];
                    break;
                }
            }
        }
    }
    // Zwischenzug / desperado: piece was en prise where it stood, and this
    // move inserts a check (or a capture) before it can be taken.
    BOOL wasEnPrise = CH44SqAttacked(b, from, enemyWhite);
    BOOL stillAttacked = CH44SqAttacked(nb, to, enemyWhite);
    if (wasEnPrise && givesCheck && (capture || movedAttacksKing || discoveredKing))
        [parts addObject:@"zwischenzug (in-between check)"];
    else if (wasEnPrise && capture && stillAttacked && CH44PieceValueCp(nb[to]) >= 300)
        [parts addObject:@"desperado"];
    // Knight outpost: advanced, pawn-supported, no enemy pawn can chase it.
    if (up == 'N') {
        int rank = to / 8;
        BOOL advanced = white ? (rank >= 4) : (rank <= 3);
        if (advanced && CH44SqAttacked(nb, to, white)) {
            BOOL pawnChases = NO;
            int pr = white ? rank - 1 : rank + 1;
            for (int df = -1; df <= 1; df += 2) {
                int pf = (to % 8) + df;
                if (pf >= 0 && pf < 8 && pr >= 0 && pr < 8 && nb[pr * 8 + pf] == (white ? 'p' : 'P')) pawnChases = YES;
            }
            if (!pawnChases) [parts addObject:@"knight outpost"];
        }
    }
    // Pawn break: a non-capture pawn move that hits an enemy pawn/piece, or
    // a central double push.
    if (up == 'P' && !capture) {
        int tf = to % 8, tr = to / 8;
        BOOL hits = NO;
        int dr2 = white ? 1 : -1;
        for (int df = -1; df <= 1; df += 2) {
            int nf = tf + df, nr = tr + dr2;
            if (nf < 0 || nf > 7 || nr < 0 || nr > 7) continue;
            char pc = nb[nr * 8 + nf];
            if (pc != '.' && (isupper((unsigned char)pc) != 0) == enemyWhite) hits = YES;
        }
        BOOL centralDouble = abs(to - from) == 16 && (from % 8 == 3 || from % 8 == 4);
        if (hits || centralDouble) [parts addObject:@"pawn break"];
    }
    // Prophylaxis: the opponent had a mate-in-1 before this move and has
    // none after it. Computed with local movegen (one ply each way).
    if (oKing >= 0) {
        int maskB = CH44CastlingMaskForBoard(b);
        int maskNb = CH44CastlingMaskForBoard(nb);
        int epNb = CH44NextEpIndex(from, to, piece);
        NSArray<NSString *> *oppBefore = CH44GenLegalMovesLAN(b, enemyWhite, maskB, _epIdx);
        BOOL hadMate = NO;
        for (NSString *ou in oppBefore) {
            CH44Move om;
            if (!CH44MoveFromUCIOnBoard(b, ou, _epIdx, &om)) continue;
            char nb2[64];
            CH44ApplyMoveToBoard(b, om, nb2);
            int ksq = -1;
            for (int i = 0; i < 64; i++) if (nb2[i] == (white ? 'K' : 'k')) { ksq = i; break; }
            if (ksq < 0 || !CH44SqAttacked(nb2, ksq, enemyWhite)) continue;
            int mask2 = CH44CastlingMaskForBoard(nb2);
            int ep2 = CH44NextEpIndex(om.from, om.to, b[om.from]);
            if ([CH44GenLegalMovesLAN(nb2, white, mask2, ep2) count] == 0) { hadMate = YES; break; }
        }
        if (hadMate) {
            NSArray<NSString *> *oppAfter = CH44GenLegalMovesLAN(nb, enemyWhite, maskNb, epNb);
            BOOL stillMates = NO;
            for (NSString *ou in oppAfter) {
                CH44Move om;
                if (!CH44MoveFromUCIOnBoard(nb, ou, epNb, &om)) continue;
                char nb2[64];
                CH44ApplyMoveToBoard(nb, om, nb2);
                int ksq = -1;
                for (int i = 0; i < 64; i++) if (nb2[i] == (white ? 'K' : 'k')) { ksq = i; break; }
                if (ksq < 0 || !CH44SqAttacked(nb2, ksq, enemyWhite)) continue;
                int mask2 = CH44CastlingMaskForBoard(nb2);
                int ep2 = CH44NextEpIndex(om.from, om.to, nb[om.from]);
                if ([CH44GenLegalMovesLAN(nb2, white, mask2, ep2) count] == 0) { stillMates = YES; break; }
            }
            if (!stillMates) [parts addObject:@"prophylaxis: stops mate in 1"];
        }
    }
    if (parts.count > 3) parts = [[parts subarrayWithRange:NSMakeRange(0, 3)] mutableCopy];
    return [parts componentsJoinedByString:@" · "];
}

- (char)pieceAtSquareIndex:(int)idx {
    return (_boardReady && idx >= 0 && idx < 64) ? _boardStr.UTF8String[idx] : 0;
}

// Squares of the side-to-move's pieces that the opponent can capture on
// the next move (hanging/threatened pieces), from local legal movegen.
- (NSArray<NSNumber *> *)threatenedSquares {
    if (!_boardReady) return @[];
    (void)[self currentFEN]; // advance tracker first
    char b[64];
    memcpy(b, _boardStr.UTF8String, 64);
    BOOL white = _sideToMove == 'w';
    NSArray<NSString *> *oppMoves = CH44GenLegalMovesLAN(b, !white, [self castlingMask], -1);
    NSMutableSet *set = [NSMutableSet set];
    for (NSString *uci in oppMoves) {
        int from = 0, to = 0; char promo = 0;
        if (!CH44ParseUCI5(uci, &from, &to, &promo)) continue;
        char victim = b[to];
        if (victim != '.' && (((BOOL)isupper((unsigned char)victim)) == white)) [set addObject:@(to)];
    }
    return [[set allObjects] sortedArrayUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b2) { return [a compare:b2]; }];
}

// Attacker->victim capture pairs for the side to move's threatened pieces:
// every opponent legal capture of a friendly piece as @[@(from), @(victimSq)]
// (EP captures point at the captured pawn's square). Sorted by victim value
// descending, then attacker value ascending, so the arrow cap keeps the
// juiciest threats (several attackers may target the same victim).
- (NSArray<NSArray<NSNumber *> *> *)threatCapturePairs {
    if (!_boardReady) return @[];
    (void)[self currentFEN];
    char b[64];
    memcpy(b, _boardStr.UTF8String, 64);
    BOOL white = _sideToMove == 'w';
    NSArray<NSString *> *oppMoves = CH44GenLegalMovesLAN(b, !white, [self castlingMask], _epIdx);
    NSMutableArray<NSArray<NSNumber *> *> *pairs = [NSMutableArray array];
    NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
    for (NSString *uci in oppMoves) {
        int from = 0, to = 0; char promo = 0;
        if (!CH44ParseUCI5(uci, &from, &to, &promo)) continue;
        char victimSqPiece = b[to];
        int victimSq = to;
        char atk = b[from];
        if (victimSqPiece == '.' && toupper((unsigned char)atk) == 'P' && to == _epIdx && (from % 8) != (to % 8)) {
            victimSq = (from / 8) * 8 + (to % 8); // EP: the pawn being captured
            victimSqPiece = b[victimSq];
        }
        if (victimSqPiece == '.' || ((BOOL)isupper((unsigned char)victimSqPiece)) != white) continue;
        NSNumber *key = @(from * 64 + victimSq);
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [pairs addObject:@[@(from), @(victimSq)]];
    }
    char *bp = b; // pointer alias so the block does not capture the array itself
    [pairs sortUsingComparator:^NSComparisonResult(NSArray<NSNumber *> *a, NSArray<NSNumber *> *b2) {
        int va = CH44PieceValueCp(bp[[a[1] intValue]]), vb = CH44PieceValueCp(bp[[b2[1] intValue]]);
        if (va != vb) return va > vb ? NSOrderedAscending : NSOrderedDescending;
        int aa = CH44PieceValueCp(bp[[a[0] intValue]]), ab = CH44PieceValueCp(bp[[b2[0] intValue]]);
        if (aa != ab) return aa < ab ? NSOrderedAscending : NSOrderedDescending;
        return [a[0] compare:b2[0]];
    }];
    return [pairs copy];
}

// Brilliant-move classification for one candidate UCI move (v18), following
// Chess.com's current definition: a *good piece sacrifice* — the move lets
// the opponent capture material yet (per the engine score, judged by the
// caller) the position stays good. Local check only: after our move, the
// opponent has a legal capture (of the moved piece, or of a piece the moved
// piece was defending) whose best sequence (capture + our best recapture,
// 1 exchange) still leaves the mover down >= 80cp of material. Also flags
// counter-intuitive underpromotions (promo != queen), the classic non-
// sacrifice !!. Returns nil when neither applies; otherwise a dictionary:
//   sacrifice (BOOL), underpromotion (BOOL), netCp (NSNumber, mover material
//   change after the exchange above; <= -80 for a sacrifice), offeredCp.
- (NSString *)endgameOracleDetail {
    if (!_boardReady) return nil;
    (void)[self currentFEN];
    const char *s = _boardStr.UTF8String;
    if (!s) return nil;
    int total = 0;
    char others[16];
    int nOthers = 0;
    for (int i = 0; i < 64; i++) {
        char c = s[i];
        if (c == '.') continue;
        total++;
        char up = toupper((unsigned char)c);
        if (up != 'K' && nOthers < 16) others[nOthers++] = c;
    }
    if (total > 5) return nil;
    if (nOthers == 1) {
        char a = others[0];
        BOOL aw = isupper((unsigned char)a) != 0;
        char upa = toupper((unsigned char)a);
        if (upa == 'B' || upa == 'N') return @"tablebase: insufficient material - drawn";
        if (upa == 'Q') return aw ? @"tablebase: KQ vs K - WIN" : @"tablebase: K vs KQ - WIN for opponent";
        if (upa == 'R') return aw ? @"tablebase: KR vs K - WIN" : @"tablebase: K vs KR - WIN for opponent";
        if (upa == 'P') {
            for (int i = 0; i < 64; i++) if (s[i] == a) {
                int rank = i / 8, file = i % 8;
                if (file == 0 || file == 7) break;
                if ((aw && rank == 6) || (!aw && rank == 1)) return @"tablebase: pawn on 7th vs K - WIN";
            }
        }
        return nil;
    }
    if (nOthers == 2) {
        char a = others[0], b = others[1];
        BOOL aWhite = isupper((unsigned char)a) != 0, bWhite = isupper((unsigned char)b) != 0;
        char ua = toupper((unsigned char)a), ub = toupper((unsigned char)b);
        if (aWhite != bWhite && ua == 'B' && ub == 'B') {
            int colA = -1, colB = -1;
            for (int i = 0; i < 64; i++) {
                if (s[i] == a && colA < 0) colA = (i % 8 + i / 8) % 2;
                if (s[i] == b && colB < 0) colB = (i % 8 + i / 8) % 2;
            }
            if (colA >= 0 && colA == colB) return @"tablebase: same-colour bishops - drawn";
            return nil;
        }
        if (aWhite == bWhite && ((ua == 'B' && ub == 'N') || (ua == 'N' && ub == 'B')))
            return aWhite ? @"tablebase: KBN vs K - WIN" : @"tablebase: K vs KBN - WIN for opponent";
    }
    return nil;
}

- (NSArray<NSDictionary<NSString *, id> *> *)gambitOffersAtCurrentPosition {
    if (!_boardReady) return @[];
    (void)[self currentFEN];
    if (!_boardStr || _boardStr.length != 64) return @[];
    // Named gambits (M1): tabiya position (board + side to move) -> the
    // gambit offer move. FENs are the position BEFORE the gambit is played.
    static const char *kFen[] = {
        "rnbqkbnr/ppp2ppp/8/3p4/3P4/8/PPP1PPPP/RNBQKBNR w KQkq - 0 2",
        "rnbqkbnr/ppp2ppp/8/3p4/3P4/8/PPP1PPPP/RNBQKBNR w KQkq - 0 2",
        "rnbqkbnr/ppp1pppp/8/3p4/2PP4/8/PP2PPPP/RNBQKBNR b KQkq - 0 2",
        "rnbqkbnr/pppppppp/8/8/3P4/8/PPP1PPPP/RNBQKBNR b KQkq - 0 1",
        "rnbqkb1r/pppppppp/5n2/8/2PP4/8/PP2PPPP/RNBQKBNR b KQkq - 0 2",
        "rnbqkbnr/pppp1ppp/8/4p3/4P3/8/PPPP1PPP/RNBQKBNR w KQkq - 0 2",
        "rnbqkb1r/pppp1ppp/5n2/4p3/4P3/2N5/PPPP1PPP/R1BQKBNR w KQkq - 0 3",
        "r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 0 4",
        "r1bqkbnr/pppp1ppp/2n5/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R b KQkq - 0 3",
        "r1bqkbnr/pppp1ppp/2n5/4p3/4P3/5N2/PPPPPPPP/RNBQKBNR w KQkq - 0 3",
        "rnbqkbnr/pppp1ppp/8/8/3pP3/8/PPP1PPPP/RNBQKBNR w KQkq - 0 3",
        "rnbqkbnr/pp1ppppp/8/8/3pP3/8/PPP2PPP/RNBQKBNR w KQkq - 0 3",
        "rnbqkb1r/pp1ppppp/5n2/2pP4/2P5/8/PP2PPPP/RNBQKBNR b KQkq - 0 3",
        "r1bq1rk1/2p1bppp/p1n2n2/1p2p3/4P3/1BP2N2/PP1P1PPP/RNBQR1K1 b - - 0 8",
        "rnbqkbnr/pppp1ppp/8/4p3/4P3/5N2/PPPP1PPP/RNBQKBNR b KQkq - 0 2",
        "rnbqkbnr/pppp1ppp/8/4p3/4P3/5N2/PPPP1PPP/RNBQKBNR b KQkq - 0 2",
        "r1bqkb1r/pppp1ppp/2n2n2/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 0 4",
        "r1bqkb1r/pppp1ppp/2n2n2/4p3/4P3/2N2N2/PPPP1PPP/R1BQKBNR w KQkq - 0 4",
        "rnbqkbnr/pppppppp/8/8/5P2/8/PPPPP1PP/RNBQKBNR b KQkq - 0 1",
        "rnbqkb1r/pppp1ppp/5n2/4p3/4P3/5N2/PPPP1PPP/RNBQKBNR w KQkq - 0 3",
        "rnbqkb1r/pppp1ppp/5n2/4p3/2B1P3/8/PPPP1PPP/RNBQK1NR w KQkq - 0 3",
    };
    static const char *kUci[] = {
        "c2c4", "e2e4", "e7e5", "e7e5", "e7e5", "f2f4", "f2f4", "b2b4", "f7f5", "d2d4",
        "c2c3", "c2c3", "b7b5", "d7d5", "f7f5", "d7d5", "g1g5", "c3e5", "e7e5", "d2d4", "d2d4",
    };
    static const char *kName[] = {
        "Queen's Gambit", "Blackmar-Diemer Gambit", "Albin Countergambit", "Englund Gambit",
        "Budapest Gambit", "King's Gambit", "Vienna Gambit", "Evans Gambit", "Rousseau Gambit",
        "Scotch Gambit", "Danish Gambit", "Smith-Morra Gambit", "Benko Gambit", "Marshall Attack",
        "Latvian Gambit", "Elephant Gambit", "Stafford Gambit", "Halloween Gambit",
        "From's Gambit", "Cochrane Gambit", "Urusov Gambit",
    };
    static const char *kShort[] = {
        "Queen's", "B-D", "Albin", "Englund", "Budapest", "King's", "Vienna", "Evans", "Rousseau",
        "Scotch", "Danish", "Morra", "Benko", "Marshall", "Latvian", "Elephant", "Stafford",
        "Halloween", "From's", "Cochrane", "Urusov",
    };
    static const char *kBlurb[] = {
        "pawn for central control, usually regained with tempo",
        "pawn storm at the black king",
        "space and tactical traps against d4",
        "sharp trap gambit against d4",
        "rapid development, traps on f2 and d4",
        "f-pawn for rapid development and f7 pressure",
        "fast f4 break, lines open at once",
        "flank pawn for c3+d4 center and kingside attack",
        "f5 counterplay against the Italian",
        "central pressure with Bc4 coming",
        "one-two pawns for both bishops out and a fast attack",
        "pawn for open files and quick activity vs Sicilian",
        "queenside pawns for long-term a/b-file pressure",
        "pawn for a ferocious kingside attack",
        "f5 counterattack, sharp club-level chaos",
        "d5 counter, open the center with tempo",
        "Ng5 offers the d5 pawn, trap-heavy",
        "Nxe5 sacrifice, development storm",
        "Bird Opening counterpunch",
        "d4 pawn sac for attack vs Petroff",
        "d4 sacrifice, both bishops out fast",
    };
    NSMutableArray *out = [NSMutableArray array];
    const char *cur = _boardStr.UTF8String;
    for (NSUInteger i = 0; i < sizeof(kFen) / sizeof(kFen[0]); i++) {
        char expb[64];
        int ei = 0;
        const char *fp = kFen[i];
        while (*fp && *fp != ' ') {
            if (*fp == '/') fp++;
            else if (*fp >= '1' && *fp <= '8') { int n = *fp++ - '0'; while (n-- > 0 && ei < 64) expb[ei++] = '.'; }
            else if (ei < 64) expb[ei++] = *fp++;
            else fp++;
        }
        if (ei != 64) continue;
        const char *sp = strchr(kFen[i], ' ');
        if (!sp || sp[1] != _sideToMove) continue;
        if (memcmp(expb, cur, 64) != 0) continue;
        [out addObject:@{ @"name": [NSString stringWithUTF8String:kName[i]],
                           @"short": [NSString stringWithUTF8String:kShort[i]],
                           @"uci": [NSString stringWithUTF8String:kUci[i]],
                           @"blurb": [NSString stringWithUTF8String:kBlurb[i]] }];
    }
    return out;
}

- (NSDictionary *)brilliantInfoForUCI:(NSString *)uci {
    int from = 0, to = 0; char promo = 0;
    if (!_boardReady || !CH44ParseUCI5(uci, &from, &to, &promo)) return nil;
    (void)[self currentFEN];
    char b[64];
    memcpy(b, _boardStr.UTF8String, 64);
    char piece = b[from];
    if (piece == '.') return nil;
    BOOL moverWhite = isupper((unsigned char)piece) != 0;
    CH44Move m;
    if (!CH44MoveFromUCIOnBoard(b, uci, _epIdx, &m)) return nil;
    char nb[64];
    CH44ApplyMoveToBoard(b, m, nb);
    int maskNb = CH44CastlingMaskForBoard(nb);
    int epNb = CH44NextEpIndex(from, to, piece);
    int matBefore = CH44MoverMaterialCp(b, moverWhite);
    BOOL underpromo = promo && toupper((unsigned char)promo) != 'Q';
    int worstNet = INT_MAX;
    NSArray<NSString *> *oppMoves = CH44GenLegalMovesLAN(nb, !moverWhite, maskNb, epNb);
    for (NSString *ouci in oppMoves) {
        CH44Move om;
        if (!CH44MoveFromUCIOnBoard(nb, ouci, epNb, &om)) continue;
        char oppPiece = nb[om.from];
        if (oppPiece == '.') continue;
        int victimSq;
        char victim;
        if (om.isEP) {
            victimSq = (om.from / 8) * 8 + (om.to % 8);
            victim = nb[victimSq];
        } else {
            victimSq = om.to;
            victim = nb[victimSq];
        }
        if (victim == '.' || ((BOOL)isupper((unsigned char)victim)) != moverWhite) continue;
        // Attribute the hang to THIS move: the moved piece itself was taken,
        // or a piece it was defending before the move is no longer defended.
        BOOL attributed = (victimSq == to);
        if (!attributed) {
            attributed = CH44SqAttacked(b, victimSq, moverWhite) && !CH44SqAttacked(nb, victimSq, moverWhite);
        }
        if (!attributed) continue;
        char nb2[64];
        CH44ApplyMoveToBoard(nb, om, nb2);
        int net = CH44MoverMaterialCp(nb2, moverWhite) - matBefore;
        int bestNet = net;
        int mask2 = CH44CastlingMaskForBoard(nb2);
        int ep2 = CH44NextEpIndex(om.from, om.to, oppPiece);
        NSArray<NSString *> *ourMoves = CH44GenLegalMovesLAN(nb2, moverWhite, mask2, ep2);
        char bestNb3[64];
        int bestRecapSq = -1;
        for (NSString *ruci in ourMoves) {
            CH44Move rm;
            if (!CH44MoveFromUCIOnBoard(nb2, ruci, ep2, &rm)) continue;
            if (rm.to != om.to) continue; // recapture of the capturing piece
            char nb3[64];
            CH44ApplyMoveToBoard(nb2, rm, nb3);
            int rnet = CH44MoverMaterialCp(nb3, moverWhite) - matBefore;
            if (rnet > bestNet) {
                bestNet = rnet;
                memcpy(bestNb3, nb3, 64);
                bestRecapSq = rm.to;
            }
        }
        if (bestRecapSq >= 0) {
            // Second exchange (v20): the opponent may itself recapture our
            // recapturing piece on the same square — count that material.
            int mask3 = CH44CastlingMaskForBoard(bestNb3);
            NSArray<NSString *> *oppMoves2 = CH44GenLegalMovesLAN(bestNb3, !moverWhite, mask3, -1);
            for (NSString *ou2 in oppMoves2) {
                CH44Move om2;
                if (!CH44MoveFromUCIOnBoard(bestNb3, ou2, -1, &om2)) continue;
                if (om2.to != bestRecapSq || om2.isEP) continue;
                char nb4[64];
                CH44ApplyMoveToBoard(bestNb3, om2, nb4);
                int net2 = CH44MoverMaterialCp(nb4, moverWhite) - matBefore;
                if (net2 < bestNet) bestNet = net2;
            }
        }
        if (bestNet < worstNet) worstNet = bestNet;
    }
    BOOL sacrifice = (worstNet != INT_MAX && worstNet <= -80);
    if (!sacrifice && !underpromo) {
        // Fallback: the moved piece landed attacked + undefended but the
        // capture is not currently a legal reply (e.g. we gave check), so
        // the loop above never saw it. Material delta of just losing it:
        char landed = nb[to];
        if (CH44PieceValueCp(landed) >= 100 && CH44SqAttacked(nb, to, !moverWhite) && !CH44SqAttacked(nb, to, moverWhite)) {
            char nb2[64];
            memcpy(nb2, nb, 64);
            nb2[to] = '.';
            int net = CH44MoverMaterialCp(nb2, moverWhite) - matBefore;
            if (net <= -80) { sacrifice = YES; worstNet = net; }
        }
    }
    if (!sacrifice && !underpromo) return nil;
    return @{ @"sacrifice": @(sacrifice),
              @"underpromotion": @(underpromo),
              @"netCp": @(sacrifice ? worstNet : 0),
              @"offeredCp": @(CH44PieceValueCp(piece)) };
}

// Opponent move (UCI) that checkmates the side to move on the next move,
// or nil. Fastest-threat detection for the hint display.
- (NSString *)opponentMateThreatUCI {
    if (!_boardReady) return nil;
    (void)[self currentFEN];
    char b[64];
    memcpy(b, _boardStr.UTF8String, 64);
    BOOL white = _sideToMove == 'w';
    NSArray<NSString *> *oppMoves = CH44GenLegalMovesLAN(b, !white, [self castlingMask], -1);
    char kingChar = white ? 'K' : 'k';
    for (NSString *uci in oppMoves) {
        int from = 0, to = 0; char promo = 0;
        if (!CH44ParseUCI5(uci, &from, &to, &promo)) continue;
        char piece = b[from];
        if (piece == '.') continue;
        CH44Move m;
        memset(&m, 0, sizeof(m));
        m.from = from;
        m.to = to;
        m.promo = promo;
        if (toupper((unsigned char)piece) == 'K') {
            if ((to % 8) == 6) m.castleK = YES;
            else if ((to % 8) == 2) m.castleQ = YES;
        }
        char nb[64];
        CH44ApplyMoveToBoard(b, m, nb);
        int ksq = -1;
        for (int i = 0; i < 64; i++) if (nb[i] == kingChar) { ksq = i; break; }
        if (ksq < 0 || !CH44SqAttacked(nb, ksq, !white)) continue;
        int mask2 = 0;
        if (nb[4] == 'K') { if (nb[7] == 'R') mask2 |= 1; if (nb[0] == 'R') mask2 |= 2; }
        if (nb[60] == 'k') { if (nb[63] == 'r') mask2 |= 4; if (nb[56] == 'r') mask2 |= 8; }
        int ep2 = -1;
        if (toupper((unsigned char)piece) == 'P' && abs(to / 8 - from / 8) == 2) ep2 = (from % 8) + (((from / 8) + (to / 8)) / 2) * 8;
        if ([CH44GenLegalMovesLAN(nb, white, mask2, ep2) count] == 0) return uci;
    }
    return nil;
}

- (BOOL)applyUCIMove:(NSString *)uci {
    if (!_boardReady || uci.length < 4) return NO;
    int sf = [uci characterAtIndex:0] - 'a', sr = [uci characterAtIndex:1] - '1';
    int df = [uci characterAtIndex:2] - 'a', dr = [uci characterAtIndex:3] - '1';
    if (sf < 0 || sf > 7 || sr < 0 || sr > 7 || df < 0 || df > 7 || dr < 0 || dr > 7) return NO;
    NSString *key = [NSString stringWithFormat:@"%@|%@", [self currentFEN] ?: @"", uci];
    NSTimeInterval now = CACurrentMediaTime();
    if ([key isEqualToString:_lastApplyKey] && now - _lastApplyTime < 5.0) return YES; // taps already in flight (v10 returned NO -> misleading "model rejected")
    _lastApplyKey = [key copy];
    _lastApplyTime = now;
    UIView *src = _squareViews[@(sr * 8 + sf)];
    UIView *dst = _squareViews[@(dr * 8 + df)];
    if (!src || !dst) return NO;
    NSString *boardAtApply = _boardStr;
    CH44TapRecogCount = 0;
    CH44TapTargetCount = 0;
    __block UIView *d = dst;
    __block UIView *s = src;
    __block int meth = 3;
    __block int tapStage = 9;
    __block NSString *hitCls = nil;
    BOOL ok = CH44SyntheticTapHitTest(src, &hitCls, &tapStage);
    if (ok) meth = 0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!CH44SquareIsSelected(s) && CH44TapViaRecognizers(s)) meth = 1;
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!CH44SquareIsSelected(s)) {
            @try {
                SEL aa = NSSelectorFromString(@"accessibilityActivate");
                UIView *cur = s;
                for (int ai = 0; ai < 12 && cur && meth != 2; ai++, cur = cur.superview) {
                    if ([cur respondsToSelector:aa] && ((BOOL (*)(id, SEL))objc_msgSend)(cur, aa)) meth = 2;
                }
            } @catch (id e) {}
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.85 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        (void)CH44TapSquare(d);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.90 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (meth == 3 && CH44SquareIsSelected(s)) meth = 0;
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.60 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CH44DiagTap = [NSString stringWithFormat:@"tapDiag stg=%d hit=%@ gr=%d tg=%d meth=%d sel=%d moved=%d", tapStage, hitCls ?: @"-", CH44TapRecogCount, CH44TapTargetCount, meth, CH44SquareIsSelected(s) ? 1 : 0, [_boardStr isEqualToString:boardAtApply] ? 0 : 1];
    });
    (void)ok;
    return YES;
}

@end

// ---------------------------------------------------------------------------
// Model adapter: SFGameModel over a live CHGame instance (dynamic calls).
// Char rank/file values are forwarded unchanged to CHGame; the controller's
// basis probe therefore learns CHGame's own basis automatically.
// ---------------------------------------------------------------------------

@interface CH44GameAdapter : NSObject <SFGameModel>
@property (nonatomic, weak, readonly) id game;
- (instancetype)initWithGame:(id)game;
@end

@implementation CH44GameAdapter

- (instancetype)initWithGame:(id)game {
    if (self = [super init]) _game = game;
    return self;
}

- (CH44ReconstructedModel *)reconModel {
    return [_game isKindOfClass:[CH44ReconstructedModel class]] ? (CH44ReconstructedModel *)_game : nil;
}

- (NSString *)sf_fenForCurrentPosition {
    CH44ReconstructedModel *recon = [self reconModel];
    if (recon) return [recon currentFEN];
    return CH44FENFromObject(_game);
}

- (BOOL)sf_whiteToMove {
    CH44ReconstructedModel *recon = [self reconModel];
    if (recon) {
        NSArray *p = [[recon currentFEN] componentsSeparatedByString:@" "];
        return p.count > 1 && [p[1] isEqualToString:@"w"];
    }
    if ([_game respondsToSelector:NSSelectorFromString(@"whiteToMove")]) {
        return CH44BoolCall(_game, NSSelectorFromString(@"whiteToMove"));
    }
    NSArray *p = [CH44FENFromObject(_game) componentsSeparatedByString:@" "];
    return p.count > 1 && [p[1] isEqualToString:@"w"];
}

- (BOOL)sf_blackToMove {
    CH44ReconstructedModel *recon = [self reconModel];
    if (recon) {
        NSArray *p = [[recon currentFEN] componentsSeparatedByString:@" "];
        return p.count > 1 && [p[1] isEqualToString:@"b"];
    }
    if ([_game respondsToSelector:NSSelectorFromString(@"blackToMove")]) {
        return CH44BoolCall(_game, NSSelectorFromString(@"blackToMove"));
    }
    NSArray *p = [CH44FENFromObject(_game) componentsSeparatedByString:@" "];
    return p.count > 1 && [p[1] isEqualToString:@"b"];
}

- (BOOL)sf_hasLegalMoves {
    CH44ReconstructedModel *recon = [self reconModel];
    if (recon) return [recon legalMovesUCI].count > 0;
    if ([_game respondsToSelector:NSSelectorFromString(@"hasLegalMoves")]) {
        return CH44BoolCall(_game, NSSelectorFromString(@"hasLegalMoves"));
    }
    NSArray *legal = CH44LegalMovesFromObject(_game);
    if (legal) return legal.count > 0;
    // No authoritative accessor: a readable FEN means assume moves exist;
    // the engine itself answers "no moves" on a terminal FEN and the
    // controller then rejects harmlessly.
    return CH44FENFromObject(_game) != nil;
}

- (BOOL)sf_isGameOver {
    // CHGame -result enum values are not recoverable from metadata; the glue
    // fallback (no legal moves ⇒ over) is the conservative equivalent.
    return ![self sf_hasLegalMoves];
}

- (NSArray<NSString *> *)sf_allLegalMovesLAN {
    CH44ReconstructedModel *recon = [self reconModel];
    if (recon) return [recon legalMovesUCI];
    return CH44LegalMovesFromObject(_game);
}

- (BOOL)sf_isValidMoveFromRank:(char)sourceRank file:(char)sourceFile
                      destRank:(char)destRank   file:(char)destFile {
    id g = _game;
    if (!g) return NO;
    CH44ReconstructedModel *recon = [self reconModel];
    if (recon) {
        int sf, sr, df, dr;
        if (!CH44NormalizeSquare(sourceFile, sourceRank, &sf, &sr) ||
            !CH44NormalizeSquare(destFile, destRank, &df, &dr)) return NO;
        NSString *uci4 = [NSString stringWithFormat:@"%c%c%c%c", 'a' + sf, '1' + sr, 'a' + df, '1' + dr];
        for (NSString *m in [recon legalMovesUCI]) {
            if ([m hasPrefix:uci4]) return YES;
        }
        return NO;
    }
    // 1) Native char validator (CHGame and kin), signature-verified.
    NSArray *validatorNames = @[@"isValidMoveFromSourceRank:SourceFile:DestRank:DestFile:",
                                @"isLegalMoveFromSourceRank:SourceFile:DestRank:DestFile:",
                                @"isValidMoveFromRank:file:destRank:file:"];
    for (NSString *n in validatorNames) {
        BOOL out = NO;
        if (CH44CallCharMove(g, NSSelectorFromString(n), sourceRank, sourceFile, destRank, destFile, &out)) {
            return out;
        }
    }
    // 2) Legal-UCI list membership (normalising either char basis).
    int sf, sr, df, dr;
    if (CH44NormalizeSquare(sourceFile, sourceRank, &sf, &sr) &&
        CH44NormalizeSquare(destFile, destRank, &df, &dr)) {
        NSString *uci = [NSString stringWithFormat:@"%c%c%c%c", 'a' + sf, '1' + sr, 'a' + df, '1' + dr];
        NSArray *legal = CH44LegalMovesFromObject(g);
        if (legal) {
            for (NSString *m in legal) {
                if ([m hasPrefix:uci]) return YES;
            }
            return NO;
        }
    }
    // 3) UCI-apply facade with no validator/list: the engine move was
    // already generated from this object's own FEN, so it is legal by
    // construction; let the controller's basis probe succeed and the
    // apply step re-normalise the chars back to the same UCI string.
    return CH44HasUCIApply(g);
}

- (BOOL)sf_applyMoveFromRank:(char)sourceRank file:(char)sourceFile
                    destRank:(char)destRank   file:(char)destFile
                promotedPiece:(char)promotedPiece {
    id g = _game;
    if (!g) return NO;
    CH44ReconstructedModel *recon = [self reconModel];
    if (recon) {
        int sf, sr, df, dr;
        if (!CH44NormalizeSquare(sourceFile, sourceRank, &sf, &sr) ||
            !CH44NormalizeSquare(destFile, destRank, &df, &dr)) return NO;
        NSString *uci = [NSString stringWithFormat:@"%c%c%c%c%@", 'a' + sf, '1' + sr, 'a' + df, '1' + dr,
                                                  promotedPiece ? [NSString stringWithFormat:@"%c", promotedPiece] : @""];
        return [recon applyUCIMove:uci];
    }
    Class moveCls = NSClassFromString(@"CHMoveSourceDestination");
    SEL playSel = NSSelectorFromString(@"playSourceDestinationMove:validateMove:animated:nonFatalCode:");
    SEL initSel = NSSelectorFromString(@"initSR:SF:DR:DF:PP:");
    if (moveCls && [g respondsToSelector:playSel] && [moveCls instancesRespondToSelector:initSel]) {
        id move = ((id (*)(id, SEL, char, char, char, char, char))objc_msgSend)(
            [[moveCls alloc] init], initSel, sourceRank, sourceFile, destRank, destFile, promotedPiece);
        if (!move) return NO;
        // Recovered signature: BOOL ...(id move, BOOL validateMove, BOOL animated, int nonFatalCode)
        return ((BOOL (*)(id, SEL, id, BOOL, BOOL, int))objc_msgSend)(g, playSel, move, YES, YES, 0);
    }
    SEL makeSel = NSSelectorFromString(@"makeMoveFromSourceRank:SourceFile:DestRank:DestFile:PromotingPiece:Animated:");
    if ([g respondsToSelector:makeSel]) {
        return ((BOOL (*)(id, SEL, char, char, char, char, char, BOOL))objc_msgSend)(
            g, makeSel, sourceRank, sourceFile, destRank, destFile, promotedPiece, YES);
    }
    // Swift-era facades: apply by UCI string (chars re-normalised to the
    // squares they denote under whichever basis the probe settled on).
    int sf, sr, df, dr;
    if (CH44NormalizeSquare(sourceFile, sourceRank, &sf, &sr) &&
        CH44NormalizeSquare(destFile, destRank, &df, &dr)) {
        NSString *uci = [NSString stringWithFormat:@"%c%c%c%c%@", 'a' + sf, '1' + sr, 'a' + df, '1' + dr,
                                                  promotedPiece ? [NSString stringWithFormat:@"%c", promotedPiece] : @""];
        for (NSString *n in CH44UCIApplySelectors()) {
            BOOL out = NO;
            if (CH44CallStringArg(g, NSSelectorFromString(n), uci, &out)) return out;
        }
        NSString *fromSq = [NSString stringWithFormat:@"%c%c", 'a' + sf, '1' + sr];
        NSString *toSq = [NSString stringWithFormat:@"%c%c", 'a' + df, '1' + dr];
        for (NSString *n in CH44SquareApplySelectors()) {
            BOOL out = NO;
            if (CH44CallTwoStringArgs(g, NSSelectorFromString(n), fromSq, toSq, &out)) return out;
        }
    }
    // Char-coordinate apply variants (signature-verified char args only).
    NSArray *charApplyNames = @[@"applyMoveFromRank:file:destRank:file:",
                                @"makeMoveFromRank:file:destRank:file:",
                                @"playMoveFromRank:file:destRank:file:"];
    for (NSString *n in charApplyNames) {
        BOOL out = NO;
        if (CH44CallCharMove(g, NSSelectorFromString(n), sourceRank, sourceFile, destRank, destFile, &out)) {
            return out;
        }
    }
    return NO;
}

@end

// ---------------------------------------------------------------------------
// Board discovery + context detection (fail-closed).
// ---------------------------------------------------------------------------

// Game resolution: a CHGame may be reachable from the board view itself
// (chessGame/game/... accessors) or anywhere up its responder chain.
// Coaches/lessons and LiveContainer hosting change which view class is
// on screen, so discovery does not rely on CHBoardView alone.
static id CH44GameFromObject(id obj) {
    if (!obj) return nil;
    @try { if (CH44IsFoundationValue(obj)) return nil; } @catch (id e) { return nil; }
    Class gameCls = NSClassFromString(@"CHGame");
    if (gameCls && [obj isKindOfClass:gameCls]) return obj;
    // ObjC accessors reach the CHGame/ObjC-era boards; the expanded list
    // also reaches Swift view-models (viewModel/model/state wrappers).
    // Every candidate is validated (CHGame class or a real FEN) before
    // being trusted, so a same-named but unrelated accessor is harmless.
    NSArray *accessors = @[@"chessGame", @"game", @"currentGame", @"gameModel", @"chessModel",
                           @"model", @"viewModel", @"boardModel", @"gameState", @"state",
                           @"chessBoard", @"board", @"boardView", @"controller",
                           @"delegate", @"dataSource"];
    for (NSString *name in accessors) {
        id v = CH44ObjectCall(obj, NSSelectorFromString(name));
        if (!v) continue;
        @try {
            if (gameCls && [v isKindOfClass:gameCls]) return v;
            if (CH44FENFromObject(v)) return v;
        } @catch (id e) { continue; }
    }
    // Game-shaped facade: the object itself serves a FEN and either a
    // legal-move list or a UCI apply entry point (CHBoardView, Swift
    // board view-models and board containers all fit this shape).
    @try {
    if (CH44FENFromObject(obj) &&
        (CH44LegalMovesFromObject(obj) != nil || CH44HasUCIApply(obj) ||
         [obj respondsToSelector:NSSelectorFromString(@"allLegalMoves")])) {
        return obj;
    }
    } @catch (id e) {}
    return nil;
}

// Ivar scan: the game must be stored somewhere on the board/VC; find it by
// declared type (@"CHGame") or by a *game* ivar name holding a FEN-shaped
// object, regardless of property names. Scanned objects are memoised per
// discovery pass (CH44IvarScanned is reset in CH44FindBoardView).
static NSMutableSet *CH44IvarScanned = nil;

// Is this ivar's type encoding an object reference? ObjC objects encode
// as @"ClassName", but SWIFT object ivars report the bare mangled class
// name with NO '@' prefix (e.g. "_TtC7PlayBot16PlayBotViewModel") — the
// v7 guard (type[0]=='@') therefore skipped every Swift ivar, including
// the PlayBot hosting controller's `viewModel`. Multi-char alphanumeric
// encodings are pointer-sized object references and safe for
// object_getIvar; every PRIMITIVE encoding (the v4 crash: BOOL _gameOver,
// int _gameMode, read as garbage pointers) is a single char, and C
// structs/arrays/pointers/bitfields are excluded explicitly.
static BOOL CH44IvarIsObjectEncoded(const char *type) {
    if (!type) return NO;
    const char *t = type;
    while (*t && strchr("rnVoORNV", *t) && t[1]) t++;
    if (t[0] == '@') return YES;
    if (t[0] == '{' || t[0] == '[' || t[0] == '^' || t[0] == 'b') return NO;
    NSUInteger len = strlen(t);
    if (len < 3) return NO;
    for (NSUInteger i = 0; i < len; i++) {
        char c = t[i];
        if (!(isalnum((unsigned char)c) || c == '_' || c == '$')) return NO;
    }
    return YES;
}

static id CH44GameFromIvars(id obj) {
    if (!obj || [CH44IvarScanned containsObject:obj]) return nil;
    @try { if (CH44IsFoundationValue(obj)) return nil; } @catch (id e) { return nil; }
    @try {
    [CH44IvarScanned addObject:obj];
    Class gameCls = NSClassFromString(@"CHGame");
    SEL fenSel = NSSelectorFromString(@"fenForCurrentPosition:flipped:");
    Class cls = [obj class];
    while (cls && cls != [NSObject class]) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            Ivar iv = ivars[i];
            const char *type = ivar_getTypeEncoding(iv);
            BOOL typeMatch = type && strstr(type, "Game") != NULL;
            const char *name = ivar_getName(iv);
            BOOL nameMatch = NO;
            if (name) {
                NSString *low = [[NSString stringWithUTF8String:name] lowercaseString];
                for (NSString *kw in @[@"game", @"model", @"viewmodel", @"board", @"position", @"state"]) {
                    if ([low containsString:kw]) { nameMatch = YES; break; }
                }
            }
            if (!typeMatch && !nameMatch) continue;
            // object_getIvar is only valid for object-typed ivars; primitive
            // ivars (e.g. BOOL _gameOver, int _gameMode) would return a
            // garbage pointer and crash on the next message send.
            if (!type || !CH44IvarIsObjectEncoded(type)) continue;
            id val = nil;
            @try { val = object_getIvar(obj, iv); } @catch (id e) { continue; }
            if (!val) continue;
            @try { if (CH44IsFoundationValue(val)) continue; } @catch (id e) { continue; }
            @try {
                if (gameCls && [val isKindOfClass:gameCls]) return val;
                if (CH44FENFromObject(val)) return val;
            } @catch (id e) { continue; }
        }
        free(ivars);
        cls = class_getSuperclass(cls);
    }
    } @catch (id e) {}
    return nil;
}

// --- Depth-2 resolution (SwiftUI era) ------------------------------------
// The bot/coach boards are SwiftUI screens hosted in UIKit hosting
// controllers whose *viewModel* ivar holds the game state one object hop
// deeper (device diag: PlayBot.PlayBotScreenHostingController ivars begin
// with `viewModel`). CH44ResolveGameDepth2 walks: the object itself ->
// its accessors -> its object ivars -> each of those objects' accessors,
// ivars and FEN facade — every step validated (CHGame class or a real
// FEN string) and every ivar read type-guarded, so it cannot crash the
// way the unguarded v4 scan did. Scanned objects are memoised per pass.
static NSMutableSet *CH44DeepScanned = nil;
static NSString *CH44DiagGameVia = nil;

static NSArray *CH44ObjectIvarValues(id obj, int maxLevels, NSUInteger cap) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    Class cls = [obj class];
    int lvl = 0;
    while (cls && cls != [NSObject class] && lvl < maxLevels && out.count < cap) {
        unsigned int count = 0;
        Ivar *ivs = class_copyIvarList(cls, &count);
        for (unsigned int i = 0; i < count && out.count < cap; i++) {
            const char *type = ivar_getTypeEncoding(ivs[i]);
            if (!type || !CH44IvarIsObjectEncoded(type)) continue; // object_getIvar: @-typed only
            @try {
                id v = object_getIvar(obj, ivs[i]);
                if (v && ![seen containsObject:v]) {
                    [seen addObject:v];
                    [out addObject:v];
                }
            } @catch (id e) { continue; }
        }
        free(ivs);
        cls = class_getSuperclass(cls);
        lvl++;
    }
    return out;
}

// The hosting controller's Swift view-model: ivar named *viewmodel*
// (preferred) or *model*, object-typed only; accessor as last resort.
static id CH44FindViewModel(id vc) {
    if (!vc) return nil;
    // KVC first: it resolves the accessor/ivar safely by declared type
    // (and reads Swift storage KVC can see), unlike a raw ivar scan.
    @try {
        id v = [vc valueForKey:@"viewModel"];
        if (v) return v;
    } @catch (id e) {}
    @try {
        id v = [vc valueForKey:@"model"];
        if (v && ![v isKindOfClass:[NSString class]]) return v;
    } @catch (id e) {}
    NSMutableArray *candidates = [NSMutableArray array]; // @{name, val}
    Class cls = [vc class];
    int lvl = 0;
    while (cls && cls != [NSObject class] && lvl < 3 && candidates.count < 32) {
        unsigned int count = 0;
        Ivar *ivs = class_copyIvarList(cls, &count);
        for (unsigned int i = 0; i < count && candidates.count < 32; i++) {
            const char *type = ivar_getTypeEncoding(ivs[i]);
            if (!type || !CH44IvarIsObjectEncoded(type)) continue;
            const char *nm = ivar_getName(ivs[i]);
            @try {
                id v = object_getIvar(vc, ivs[i]);
                if (v && nm) [candidates addObject:@{@"name": [[NSString stringWithUTF8String:nm] lowercaseString], @"val": v}];
            } @catch (id e) { continue; }
        }
        free(ivs);
        cls = class_getSuperclass(cls);
        lvl++;
    }
    for (NSDictionary *c in candidates) {
        if ([c[@"name"] containsString:@"viewmodel"]) return c[@"val"];
    }
    for (NSDictionary *c in candidates) {
        if ([c[@"name"] containsString:@"model"]) return c[@"val"];
    }
    return CH44ObjectCall(vc, NSSelectorFromString(@"viewModel"));
}

static BOOL CH44IsFoundationValue(id v) {
    if (!v) return NO;
    return [v isKindOfClass:[NSString class]] || [v isKindOfClass:[NSArray class]] ||
           [v isKindOfClass:[NSDictionary class]] || [v isKindOfClass:[NSSet class]] ||
           [v isKindOfClass:[NSData class]] || [v isKindOfClass:[NSNumber class]] ||
           [v isKindOfClass:[NSDate class]] || [v isKindOfClass:[NSValue class]] ||
           [v isKindOfClass:[NSAttributedString class]] || [v isKindOfClass:[NSError class]];
}

// Objects whose ivars cannot plausibly lead anywhere new (value types,
// collections, views/layers): still FEN-checked by the caller, just not
// deep-scanned themselves.
static BOOL CH44IsLeafOnly(id v) {
    if (!v) return YES;
    if ([v isKindOfClass:[NSString class]] || [v isKindOfClass:[NSNumber class]] ||
        [v isKindOfClass:[NSArray class]] || [v isKindOfClass:[NSDictionary class]] ||
        [v isKindOfClass:[NSSet class]] || [v isKindOfClass:[NSData class]]) return YES;
    if ([v isKindOfClass:[UIView class]] || [v isKindOfClass:[CALayer class]]) return YES;
    return NO;
}

static id CH44ResolveGameDepth2(id obj) {
    if (!obj) return nil;
    @try { if (CH44IsFoundationValue(obj)) return nil; } @catch (id e) { return nil; }
    @try {
    if (!CH44DeepScanned) CH44DeepScanned = [NSMutableSet set];
    if ([CH44DeepScanned containsObject:obj]) return nil;
    [CH44DeepScanned addObject:obj];
    id g = CH44GameFromObject(obj);
    if (g) { CH44DiagGameVia = @"direct"; return g; }
    g = CH44GameFromIvars(obj);
    if (g) { CH44DiagGameVia = @"ivars"; return g; }
    // Accessor results, one hop deeper (accessor -> ivars/FEN).
    NSArray *accNames = @[@"viewModel", @"model", @"gameModel", @"boardModel", @"state",
                          @"gameState", @"controller", @"chessBoard", @"board"];
    for (NSString *name in accNames) {
        id v = CH44ObjectCall(obj, NSSelectorFromString(name));
        if (!v || [CH44DeepScanned containsObject:v]) continue;
        if (CH44IsFoundationValue(v)) continue;
        [CH44DeepScanned addObject:v];
        g = CH44GameFromObject(v);
        if (g) { CH44DiagGameVia = @"accessor"; return g; }
        if (!CH44IsLeafOnly(v)) {
            g = CH44GameFromIvars(v);
            if (g) { CH44DiagGameVia = @"accessor-ivars"; return g; }
        }
    }
    // Ivar values, then their ivars/accessors/FEN facade.
    for (id val in CH44ObjectIvarValues(obj, 2, 48)) {
        if ([CH44DeepScanned containsObject:val]) continue;
        [CH44DeepScanned addObject:val];
        if (CH44IsFoundationValue(val)) continue;
        g = CH44GameFromObject(val);
        if (g) { CH44DiagGameVia = @"ivar"; return g; }
        if (CH44IsLeafOnly(val)) continue;
        g = CH44GameFromIvars(val);
        if (g) { CH44DiagGameVia = @"ivar-deep"; return g; }
        for (id leaf in CH44ObjectIvarValues(val, 1, 16)) {
            if (leaf == val || [CH44DeepScanned containsObject:leaf]) continue;
            [CH44DeepScanned addObject:leaf];
            g = CH44GameFromObject(leaf);
            if (g) { CH44DiagGameVia = @"ivar-leaf"; return g; }
        }
    }
    } @catch (id e) { return nil; }
    return nil;
}

static id CH44GameInResponderChain(id start) {
    id r = start;
    BOOL first = YES;
    while (r) {
        @try {
        id g = CH44GameFromObject(r);
        if (g) return g;
        NSString *clsName = NSStringFromClass([r class]);
        NSString *low = [clsName lowercaseString];
        BOOL isVC = [r isKindOfClass:[UIViewController class]];
        BOOL hosting = [low containsString:@"hosting"];
        BOOL part = [low containsString:@"square"] || [low containsString:@"piece"] ||
                    [low containsString:@"destination"] || [low containsString:@"overlay"] ||
                    [low containsString:@"coordinates"] || [low containsString:@"drag"];
        BOOL boardy = [low containsString:@"board"] && !part;
        if (first || isVC || hosting || boardy) {
            g = CH44ResolveGameDepth2(r);
            if (g) return g;
        } else if (first || isVC) {
            g = CH44GameFromIvars(r);
            if (g) return g;
        }
        } @catch (id e) {
            // A throwing hop/object must never escape and kill the host app.
        }
        first = NO;
        @try { r = [r nextResponder]; } @catch (id e) { r = nil; }
    }
    return nil;
}

static void CH44CollectViews(UIView *root, NSMutableArray *out) {
    if (!root) return;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count > 0) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        [out addObject:v];
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
}

// Discovery diagnostics, surfaced in the panel status line so device
// failures are self-describing in a screenshot (no console access needed).
static int CH44DiagWindows = 0, CH44DiagViews = 0, CH44DiagExact = 0;
static int CH44DiagBoardNamed = 0, CH44DiagGameChains = 0, CH44DiagGameVCs = 0;
static NSString *CH44DiagBoardClasses = nil;
static NSString *CH44DiagVCClasses = nil;
static NSString *CH44DiagExtra = nil;
static NSString *CH44DiagProbe = nil;
static NSString *CH44DiagContextOwner = nil;
static NSArray *CH44DiagSquareViews = nil;

static NSString *CH44TopClassNames(NSDictionary *counts, int limit) {
    if (!counts.count) return @"-";
    NSArray *sorted = [[counts allKeys] sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [counts[b] compare:counts[a]];
    }];
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *k in sorted) {
        if ((int)parts.count >= limit) break;
        [parts addObject:[NSString stringWithFormat:@"%@x%@", k, counts[k]]];
    }
    return [parts componentsJoinedByString:@" "];
}

static void CH44CollectViewControllers(UIViewController *vc, NSMutableArray *out) {
    if (!vc || [out containsObject:vc]) return;
    [out addObject:vc];
    @try {
        for (UIViewController *child in vc.childViewControllers) CH44CollectViewControllers(child, out);
        if ([vc isKindOfClass:[UINavigationController class]]) {
            for (UIViewController *child in ((UINavigationController *)vc).viewControllers) {
                CH44CollectViewControllers(child, out);
            }
        }
        if ([vc isKindOfClass:[UITabBarController class]]) {
            for (UIViewController *child in ((UITabBarController *)vc).viewControllers) {
                CH44CollectViewControllers(child, out);
            }
        }
        if (vc.presentedViewController) CH44CollectViewControllers(vc.presentedViewController, out);
    } @catch (id e) {
        // A transient/deallocated child must not break controller discovery.
    }
}

// Return the view controllers that actually own the board's view, nearest
// first, followed by their parent controllers. UIKit's responder chain is not
// guaranteed to expose the owning controller for every embedded/hosted view.
static NSArray *CH44OwningViewControllerChainForBoard(id board) {
    if (![board isKindOfClass:[UIView class]]) return @[];
    UIView *target = (UIView *)board;
    UIWindow *window = target.window;
    if (!window) return @[];

    NSMutableArray *allControllers = [NSMutableArray array];
    CH44CollectViewControllers(window.rootViewController, allControllers);
    NSMutableArray *owners = [NSMutableArray array];
    UIView *ancestor = target;
    while (ancestor) {
        for (UIViewController *vc in allControllers) {
            @try {
                if (!vc.isViewLoaded || vc.view != ancestor) continue;
                if (![owners containsObject:vc]) [owners addObject:vc];
                UIViewController *parent = vc.parentViewController;
                NSUInteger parentHops = 0;
                while (parent && parentHops++ < 32) {
                    if (![owners containsObject:parent]) [owners addObject:parent];
                    parent = parent.parentViewController;
                }
            } @catch (id e) {
                // Ignore controllers whose view is not currently loadable.
            }
        }
        ancestor = ancestor.superview;
    }
    return [owners copy];
}

static NSArray *CH44ResponderObjects(id start) {
    NSMutableArray *objects = [NSMutableArray array];
    id current = start;
    NSUInteger hops = 0;
    while (current && hops++ < 128) {
        BOOL seen = NO;
        for (id prior in objects) { if (prior == current) { seen = YES; break; } }
        if (seen) break;
        [objects addObject:current];
        @try {
            if (![current respondsToSelector:@selector(nextResponder)]) break;
            current = [current nextResponder];
        } @catch (id e) {
            break;
        }
    }
    return objects;
}

static BOOL CH44IsOnlineContextObject(id object, Protocol *liveProto,
                                      Class liveCls, Class dailyCls, Class legacyCls) {
    if (!object) return NO;
    @try {
        return ((liveProto && [object conformsToProtocol:liveProto]) ||
                CH44IsKind(object, liveCls) || CH44IsKind(object, dailyCls) ||
                CH44IsKind(object, legacyCls));
    } @catch (id e) { return NO; }
}

// Extra diagnostics for SwiftUI-hosted screens (e.g. PlayBot bot board):
// dump the hosting controller's ivars, filtered method names from the VC
// and board-holder classes, and the holder class name. Console-free:
// the user screenshots the panel status line.
// One-line summary of a representative on-screen object: class, its
// accessibility label/identifier (SwiftChessBoard squares/pieces may carry
// square/piece identity there), image description for piece views, and
// its exact-class ivars (name:type, truncated).
static NSString *CH44ObjectDiagSummary(id obj, int maxIvars) {
    if (!obj) return @"-";
    NSMutableArray *parts = [NSMutableArray arrayWithObject:NSStringFromClass([obj class])];
    @try {
        if ([obj isKindOfClass:[UIView class]]) {
            UIView *v = (UIView *)obj;
            if (v.accessibilityLabel.length) {
                [parts addObject:[NSString stringWithFormat:@"acc:%@", [v.accessibilityLabel substringToIndex:MIN((NSUInteger)28, v.accessibilityLabel.length)]]];
            }
            if (v.accessibilityIdentifier.length) {
                [parts addObject:[NSString stringWithFormat:@"aid:%@", [v.accessibilityIdentifier substringToIndex:MIN((NSUInteger)28, v.accessibilityIdentifier.length)]]];
            }
            if ([obj respondsToSelector:NSSelectorFromString(@"image")]) {
                id img = CH44ObjectCall(obj, NSSelectorFromString(@"image"));
                if (img) {
                    NSString *d = [img description];
                    [parts addObject:[NSString stringWithFormat:@"img:%@", [d substringToIndex:MIN((NSUInteger)64, d.length)]]];
                }
            }
        }
    } @catch (id e) {}
    unsigned int cnt = 0;
    Ivar *ivs = class_copyIvarList([obj class], &cnt);
    for (unsigned int i = 0; i < cnt && i < (unsigned int)maxIvars; i++) {
        const char *nm = ivar_getName(ivs[i]);
        const char *ty = ivar_getTypeEncoding(ivs[i]);
        NSString *e2 = [NSString stringWithFormat:@"%s:%s", nm ? nm : "?", ty ? ty : "?"];
        if (e2.length > 40) e2 = [e2 substringToIndex:40];
        [parts addObject:e2];
    }
    free(ivs);
    return [parts componentsJoinedByString:@" "];
}

// --- v10 layout probe (decompiled 4.10.44 headers) ------------------------
// ChessBoard.currentGameState (ChessBoardGameState: perspective, position,
// specialPieces, legalMoves, ...) is the real FEN source: Position carries
// pieces/activeColor/castlingRights/halfmoveClock/fullmoveNumber/enPassant.
// Swift struct/array layouts cannot be read through ObjC accessors, so this
// probe dumps ivar OFFSETS + raw bytes for offline decoding. Read-only and
// bounds-checked against class_getInstanceSize; protocol-existential ivars
// (gameController) are dumped as raw bytes only, never dereferenced.
static Ivar CH44FindIvar(Class cls, const char *name) {
    static NSMutableDictionary *cache = nil;
    if (!cache) cache = [NSMutableDictionary dictionary];
    NSString *key = [NSString stringWithFormat:@"%p/%s", (void *)cls, name];
    id hit = cache[key];
    if (hit) return [hit isKindOfClass:[NSNull class]] ? NULL : (Ivar)[hit pointerValue];
    Ivar found = NULL;
    Class cur = cls;
    while (cur && cur != [NSObject class] && !found) {
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList(cur, &cnt);
        for (unsigned int i = 0; i < cnt; i++) {
            const char *nm = ivar_getName(ivs[i]);
            if (nm && strcmp(nm, name) == 0) { found = ivs[i]; break; }
        }
        free(ivs);
        cur = class_getSuperclass(cur);
    }
    cache[key] = found ? [NSValue valueWithPointer:found] : [NSNull null];
    return found;
}

static NSString *CH44HexAt(id obj, ptrdiff_t off, NSUInteger len) {
    if (!obj || off < 0) return @"-";
    NSUInteger sz = class_getInstanceSize([obj class]);
    if ((NSUInteger)off >= sz) return @"-";
    if (len > sz - (NSUInteger)off) len = sz - (NSUInteger)off;
    const uint8_t *p = (const uint8_t *)(__bridge void *)obj + off;
    NSMutableString *s = [NSMutableString stringWithCapacity:len * 3];
    for (NSUInteger i = 0; i < len; i++) {
        if (i) [s appendString:@" "];
        [s appendFormat:@"%02x", p[i]];
    }
    return s;
}

static NSString *CH44ProbeBoardState(NSArray *all, id vmObj) {
    NSMutableArray *parts = [NSMutableArray array];
    id cb = nil;
    for (id v in all) {
        if (![v isKindOfClass:[UIView class]]) continue;
        NSString *n = NSStringFromClass([v class]);
        if ([n hasSuffix:@".ChessBoard"]) { cb = v; break; }
    }
    if (!cb) {
        for (id v in all) {
            if ([v isKindOfClass:[UIView class]] && CH44FindIvar([v class], "currentGameState")) { cb = v; break; }
        }
    }
    if (cb) {
        [parts addObject:[NSString stringWithFormat:@"cb:%@", NSStringFromClass([cb class])]];
        Ivar cgs = CH44FindIvar([cb class], "currentGameState");
        if (cgs) {
            ptrdiff_t off = ivar_getOffset(cgs);
            [parts addObject:[NSString stringWithFormat:@"cgsOff=%ld cgs128=%@", (long)off, CH44HexAt(cb, off, 128)]];
        } else {
            [parts addObject:@"cgsOff=-"];
        }
        Ivar fl = CH44FindIvar([cb class], "isFlipped");
        if (fl) [parts addObject:[NSString stringWithFormat:@"flipOff=%ld flip=%@", (long)ivar_getOffset(fl), CH44HexAt(cb, ivar_getOffset(fl), 1)]];
        Ivar lm = CH44FindIvar([cb class], "lastMoveMade");
        if (lm) [parts addObject:[NSString stringWithFormat:@"lmOff=%ld lm32=%@", (long)ivar_getOffset(lm), CH44HexAt(cb, ivar_getOffset(lm), 32)]];
    } else {
        [parts addObject:@"cb:-"];
    }
    if (vmObj) {
        [parts addObject:[NSString stringWithFormat:@"vm:%@", NSStringFromClass([vmObj class])]];
        for (NSString *cand in @[@"gameController", @"$__lazy_storage_$_gameController", @"_gameController"]) {
            Ivar iv = CH44FindIvar([vmObj class], [cand UTF8String]);
            if (iv) {
                ptrdiff_t off = ivar_getOffset(iv);
                [parts addObject:[NSString stringWithFormat:@"gcOff=%ld gc32=%@", (long)off, CH44HexAt(vmObj, off, 32)]];
                break;
            }
        }
        Ivar cg = CH44FindIvar([vmObj class], "currentGameData");
        if (cg) [parts addObject:[NSString stringWithFormat:@"cgdOff=%ld cgd64=%@", (long)ivar_getOffset(cg), CH44HexAt(vmObj, ivar_getOffset(cg), 64)]];
        Ivar ch = CH44FindIvar([vmObj class], "chessboard");
        if (ch) [parts addObject:[NSString stringWithFormat:@"chessboardOff=%ld", (long)ivar_getOffset(ch)]];
    }
    NSString *joined = [parts componentsJoinedByString:@" "];
    CH44DiagProbe = joined;
    return joined;
}

static NSString *CH44BuildExtraDiag(NSArray *all, NSArray *vcs) {
    id hostVC = nil;
    for (id vc in vcs) {
        if ([NSStringFromClass([vc class]) localizedCaseInsensitiveContainsString:@"playbot"]) { hostVC = vc; break; }
    }
    if (!hostVC) {
        for (id vc in vcs) {
            if ([NSStringFromClass([vc class]) localizedCaseInsensitiveContainsString:@"hosting"]) { hostVC = vc; break; }
        }
    }
    if (!hostVC && vcs.count) hostVC = vcs.lastObject;

    UIView *container = nil;
    for (id v in all) {
        if (![v isKindOfClass:[UIView class]]) continue;
        NSString *n = NSStringFromClass([v class]);
        if ([n containsString:@"SquareView"] || [n localizedCaseInsensitiveContainsString:@"board"]) {
            UIView *c = (UIView *)v;
            UIView *best = nil;
            while (c && ![c isKindOfClass:[UIWindow class]]) {
                NSString *low = [NSStringFromClass([c class]) lowercaseString];
                BOOL boardy = [low containsString:@"board"];
                BOOL part = [low containsString:@"square"] || [low containsString:@"piece"] ||
                            [low containsString:@"destination"] || [low containsString:@"overlay"] ||
                            [low containsString:@"coordinates"] || [low containsString:@"drag"];
                if (boardy && !part) best = c;
                c = c.superview;
            }
            if (!best) {
                UIView *c2 = (UIView *)v;
                while (c2.superview && ![c2.superview isKindOfClass:[UIWindow class]]) c2 = c2.superview;
                best = c2;
            }
            container = best;
            break;
        }
    }

    NSMutableArray *parts = [NSMutableArray array];
    if (hostVC) {
        [parts addObject:[NSString stringWithFormat:@"%@ ivars:", NSStringFromClass([hostVC class])]];
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList([hostVC class], &cnt);
        int shown = 0;
        for (unsigned int i = 0; i < cnt && shown < 12; i++) {
            const char *nm = ivar_getName(ivs[i]);
            const char *ty = ivar_getTypeEncoding(ivs[i]);
            NSString *entry = [NSString stringWithFormat:@"%s:%s", nm ? nm : "?", ty ? ty : "?"];
            if (entry.length > 40) entry = [entry substringToIndex:40];
            [parts addObject:entry];
            shown++;
        }
        free(ivs);
    }

    // The Swift view-model behind the hosting controller: its class, its
    // ivars (exact class first), and — if resolution already succeeded —
    // how it was reached. This is the linkage v7 bridges.
    id vmObj = hostVC ? CH44FindViewModel(hostVC) : nil;
    if (vmObj) {
        [parts addObject:[NSString stringWithFormat:@"vm:%@", NSStringFromClass([vmObj class])]];
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList([vmObj class], &cnt);
        int shown = 0;
        for (unsigned int i = 0; i < cnt && shown < 16; i++) {
            const char *nm = ivar_getName(ivs[i]);
            const char *ty = ivar_getTypeEncoding(ivs[i]);
            NSString *entry = [NSString stringWithFormat:@"%s:%s", nm ? nm : "?", ty ? ty : "?"];
            if (entry.length > 44) entry = [entry substringToIndex:44];
            [parts addObject:entry];
            shown++;
        }
        free(ivs);
    }
    if (CH44DiagGameVia) {
        [parts addObject:[NSString stringWithFormat:@"via:%@", CH44DiagGameVia]];
    }
    {
        NSString *probe = CH44ProbeBoardState(all, vmObj);
        if (probe.length) [parts addObject:[NSString stringWithFormat:@"probe:%@", probe]];
    }

    // Representative on-screen objects: a square, a piece, the SwiftUI
    // hosting view — where the bot board's game/coordinator actually lives.
    {
        id repSq = nil, repPc = nil, repHv = nil;
        for (id v in all) {
            NSString *nm = NSStringFromClass([v class]);
            if (!repSq && [nm containsString:@"SquareView"]) repSq = v;
            if (!repPc && [nm containsString:@"PieceView"]) repPc = v;
            if (!repHv && [nm containsString:@"HostingView"]) repHv = v;
            if (repSq && repPc && repHv) break;
        }
        if (repSq) [parts addObject:[NSString stringWithFormat:@"sq:%@", CH44ObjectDiagSummary(repSq, 10)]];
        if (repPc) [parts addObject:[NSString stringWithFormat:@"pc:%@", CH44ObjectDiagSummary(repPc, 10)]];
        if (repHv) [parts addObject:[NSString stringWithFormat:@"hv:%@", CH44ObjectDiagSummary(repHv, 8)]];
    }

    NSMutableArray *classes = [NSMutableArray array];
    if (vmObj) [classes addObject:[vmObj class]];
    if (hostVC) [classes addObject:[hostVC class]];
    if (container) [classes addObject:[container class]];
    NSArray *keywords = @[@"game", @"fen", @"uci", @"lan", @"legal", @"move", @"apply", @"play",
                          @"perform", @"position", @"board", @"square", @"select", @"piece", @"state"];
    NSMutableArray *methods = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    // Exact-class methods of EVERY class first (superclass noise such as
    // didMoveToParentViewController: used to fill the cap before the board
    // holder was even reached); superclass levels only afterwards.
    for (int phase = 0; phase < 2; phase++) {
        for (Class c in classes) {
            Class cur = (phase == 0) ? c : class_getSuperclass(c);
            if (!cur || cur == [NSObject class]) continue;
            unsigned int mc = 0;
            Method *ms = class_copyMethodList(cur, &mc);
            for (unsigned int i = 0; i < mc && (int)methods.count < 10; i++) {
                NSString *mn = NSStringFromSelector(method_getName(ms[i]));
                NSString *low = [mn lowercaseString];
                BOOL hit = NO;
                for (NSString *kw in keywords) if ([low containsString:kw]) { hit = YES; break; }
                if (hit && ![seen containsObject:mn]) {
                    [seen addObject:mn];
                    [methods addObject:mn];
                }
            }
            free(ms);
        }
    }
    if (methods.count) {
        [parts addObject:[NSString stringWithFormat:@"methods: %@", [methods componentsJoinedByString:@","]]];
    }
    if (container) {
        [parts addObject:[NSString stringWithFormat:@"holder: %@", NSStringFromClass([container class])]];
    }
    // Board superview chain, interactive-layer methods, reconstruction probe.
    {
        id repSq2 = nil, repDrag = nil;
        for (id v in all) {
            NSString *nm = NSStringFromClass([v class]);
            if (!repSq2 && [nm containsString:@"SquareView"]) repSq2 = v;
            if (!repDrag && [nm containsString:@"DragOrMove"]) repDrag = v;
            if (repSq2 && repDrag) break;
        }
        if (repSq2) {
            NSMutableArray *chain = [NSMutableArray array];
            UIView *c = (UIView *)repSq2;
            int d = 0;
            while (c && d < 8) {
                NSString *cn = NSStringFromClass([c class]);
                NSRange dot = [cn rangeOfString:@"." options:NSBackwardsSearch];
                if (dot.location != NSNotFound) cn = [cn substringFromIndex:dot.location + 1];
                if (cn.length > 26) cn = [cn substringToIndex:26];
                [chain addObject:cn];
                c = c.superview;
                d++;
            }
            [parts addObject:[NSString stringWithFormat:@"chain:%@", [chain componentsJoinedByString:@"/"]]];
        }
        NSMutableArray *bm = [NSMutableArray array];
        NSMutableSet *bseen = [NSMutableSet set];
        NSMutableArray *bclasses = [NSMutableArray array];
        if (repSq2) [bclasses addObject:[repSq2 class]];
        if (repDrag) [bclasses addObject:[repDrag class]];
        NSArray *bkw = @[@"tap", @"handle", @"select", @"drag", @"touch", @"press", @"move", @"began", @"ended"];
        for (Class bc in bclasses) {
            unsigned int mc = 0;
            Method *ms = class_copyMethodList(bc, &mc);
            for (unsigned int i = 0; i < mc && (int)bm.count < 12; i++) {
                NSString *mn = NSStringFromSelector(method_getName(ms[i]));
                NSString *low = [mn lowercaseString];
                BOOL hit = NO;
                for (NSString *kw in bkw) if ([low containsString:kw]) { hit = YES; break; }
                if (hit && ![bseen containsObject:mn]) {
                    [bseen addObject:mn];
                    [bm addObject:mn];
                }
            }
            free(ms);
        }
        if (bm.count) [parts addObject:[NSString stringWithFormat:@"bmeth:%@", [bm componentsJoinedByString:@","]]];
        CH44ReconstructedModel *rm = [CH44ReconstructedModel sharedModel];
        NSMutableArray *sqViews = [NSMutableArray array];
        for (id v in all) {
            if ([NSStringFromClass([v class]) containsString:@"SquareView"]) [sqViews addObject:v];
        }
        [rm updateWithSquareViews:sqViews];
        NSString *rfen = [rm currentFEN];
        if (rfen) {
            NSString *bf = [[rfen componentsSeparatedByString:@" "] firstObject];
            [parts addObject:[NSString stringWithFormat:@"recon:OK %@", bf]];
        } else {
            NSMutableArray *labs = [NSMutableArray array];
            for (id v in sqViews) {
                if ([[(UIView *)v accessibilityLabel] length]) [labs addObject:[(UIView *)v accessibilityLabel]];
                if (labs.count >= 6) break;
            }
            [parts addObject:[NSString stringWithFormat:@"recon:FAIL %@", [labs componentsJoinedByString:@"|"]]];
        }
    }
    return parts.count ? [parts componentsJoinedByString:@" "] : @"-";
}

static id CH44FindBoardView(void) {
    Class boardCls = NSClassFromString(@"CHBoardView");
    Class gameVCCls = NSClassFromString(@"CHGameViewController");
    CH44DiagWindows = CH44DiagViews = CH44DiagExact = 0;
    CH44DiagBoardNamed = CH44DiagGameChains = CH44DiagGameVCs = 0;
    CH44DiagBoardClasses = nil;
    CH44DiagVCClasses = nil;
    if (!CH44IvarScanned) CH44IvarScanned = [NSMutableSet set];
    [CH44IvarScanned removeAllObjects];
    if (!CH44DeepScanned) CH44DeepScanned = [NSMutableSet set];
    [CH44DeepScanned removeAllObjects];
    CH44DiagGameVia = nil;

    // All windows: app list + every scene's windows + delegate window.
    // (LiveContainer multitask hosting may not surface guest windows in
    // UIApplication.windows alone.)
    NSMutableArray *allWindows = [NSMutableArray array];
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (![allWindows containsObject:w]) [allWindows addObject:w];
    }
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (![allWindows containsObject:w]) [allWindows addObject:w];
        }
    }
    id delegateWindow = CH44ObjectCall(UIApplication.sharedApplication.delegate, NSSelectorFromString(@"window"));
    if ([delegateWindow isKindOfClass:[UIWindow class]] && ![allWindows containsObject:delegateWindow]) {
        [allWindows addObject:delegateWindow];
    }

    NSMutableArray *all = [NSMutableArray array];
    NSMutableArray *vcs = [NSMutableArray array];
    for (UIWindow *w in allWindows) {
        if (w.windowLevel >= UIWindowLevelAlert) continue; // our overlay + alerts
        CH44DiagWindows++;
        CH44CollectViews(w, all);
        CH44CollectViewControllers(w.rootViewController, vcs);
    }
    CH44DiagViews = (int)all.count;
    {
        NSMutableDictionary *boardCounts = [NSMutableDictionary dictionary];
        for (id v in all) {
            NSString *nm = NSStringFromClass([v class]);
            if ([nm localizedCaseInsensitiveContainsString:@"board"]) {
                boardCounts[nm] = @([boardCounts[nm] intValue] + 1);
            }
        }
        CH44DiagBoardClasses = CH44TopClassNames(boardCounts, 6);
        NSMutableDictionary *vcCounts = [NSMutableDictionary dictionary];
        for (id vc in vcs) {
            NSString *nm = NSStringFromClass([vc class]);
            NSString *low = [nm lowercaseString];
            if ([low containsString:@"game"] || [low containsString:@"coach"] ||
                [low containsString:@"lesson"] || [low containsString:@"board"] ||
                [low containsString:@"play"]) {
                vcCounts[nm] = @([vcCounts[nm] intValue] + 1);
            }
        }
        CH44DiagVCClasses = CH44TopClassNames(vcCounts, 6);
    }
    {
        static NSTimeInterval sDiagBuiltAt = 0.0;
        NSTimeInterval nowD = CACurrentMediaTime();
        if (nowD - sDiagBuiltAt > 3.0) { // full diag (method lists, probe hex) is far too costly to rebuild every poll
            CH44DiagExtra = CH44BuildExtraDiag(all, vcs);
            sDiagBuiltAt = nowD;
        }
    }
    {
        NSMutableArray *sqViews = [NSMutableArray array];
        for (id v in all) {
            if ([NSStringFromClass([v class]) containsString:@"SquareView"]) [sqViews addObject:v];
        }
        CH44DiagSquareViews = [sqViews copy];
    }

    id exact = nil;
    id boardNamedNoGame = nil;
    for (id v in all) {
        if (boardCls && [v isKindOfClass:boardCls]) {
            CH44DiagExact++;
            if (!exact) exact = v;
        }
    }
    if (exact && CH44GameInResponderChain(exact)) return exact;

    // View-controller route: CHGameViewController (and subclasses such as
    // coach screens) vend the board via chessBoard/currentGameView/etc.
    SEL boardSels[] = {
        NSSelectorFromString(@"chessBoard"),
        NSSelectorFromString(@"currentGameView"),
        NSSelectorFromString(@"boardHolderView"),
        NSSelectorFromString(@"landscapeView"),
        NSSelectorFromString(@"portraitView"),
    };
    for (id vc in vcs) {
        if (gameVCCls && [vc isKindOfClass:gameVCCls]) CH44DiagGameVCs++;
        for (int i = 0; i < 5; i++) {
            id holder = CH44ObjectCall(vc, boardSels[i]);
            if (![holder isKindOfClass:[UIView class]]) continue;
            NSMutableArray *sub = [NSMutableArray array];
            CH44CollectViews((UIView *)holder, sub);
            for (id v in sub) {
                NSString *nm = NSStringFromClass([v class]);
                if ((boardCls && [v isKindOfClass:boardCls]) ||
                    [nm localizedCaseInsensitiveContainsString:@"board"]) {
                    if (CH44GameInResponderChain(v)) return v;
                    if (!boardNamedNoGame) boardNamedNoGame = v;
                }
            }
            if (CH44GameInResponderChain(holder)) return holder;
        }
    }

    // SwiftUI-era route: a hosting controller's view-model (or a bot/coach
    // VC generally) may hold the game two hops from the VC itself, with no
    // board view in the responder chain vending it. Resolve per-VC and
    // report the VC's root view as the board surface.
    for (id vc in vcs) {
        if (CH44ResolveGameDepth2(vc)) {
            CH44DiagGameChains++;
            UIView *rootView = [vc isKindOfClass:[UIViewController class]] ? ((UIViewController *)vc).view : nil;
            return rootView ?: boardNamedNoGame ?: vc;
        }
    }

    // Representative-object route: deep-scan the actual on-screen board
    // objects (first square/piece, each VC's view-model/view) — SwiftUI bot
    // boards keep the game in the representable/coordinator layer hanging
    // off these views, not in a classic board view controller.
    {
        id repSquare = nil, repPiece = nil;
        for (id v in all) {
            NSString *nm = NSStringFromClass([v class]);
            if (!repSquare && [nm containsString:@"SquareView"]) repSquare = v;
            if (!repPiece && [nm containsString:@"PieceView"]) repPiece = v;
            if (repSquare && repPiece) break;
        }
        NSMutableArray *reps = [NSMutableArray array];
        if (repSquare) [reps addObject:repSquare];
        if (repPiece) [reps addObject:repPiece];
        for (id vc2 in vcs) {
            id vm2 = CH44FindViewModel(vc2);
            if (vm2) [reps addObject:vm2];
            if ([vc2 isKindOfClass:[UIViewController class]] && ((UIViewController *)vc2).view) {
                [reps addObject:((UIViewController *)vc2).view];
            }
        }
        for (id rep in reps) {
            if (CH44ResolveGameDepth2(rep)) {
                CH44DiagGameChains++;
                if ([rep isKindOfClass:[UIView class]]) return rep;
                return boardNamedNoGame ?: repSquare ?: rep;
            }
        }
    }

    for (id v in all) {
        UIView *view = (UIView *)v;
        if (view.hidden) continue;
        NSString *name = NSStringFromClass([v class]);
        if ([name localizedCaseInsensitiveContainsString:@"board"]) {
            CH44DiagBoardNamed++;
            if (!boardNamedNoGame) boardNamedNoGame = v;
            if (CH44GameInResponderChain(v)) return v;
        }
    }
    id firstChain = nil;
    for (id v in all) {
        UIView *view = (UIView *)v;
        if (view.hidden) continue;
        if (CH44GameInResponderChain(v)) {
            CH44DiagGameChains++;
            if (!firstChain) firstChain = v;
        }
    }
    if (firstChain) return firstChain;
    return boardNamedNoGame ?: exact; // diag fallback: board seen but no game
}

static SFGameContext CH44ContextForBoard(id board, NSString **detailOut) {
    Protocol *liveProto = NSProtocolFromString(@"CHLiveChessClientDelegate");
    Class liveCls = NSClassFromString(@"CHLiveGameViewController");
    Class dailyCls = NSClassFromString(@"CHDailyGameViewController");
    Class legacyCls = NSClassFromString(@"CHLegacyRCNGameViewController");
    Class analysisCls = NSClassFromString(@"CHAnalysisBoardViewController");
    Class passPlayCls = NSClassFromString(@"CHPassPlayGameViewController");
    Class analyzableCls = NSClassFromString(@"CHComputerAnalyzableGameViewController");
    Class gameVCCls = NSClassFromString(@"CHGameViewController");

    // Build one identity-deduplicated candidate list: board responder chain
    // plus the actual owning view-controller chain. Online classification is
    // always evaluated first so a live controller cannot be mistaken for its
    // CHComputerAnalyzableGameViewController superclass (which is also used
    // by offline computer games).
    NSMutableArray *candidates = [NSMutableArray array];
    for (id object in CH44ResponderObjects(board)) [candidates addObject:object];
    NSArray *owners = CH44OwningViewControllerChainForBoard(board);
    for (id owner in owners) {
        BOOL seen = NO;
        for (id prior in candidates) { if (prior == owner) { seen = YES; break; } }
        if (!seen) [candidates addObject:owner];
    }

    NSMutableArray *ownerNames = [NSMutableArray array];
    for (id owner in owners) {
        NSString *name = NSStringFromClass([owner class]);
        if (name.length && ![ownerNames containsObject:name]) [ownerNames addObject:name];
    }
    CH44DiagContextOwner = ownerNames.count ? [ownerNames componentsJoinedByString:@" > "] : @"not-found";

    // Pass 1: online/live/daily always wins, regardless of a generic or
    // offline-looking superclass elsewhere in the hierarchy.
    for (id object in candidates) {
        if (CH44IsOnlineContextObject(object, liveProto, liveCls, dailyCls, legacyCls)) {
            NSString *name = NSStringFromClass([object class]) ?: @"live controller";
            if (detailOut) *detailOut = [NSString stringWithFormat:
                @"Online live/daily context detected (%@). Engine is disabled in this build.", name];
            return SFGameContextOnlineLiveOrDaily;
        }
    }

    // Pass 2: positively identified offline screens only.
    BOOL sawGenericGameVC = NO;
    for (id object in candidates) {
        if (CH44IsKind(object, analysisCls)) {
            if (detailOut) *detailOut = @"Analysis board (offline).";
            return SFGameContextAnalysisBoard;
        }
        if (CH44IsKind(object, passPlayCls)) {
            if (detailOut) *detailOut = @"Pass & Play (offline).";
            return SFGameContextPassAndPlay;
        }
        if (CH44IsKind(object, analyzableCls)) {
            if (detailOut) *detailOut = @"Computer-analyzable screen; no live controller found.";
            return SFGameContextVsComputerOffline;
        }
        NSString *className = NSStringFromClass([object class]);
        NSString *lowerName = [className lowercaseString];
        if ([lowerName containsString:@"playbot"]) {
            if (detailOut) *detailOut = @"Bot game (offline).";
            return SFGameContextVsComputerOffline;
        }
        if ([lowerName containsString:@"coach"] || [lowerName containsString:@"lesson"]) {
            if (detailOut) *detailOut = @"Coach/lesson game (offline).";
            return SFGameContextVsComputerOffline;
        }
        if (CH44IsKind(object, gameVCCls)) sawGenericGameVC = YES;
    }
    if (sawGenericGameVC) {
        if (detailOut) *detailOut = @"Game screen (offline; owner and responder live scans passed).";
        return SFGameContextVsComputerOffline;
    }

    if (detailOut) *detailOut = [NSString stringWithFormat:
        @"Unknown context — no recognized game controller. Owner: %@. Engine not started.",
        CH44DiagContextOwner ?: @"not-found"];
    return SFGameContextUnknown;
}

static void CH44SetAllowUser(id board, BOOL whiteAllowed, BOOL blackAllowed) {
    if (!board) return;
    SEL ws = NSSelectorFromString(@"setAllowUserToMakeWhiteMoves:");
    if ([board respondsToSelector:ws]) ((void (*)(id, SEL, BOOL))objc_msgSend)(board, ws, whiteAllowed);
    SEL bs = NSSelectorFromString(@"setAllowUserToMakeBlackMoves:");
    if ([board respondsToSelector:bs]) ((void (*)(id, SEL, BOOL))objc_msgSend)(board, bs, blackAllowed);
}

// ---------------------------------------------------------------------------
// Overlay: transparent root view that lets touches fall through to the app.
// ---------------------------------------------------------------------------

@interface CH44OverlayView : UIView
@end

@implementation CH44OverlayView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

// Passthrough window: the overlay root view already returns nil for empty
// areas, but UIWindow's own hitTest then returns the window itself, which
// swallows every touch meant for the app underneath. Returning nil here
// when the hit is the window (or its root view) lets touches fall through
// to the app window; only the button/panel still receive touches.
@interface CH44PassthroughWindow : UIWindow
@end

@implementation CH44PassthroughWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) return nil;
    return hit;
}
@end

// ---------------------------------------------------------------------------
// Liquid-glass styling helpers + glass segmented control (custom-built so
// the selection pill can slide with a spring, Apple-style).
// ---------------------------------------------------------------------------

static UIView *CH44SheenView(CGRect frame) {
    UIView *v = [[UIView alloc] initWithFrame:frame];
    v.userInteractionEnabled = NO;
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    CAGradientLayer *g = [CAGradientLayer layer];
    g.frame = v.bounds; // iOS layers don't autoresize; our surfaces never resize
    g.colors = @[(__bridge id)[[UIColor whiteColor] colorWithAlphaComponent:0.22].CGColor,
                 (__bridge id)[UIColor clearColor].CGColor,
                 (__bridge id)[[UIColor blackColor] colorWithAlphaComponent:0.05].CGColor];
    g.locations = @[@0.0, @0.45, @1.0];
    g.startPoint = CGPointMake(0, 0);
    g.endPoint = CGPointMake(1, 1);
    [v.layer addSublayer:g];
    return v;
}

static void CH44StyleGlassShadow(UIView *view) {
    view.layer.shadowColor = [UIColor blackColor].CGColor;
    view.layer.shadowOpacity = 0.20;
    view.layer.shadowRadius = 22;
    view.layer.shadowOffset = CGSizeMake(0, 10);
}

static UIView *CH44Divider(UIView *parent, CGFloat y, CGFloat width) {
    UIView *d = [[UIView alloc] initWithFrame:CGRectMake(16, y, width - 32, 0.5)];
    d.backgroundColor = [[UIColor separatorColor] colorWithAlphaComponent:0.55];
    d.userInteractionEnabled = NO;
    [parent addSubview:d];
    return d;
}

@interface CH44GlassSegmentedControl : UIView
@property (nonatomic, assign) NSInteger selectedIndex;
@property (nonatomic, copy) void (^onSelect)(NSInteger index);
- (instancetype)initWithTitles:(NSArray<NSString *> *)titles;
- (void)setSelectedIndex:(NSInteger)index animated:(BOOL)animated notify:(BOOL)notify;
@end

@implementation CH44GlassSegmentedControl {
    UIView *_pill;
    NSMutableArray<UIButton *> *_buttons;
    NSArray<NSString *> *_titles;
}

- (instancetype)initWithTitles:(NSArray<NSString *> *)titles {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _titles = [titles copy];
        self.backgroundColor = [UIColor clearColor];
        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
        blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:blur];
        UIView *wash = [[UIView alloc] initWithFrame:CGRectZero];
        wash.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        wash.backgroundColor = [[UIColor systemGrayColor] colorWithAlphaComponent:0.14];
        wash.userInteractionEnabled = NO;
        [self addSubview:wash];
        _pill = [[UIView alloc] initWithFrame:CGRectZero];
        _pill.backgroundColor = [UIColor systemBackgroundColor];
        _pill.layer.shadowColor = [UIColor blackColor].CGColor;
        _pill.layer.shadowOpacity = 0.12;
        _pill.layer.shadowRadius = 4;
        _pill.layer.shadowOffset = CGSizeMake(0, 2);
        _pill.userInteractionEnabled = NO;
        [self addSubview:_pill];
        _buttons = [NSMutableArray array];
        for (NSString *t in _titles) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
            [b setTitle:t forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
            [b setTitleColor:[UIColor secondaryLabelColor] forState:UIControlStateNormal];
            [b addTarget:self action:@selector(buttonTapped:) forControlEvents:UIControlEventTouchUpInside];
            [self addSubview:b];
            [_buttons addObject:b];
        }
        _selectedIndex = 0;
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = self.bounds.size.height / 2.0;
    self.clipsToBounds = YES;
    CGFloat inset = 4;
    CGFloat availW = self.bounds.size.width - inset * 2;
    CGFloat availH = self.bounds.size.height - inset * 2;
    CGFloat segW = _buttons.count ? availW / (CGFloat)_buttons.count : 0;
    for (NSUInteger i = 0; i < _buttons.count; i++) {
        _buttons[i].frame = CGRectMake(inset + (CGFloat)i * segW, inset, segW, availH);
        [_buttons[i] setTitleColor:(i == (NSUInteger)_selectedIndex) ? [UIColor labelColor]
                                                                  : [UIColor secondaryLabelColor]
                                                forState:UIControlStateNormal];
    }
    _pill.frame = CGRectMake(inset + (CGFloat)_selectedIndex * segW, inset, segW, availH);
    _pill.layer.cornerRadius = availH / 2.0;
}

- (void)setSelectedIndex:(NSInteger)index animated:(BOOL)animated notify:(BOOL)notify {
    _selectedIndex = index;
    CGFloat inset = 4;
    CGFloat segW = _buttons.count ? (self.bounds.size.width - inset * 2) / (CGFloat)_buttons.count : 0;
    CGRect target = CGRectMake(inset + (CGFloat)index * segW, inset, segW, self.bounds.size.height - inset * 2);
    if (animated) {
        [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0.7
                            options:UIViewAnimationOptionAllowUserInteraction animations:^{
            self->_pill.frame = target;
            for (NSUInteger i = 0; i < self->_buttons.count; i++) {
                [self->_buttons[i] setTitleColor:(i == (NSUInteger)index) ? [UIColor labelColor]
                                                                        : [UIColor secondaryLabelColor]
                                        forState:UIControlStateNormal];
            }
        } completion:nil];
    } else {
        _pill.frame = target;
        [self layoutSubviews];
    }
    if (notify && self.onSelect) self.onSelect(index);
}

- (void)buttonTapped:(UIButton *)sender {
    NSInteger idx = (NSInteger)[_buttons indexOfObject:sender];
    if (idx == NSNotFound) return;
    [self setSelectedIndex:idx animated:YES notify:YES];
}

@end

// ---------------------------------------------------------------------------
// Hint presentation: unicode piece glyph, on-board best-move arrow.
// ---------------------------------------------------------------------------

static NSString *CH44HintPieceSymbol(char p) {
    switch (p) {
        case 'P': return @"♙"; case 'N': return @"♘"; case 'B': return @"♗";
        case 'R': return @"♖"; case 'Q': return @"♕"; case 'K': return @"♔";
        case 'p': return @"♟"; case 'n': return @"♞"; case 'b': return @"♝";
        case 'r': return @"♜"; case 'q': return @"♛"; case 'k': return @"♚";
        default: return @"●";
    }
}

static CGPoint CH44BoundsCenter(UIView *v) {
    return v ? CGPointMake(v.bounds.size.width / 2.0, v.bounds.size.height / 2.0) : CGPointZero;
}

// Best-move arrow drawn in the overlay window (above the game board):
// shaft with arrowhead from source square centre to destination square
// centre, plus rings on both squares. Aggressive moves (capture / check /
// promotion) render orange-red; quiet moves green. Touch-through: user
// interaction disabled and the overlay root's hitTest already passes
// empty areas through, so the board remains fully playable.
@interface CH44ArrowView : UIView
@property (nonatomic, strong) CAShapeLayer *arrowLayer;
@property (nonatomic, strong) CAShapeLayer *ring1Layer;
@property (nonatomic, strong) CAShapeLayer *ring2Layer;
@property (nonatomic, strong) NSMutableArray<CAShapeLayer *> *threatLayers;
- (void)setFromPoint:(CGPoint)p1 toPoint:(CGPoint)p2 aggressive:(BOOL)aggr;
- (void)setFromPoint:(CGPoint)p1 toPoint:(CGPoint)p2 knight:(BOOL)knight aggressive:(BOOL)aggr;
- (void)setThreatPoints:(NSArray<NSValue *> *)points mateThreat:(BOOL)mate;
- (void)setThreatArrows:(NSArray<NSArray<NSValue *> *> *)arrows mateThreat:(BOOL)mate;
- (void)clearThreats;
- (void)clearArrow;
@end

@implementation CH44ArrowView

- (instancetype)initWithFrame:(CGRect)frame {
    if (self = [super initWithFrame:frame]) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        _arrowLayer = [CAShapeLayer layer];
        _ring1Layer = [CAShapeLayer layer];
        _ring2Layer = [CAShapeLayer layer];
        for (CAShapeLayer *l in @[_arrowLayer, _ring1Layer, _ring2Layer]) {
            l.fillColor = [UIColor clearColor].CGColor;
            [self.layer addSublayer:l];
        }
        _threatLayers = [NSMutableArray array];
        for (int i = 0; i < 28; i++) {
            CAShapeLayer *l = [CAShapeLayer layer];
            [_threatLayers addObject:l];
            [self.layer addSublayer:l];
        }
    }
    return self;
}

// Proper arrow polygon: a uniform thick shaft with a triangular head whose
// tip touches p2. (The old v15 path tapered from a point - a kite, not an
// arrow.) Returns a created path the caller must release, or NULL if the
// points coincide.
- (CGPathRef)arrowPathFrom:(CGPoint)p1 to:(CGPoint)p2 shaftHalf:(CGFloat)shaftHalf headLen:(CGFloat)headLen headHalf:(CGFloat)headHalf {
    CGFloat dx = p2.x - p1.x, dy = p2.y - p1.y;
    CGFloat len = hypot(dx, dy);
    if (len < 8) return NULL;
    CGFloat ux = dx / len, uy = dy / len;
    CGFloat px = -uy, py = ux;
    CGPoint a = CGPointMake(p1.x + ux * 14, p1.y + uy * 14);
    CGPoint hb = CGPointMake(p2.x - ux * headLen, p2.y - uy * headLen);
    CGPoint aL = CGPointMake(a.x + px * shaftHalf, a.y + py * shaftHalf);
    CGPoint aR = CGPointMake(a.x - px * shaftHalf, a.y - py * shaftHalf);
    CGPoint bL = CGPointMake(hb.x + px * headHalf, hb.y + py * headHalf);
    CGPoint bR = CGPointMake(hb.x - px * headHalf, hb.y - py * headHalf);
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathMoveToPoint(path, NULL, aL.x, aL.y);
    CGPathAddLineToPoint(path, NULL, bL.x, bL.y);
    CGPathAddLineToPoint(path, NULL, p2.x, p2.y);
    CGPathAddLineToPoint(path, NULL, bR.x, bR.y);
    CGPathAddLineToPoint(path, NULL, aR.x, aR.y);
    CGPathCloseSubpath(path);
    return path;
}

// Polyline block arrow (v19, screenshot style): the shaft is a thick
// stroked polyline (round joins) and the head a filled triangle, both in
// the layer colour — one solid arrow. Knight moves pass three points
// (src, elbow, dst) so the arrow bends like Chess.com's.
- (CGPathRef)arrowPathThroughPoints:(NSArray<NSValue *> *)pts headLen:(CGFloat)headLen headHalf:(CGFloat)headHalf {
    if (pts.count < 2) return NULL;
    CGPoint p2 = [pts.lastObject CGPointValue];
    CGPoint lp = [pts[pts.count - 2] CGPointValue];
    CGFloat hx = p2.x - lp.x, hy = p2.y - lp.y;
    CGFloat hl = hypot(hx, hy);
    if (hl < 8) return NULL;
    CGFloat ux = hx / hl, uy = hy / hl;
    CGFloat px = -uy, py = ux;
    CGPoint hb = CGPointMake(p2.x - ux * headLen, p2.y - uy * headLen);
    NSMutableArray<NSValue *> *line = [pts mutableCopy];
    CGPoint q1 = [line[0] CGPointValue];
    CGPoint q2 = [line[1] CGPointValue];
    CGFloat sdx = q2.x - q1.x, sdy = q2.y - q1.y;
    CGFloat slen = hypot(sdx, sdy);
    if (slen > 16) {
        line[0] = [NSValue valueWithCGPoint:CGPointMake(q1.x + sdx / slen * 12, q1.y + sdy / slen * 12)];
    }
    CGMutablePathRef path = CGPathCreateMutable();
    CGPoint start = [line[0] CGPointValue];
    CGPathMoveToPoint(path, NULL, start.x, start.y);
    for (NSUInteger i = 1; i < line.count; i++) {
        CGPoint p = [line[i] CGPointValue];
        if (i == line.count - 1) p = hb;
        CGPathAddLineToPoint(path, NULL, p.x, p.y);
    }
    CGPathMoveToPoint(path, NULL, hb.x + px * headHalf, hb.y + py * headHalf);
    CGPathAddLineToPoint(path, NULL, p2.x, p2.y);
    CGPathAddLineToPoint(path, NULL, hb.x - px * headHalf, hb.y - py * headHalf);
    CGPathCloseSubpath(path);
    return path;
}

// Bent knight arrow: elbow at (srcX,dstY) for mostly-vertical moves
// (screenshot: Nf6 down to f4, then left into e4), else (dstX,srcY).
- (NSArray<NSValue *> *)arrowPointsFrom:(CGPoint)p1 to:(CGPoint)p2 knight:(BOOL)knight {
    if (!knight) return @[[NSValue valueWithCGPoint:p1], [NSValue valueWithCGPoint:p2]];
    CGPoint mid = (fabs(p2.y - p1.y) >= fabs(p2.x - p1.x)) ? CGPointMake(p1.x, p2.y) : CGPointMake(p2.x, p1.y);
    return @[[NSValue valueWithCGPoint:p1], [NSValue valueWithCGPoint:mid], [NSValue valueWithCGPoint:p2]];
}

// Hint arrow. The aggr parameter now means brilliant (v18): the green arrow
// always shows the best-or-brilliant recommendation; brilliant moves get a
// brighter cyan-green + thicker shaft. Green in every case (the screenshot
// style); captures/checks no longer recolour it.
- (void)setFromPoint:(CGPoint)p1 toPoint:(CGPoint)p2 aggressive:(BOOL)aggr {
    [self setFromPoint:p1 toPoint:p2 knight:NO aggressive:aggr];
}
// Thick solid block arrow (v19 screenshot style): no rings — the shaft
// starts at the moving piece and the head lands on the target square.
- (void)setFromPoint:(CGPoint)p1 toPoint:(CGPoint)p2 knight:(BOOL)knight aggressive:(BOOL)aggr {
    UIColor *col = aggr ? [UIColor colorWithRed:0.05 green:0.95 blue:0.55 alpha:0.97]
                        : [UIColor colorWithRed:0.25 green:0.90 blue:0.35 alpha:0.95];
    CGFloat shaft = aggr ? 8.0 : 6.5;
    CGPathRef path = [self arrowPathThroughPoints:[self arrowPointsFrom:p1 to:p2 knight:knight] headLen:(aggr ? 27 : 24) headHalf:(aggr ? 16 : 14)];
    _arrowLayer.path = path;
    if (path) CGPathRelease(path);
    _arrowLayer.fillColor = col.CGColor;
    _arrowLayer.strokeColor = col.CGColor;
    _arrowLayer.lineWidth = shaft * 2;
    _arrowLayer.lineCap = kCALineCapRound;
    _arrowLayer.lineJoin = kCALineJoinRound;
    _ring1Layer.path = NULL;
    _ring2Layer.path = NULL;
    self.hidden = NO;
}
- (void)setThreatPoints:(NSArray<NSValue *> *)points mateThreat:(BOOL)mate {
    UIColor *col = mate ? [UIColor colorWithRed:1.0 green:0.12 blue:0.12 alpha:0.95]
                        : [UIColor colorWithRed:1.0 green:0.32 blue:0.18 alpha:0.92];
    NSUInteger n = MIN(points.count, self.threatLayers.count);
    for (NSUInteger i = 0; i < self.threatLayers.count; i++) {
        CAShapeLayer *l = self.threatLayers[i];
        if (i < n) {
            CGPoint p = [points[i] CGPointValue];
            CGPathRef rp = CGPathCreateWithEllipseInRect(CGRectMake(p.x - 15, p.y - 15, 30, 30), NULL);
            l.path = rp;
            CGPathRelease(rp);
            l.strokeColor = col.CGColor;
            l.fillColor = [UIColor colorWithRed:0.9 green:0.1 blue:0.1 alpha:(mate ? 0.28 : 0.13)].CGColor;
            l.lineWidth = mate ? 6 : 3.5;
        } else {
            l.path = NULL;
        }
    }
}

// Threat arrows (v18, screenshot style): one red arrow from each attacking
// opponent piece's square to the threatened friendly piece's square.
// `arrows` items are @[@(fromPoint NSValue), @(toPoint NSValue)]. A mate-in-1
// threat renders brighter + thicker.
- (void)setThreatArrows:(NSArray<NSArray<NSValue *> *> *)arrows mateThreat:(BOOL)mate {
    UIColor *col = mate ? [UIColor colorWithRed:1.0 green:0.08 blue:0.08 alpha:0.97]
                        : [UIColor colorWithRed:1.0 green:0.30 blue:0.16 alpha:0.92];
    NSUInteger n = MIN(arrows.count, self.threatLayers.count);
    CGFloat shaft = mate ? 7.5 : 6.0;
    for (NSUInteger i = 0; i < self.threatLayers.count; i++) {
        CAShapeLayer *l = self.threatLayers[i];
        if (i < n) {
            CGPoint fp = [arrows[i][0] CGPointValue];
            CGPoint tp = [arrows[i][1] CGPointValue];
            BOOL knight = NO;
            if (arrows[i].count > 2) { id kv = arrows[i][2]; knight = [kv boolValue]; }
            CGPathRef path = [self arrowPathThroughPoints:[self arrowPointsFrom:fp to:tp knight:knight] headLen:(mate ? 25 : 22) headHalf:(mate ? 15 : 13)];
            l.path = path;
            if (path) CGPathRelease(path);
            l.fillColor = col.CGColor;
            l.strokeColor = col.CGColor;
            l.lineWidth = shaft * 2;
            l.lineCap = kCALineCapRound;
            l.lineJoin = kCALineJoinRound;
        } else {
            l.path = NULL;
        }
    }
}

- (void)clearThreats {
    for (CAShapeLayer *l in self.threatLayers) l.path = NULL;
}

- (void)clearArrow {
    _arrowLayer.path = NULL;
    _ring1Layer.path = NULL;
    _ring2Layer.path = NULL;
    self.hidden = YES;
}

@end

// ---------------------------------------------------------------------------
// Manager: menu UI + polling lifecycle.
// ---------------------------------------------------------------------------

@interface CH44Manager : NSObject
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UIView *hintBox;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) CH44ArrowView *arrowView;
@property (nonatomic, strong) NSString *hintFEN;
@property (nonatomic, strong) UISwitch *threatSwitch;
@property (nonatomic, strong) NSString *threatFEN;
@property (nonatomic, assign) NSInteger hintStage; // 0 quick pending, 1 deep pending, 2 done
@property (nonatomic, assign) BOOL userSideKnown;
@property (nonatomic, assign) BOOL userSideWhite;
@property (nonatomic, assign) NSUInteger hintToken;
@property (nonatomic, assign) BOOL analyzing;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) NSTimer *timer;

@property (nonatomic, weak) id boardView;
@property (nonatomic, weak) id gameObj;
@property (nonatomic, strong) CH44GameAdapter *adapter;
@property (nonatomic, strong) StockfishAIController *controller;
@property (nonatomic, assign) SFGameContext context;
@property (nonatomic, strong) NSString *lastFEN;
@property (nonatomic, assign) BOOL engineStarted;
@property (nonatomic, strong) NSString *contextDetail;
@property (nonatomic, strong) UIButton *floatButton;
@property (nonatomic, strong) CALayer *bubbleOrbLayer;
@property (nonatomic, strong) CALayer *panelClipLayer;
@property (nonatomic, assign) CGPoint dragStartCenter;
@property (nonatomic, assign) CGPoint dragStartLocation;
@property (nonatomic, assign) BOOL dragMoved;
@property (nonatomic, assign) BOOL panelOpen;
@property (nonatomic, assign) CGPoint panelRestCenter;
@property (nonatomic, assign) NSTimeInterval lastFullDiscovery;

+ (instancetype)sharedManager;
- (void)install;
- (void)poll;
- (BOOL)pollCheap;
- (void)cancelHints;
- (void)updateHintsForFEN:(NSString *)fen;
- (BOOL)isOpponentTurnInBotGame:(NSString *)fen;
- (void)startHintAnalysisForFEN:(NSString *)fen movetimeMs:(NSInteger)movetimeMs stage:(NSInteger)stage;
- (void)drawHintForUCI:(NSString *)uci brilliant:(BOOL)brilliant great:(BOOL)great gambitShort:(NSString *)gambitShort extraDetail:(NSString *)extraDetail;
- (NSDictionary *)brilliantChoiceForCandidates:(NSArray<NSDictionary<NSString *, id> *> *)candidates bestmove:(NSString *)bestmove;
- (void)updateThreatsForFEN:(NSString *)fen;
- (void)togglePanel;
- (void)floatButtonTapped;
- (void)buttonPressed;
- (void)buttonReleased;
- (void)handleDrag:(UIPanGestureRecognizer *)gesture;
- (void)settingsChanged;
@end

@implementation CH44Manager

+ (instancetype)sharedManager {
    static CH44Manager *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[CH44Manager alloc] init]; });
    return s;
}

- (void)install {
    if (self.window) return;

    // Associate the overlay with a real window scene. A window created with
    // initWithFrame: has no scene, and scene-based apps (modern Chess.com,
    // and LiveContainer's host) do not display sceneless windows — the dylib
    // loads but the menu is invisible. Size from the scene's coordinate
    // space, not the physical screen, so placement also works inside
    // LiveContainer virtual/multitask windows.
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (ws.activationState == UISceneActivationStateForegroundActive) { scene = ws; break; }
        if (!scene) scene = ws;
    }
    CGRect bounds = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;

    UIWindow *window = scene ? [[CH44PassthroughWindow alloc] initWithWindowScene:scene]
                             : [[CH44PassthroughWindow alloc] initWithFrame:bounds];
    window.frame = bounds;
    self.window = window;
    window.windowLevel = UIWindowLevelAlert + 100;
    window.backgroundColor = [UIColor clearColor];

    UIViewController *rootVC = [[UIViewController alloc] init];
    CH44OverlayView *root = [[CH44OverlayView alloc] initWithFrame:bounds];
    root.backgroundColor = [UIColor clearColor];
    rootVC.view = root;
    window.rootViewController = rootVC;

    // Best-move arrow layer: bottom of the overlay stack (button/panel sit
    // above it), drawn in overlay-window coordinates.
    self.arrowView = [[CH44ArrowView alloc] initWithFrame:root.bounds];
    self.arrowView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.arrowView.hidden = YES;
    [root addSubview:self.arrowView];

    // Floating menu button: liquid-glass circle, press/drag springs.
    UIButton *floatBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    floatBtn.frame = CGRectMake(bounds.size.width - 170, bounds.size.height * 0.62, 58, 58);
    floatBtn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    CH44StyleGlassShadow(floatBtn);
    UIView *btnGlass = [[UIView alloc] initWithFrame:floatBtn.bounds];
    btnGlass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    btnGlass.layer.cornerRadius = floatBtn.bounds.size.width / 2.0;
    btnGlass.layer.masksToBounds = YES;
    btnGlass.layer.borderWidth = 0.5;
    btnGlass.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.4].CGColor;
    btnGlass.userInteractionEnabled = NO;
    UIVisualEffectView *btnBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial]];
    btnBlur.frame = btnGlass.bounds;
    btnBlur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [btnGlass addSubview:btnBlur];
    UIView *btnWash = [[UIView alloc] initWithFrame:btnGlass.bounds];
    btnWash.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    btnWash.backgroundColor = [[UIColor systemGrayColor] colorWithAlphaComponent:0.18]; // M1.2 grey vibe
    [btnGlass addSubview:btnWash];
    [btnGlass addSubview:CH44SheenView(btnGlass.bounds)];
    // Siri-like orb (M1.2): a slowly rotating blue/purple/pink gradient
    // ring behind the gold icon, breathing opacity — pure CALayer
    // animation, zero poll/main-thread cost (no lag regression).
    CAGradientLayer *orb = [[CAGradientLayer alloc] init];
    orb.colors = @[(id)[[UIColor systemBlueColor] colorWithAlphaComponent:0.85].CGColor,
                   (id)[[UIColor systemPurpleColor] colorWithAlphaComponent:0.85].CGColor,
                   (id)[[UIColor systemPinkColor] colorWithAlphaComponent:0.85].CGColor,
                   (id)[[UIColor systemOrangeColor] colorWithAlphaComponent:0.75].CGColor,
                   (id)[[UIColor systemBlueColor] colorWithAlphaComponent:0.85].CGColor];
    orb.startPoint = CGPointMake(0.0, 0.0);
    orb.endPoint = CGPointMake(1.0, 1.0);
    orb.frame = CGRectMake(-14, -14, floatBtn.bounds.size.width + 28, floatBtn.bounds.size.height + 28);
    orb.cornerRadius = (floatBtn.bounds.size.width + 28) / 2.0;
    orb.opacity = 0.55;
    [btnGlass.layer addSublayer:orb];
    CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
    spin.fromValue = @0;
    spin.toValue = @(2.0 * M_PI);
    spin.duration = 10.0;
    spin.repeatCount = HUGE_VALF;
    spin.removedOnCompletion = NO;
    [orb addAnimation:spin forKey:@"siriSpin"];
    CABasicAnimation *breathe = [CABasicAnimation animationWithKeyPath:@"opacity"];
    breathe.fromValue = @0.45;
    breathe.toValue = @0.72;
    breathe.duration = 2.8;
    breathe.autoreverses = YES;
    breathe.repeatCount = HUGE_VALF;
    breathe.removedOnCompletion = NO;
    [orb addAnimation:breathe forKey:@"siriBreathe"];
    self.bubbleOrbLayer = orb;
    [floatBtn addSubview:btnGlass];
    [floatBtn sendSubviewToBack:btnGlass];
    // User's gold flower-of-life artwork replaces the "AI" text (same image
    // as the Universal Mod Menu button), circular-clipped on the image view
    // so the button layer's shadow stays unclipped.
    UIImage *iconImg = CH44IconImage();
    UIImageView *iconView = [[UIImageView alloc] initWithFrame:CGRectInset(floatBtn.bounds, 10, 10)]; // M1.2: inset so the Siri orb ring shows around the gold
    iconView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    iconView.contentMode = UIViewContentModeScaleAspectFill;
    iconView.image = iconImg;
    iconView.layer.cornerRadius = iconView.bounds.size.width / 2.0;
    iconView.layer.masksToBounds = YES;
    iconView.userInteractionEnabled = NO;
    [floatBtn addSubview:iconView];
    floatBtn.layer.borderWidth = 0.5;
    floatBtn.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.4].CGColor;
    floatBtn.accessibilityLabel = @"Chess44 AI";
    CH44DiagIcon = iconImg ? [NSString stringWithFormat:@"%.0fx%.0f", iconImg.size.width, iconImg.size.height] : @"nil";
    [floatBtn addTarget:self action:@selector(buttonPressed) forControlEvents:UIControlEventTouchDown];
    [floatBtn addTarget:self action:@selector(floatButtonTapped) forControlEvents:UIControlEventTouchUpInside];
    [floatBtn addTarget:self action:@selector(buttonReleased) forControlEvents:UIControlEventTouchUpOutside];
    [floatBtn addTarget:self action:@selector(buttonReleased) forControlEvents:UIControlEventTouchCancel];
    self.floatButton = floatBtn;
    [root addSubview:floatBtn];
    UIPanGestureRecognizer *buttonPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDrag:)];
    [floatBtn addGestureRecognizer:buttonPan];

    // Floating hint box: a small glass pill riding above the button (it
    // follows drags/press springs since it is a subview), showing the
    // engine's best move even while the panel is closed.
    UIView *hintBox = [[UIView alloc] initWithFrame:CGRectMake(-46, -40, 150, 32)];
    hintBox.userInteractionEnabled = NO;
    hintBox.layer.cornerRadius = 16;
    hintBox.layer.masksToBounds = YES;
    UIVisualEffectView *hintBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
    hintBlur.frame = hintBox.bounds;
    hintBlur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [hintBox addSubview:hintBlur];
    UILabel *hintLabel = [[UILabel alloc] initWithFrame:hintBox.bounds];
    hintLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    hintLabel.textAlignment = NSTextAlignmentCenter;
    hintLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    hintLabel.textColor = [UIColor whiteColor];
    hintLabel.text = @"Hint: …";
    [hintBox addSubview:hintLabel];
    self.hintBox = hintBox;
    self.hintLabel = hintLabel;
    [floatBtn addSubview:hintBox];

    // Panel: liquid-glass card — thin-material blur, grey wash, diagonal
    // sheen, hairline border; shadow lives on the outer view, content is
    // clipped by an inner container.
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(12, 90, bounds.size.width - 24, 492)];
    panel.backgroundColor = [UIColor clearColor];
    CH44StyleGlassShadow(panel);
    panel.hidden = YES;
    self.panel = panel;
    [root addSubview:panel];
    UIPanGestureRecognizer *panelPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDrag:)];
    [panel addGestureRecognizer:panelPan];
    self.panelRestCenter = panel.center;

    UIView *clip = [[UIView alloc] initWithFrame:panel.bounds];
    clip.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    clip.backgroundColor = [UIColor clearColor];
    clip.layer.cornerRadius = 28;
    clip.layer.masksToBounds = YES;
    clip.layer.borderWidth = 0.5;
    clip.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor;
    self.panelClipLayer = clip.layer; // M1.2 morph: corner radius animates capsule -> card
    [panel addSubview:clip];
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
    blur.frame = clip.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [clip addSubview:blur];
    UIView *wash = [[UIView alloc] initWithFrame:clip.bounds];
    wash.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    wash.backgroundColor = [[UIColor systemGrayColor] colorWithAlphaComponent:0.14];
    wash.userInteractionEnabled = NO;
    [clip addSubview:wash];
    [clip addSubview:CH44SheenView(clip.bounds)];

    CGFloat pw = panel.frame.size.width;
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 18, pw - 40, 24)];
    title.text = @"Chess44 AI M1.2";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textColor = [UIColor labelColor];
    [clip addSubview:title];

    UILabel *subtitle = [[UILabel alloc] initWithFrame:CGRectMake(20, 42, pw - 40, 18)];
    subtitle.text = @"Offline only · Stockfish";
    subtitle.font = [UIFont systemFontOfSize:12];
    subtitle.textColor = [UIColor secondaryLabelColor];
    [clip addSubview:subtitle];

    CH44Divider(clip, 68, pw);

    // v18: AI auto-play mode deleted entirely. The green arrow always hunts
    // a brilliant (sound sacrifice) move first and otherwise shows the
    // engine best move — there is nothing to enable and no strength setting.
    UILabel *hintRowLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 78, 200, 32)];
    hintRowLabel.text = @"Best-move arrow";
    hintRowLabel.font = [UIFont systemFontOfSize:16];
    hintRowLabel.textColor = [UIColor labelColor];
    [clip addSubview:hintRowLabel];

    UILabel *hintStateLabel = [[UILabel alloc] initWithFrame:CGRectMake(pw - 170, 78, 150, 32)];
    hintStateLabel.text = @"● Auto";
    hintStateLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    hintStateLabel.textColor = [UIColor systemGreenColor];
    hintStateLabel.textAlignment = NSTextAlignmentRight;
    [clip addSubview:hintStateLabel];

    CH44Divider(clip, 122, pw);

    UILabel *hintCaption = [[UILabel alloc] initWithFrame:CGRectMake(20, 132, pw - 40, 36)];
    hintCaption.text = @"Green arrow hunts a sound sacrifice (!!) first — otherwise the best move. Fastest mate preferred.";
    hintCaption.font = [UIFont systemFontOfSize:12];
    hintCaption.textColor = [UIColor secondaryLabelColor];
    hintCaption.numberOfLines = 2;
    [clip addSubview:hintCaption];

    CH44Divider(clip, 182, pw);

    UILabel *threatLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 192, 220, 32)];
    threatLabel.text = @"Opponent threats";
    threatLabel.font = [UIFont systemFontOfSize:16];
    threatLabel.textColor = [UIColor labelColor];
    [clip addSubview:threatLabel];

    self.threatSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(pw - 70, 192, 54, 32)];
    self.threatSwitch.on = YES;
    self.threatSwitch.onTintColor = [UIColor systemRedColor];
    [self.threatSwitch addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    [clip addSubview:self.threatSwitch];

    CH44Divider(clip, 236, pw);

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 246, pw - 40, 236)];
    self.statusLabel.font = [UIFont systemFontOfSize:12];
    self.statusLabel.textColor = [UIColor secondaryLabelColor];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.text = @"Open an offline game — the green arrow shows the best / brilliant move.";
    [clip addSubview:self.statusLabel];

    // Become visible, then hand key-window status back to the app window.
    [window makeKeyAndVisible];
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w != window && w.windowLevel == UIWindowLevelNormal) { [w makeKeyWindow]; break; }
    }

    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.3 target:self selector:@selector(pollSafe) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
    [self poll];
}

- (void)buttonPressed {
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0.5
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        self.floatButton.transform = CGAffineTransformMakeScale(0.88, 0.88);
    } completion:nil];
}

- (void)buttonReleased {
    [UIView animateWithDuration:0.5 delay:0 usingSpringWithDamping:0.6 initialSpringVelocity:0.8
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        self.floatButton.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)floatButtonTapped {
    [self buttonReleased];
    if (self.dragMoved) { self.dragMoved = NO; return; } // ended a drag, not a tap
    [self togglePanel];
}

- (void)handleDrag:(UIPanGestureRecognizer *)gesture {
    UIView *v = gesture.view;
    UIView *root = v.superview;
    if (!v || !root) return;
    if (gesture.state == UIGestureRecognizerStateBegan) {
        self.dragStartCenter = v.center;
        self.dragStartLocation = [gesture locationInView:root];
        if (v == self.floatButton) self.dragMoved = NO;
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        if (v == self.floatButton) self.dragMoved = YES;
        CGPoint loc = [gesture locationInView:root];
        CGFloat halfW = v.bounds.size.width / 2.0;
        CGFloat halfH = v.bounds.size.height / 2.0;
        CGFloat cx = loc.x - (self.dragStartLocation.x - self.dragStartCenter.x);
        CGFloat cy = loc.y - (self.dragStartLocation.y - self.dragStartCenter.y);
        CGFloat maxX = MAX(root.bounds.size.width - halfW, halfW);
        CGFloat maxY = MAX(root.bounds.size.height - halfH, halfH);
        v.center = CGPointMake(MIN(MAX(cx, halfW), maxX), MIN(MAX(cy, halfH), maxY));
    } else if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        if (v == self.floatButton) [self buttonReleased];
        if (v == self.panel) self.panelRestCenter = v.center;
    }
}

- (void)togglePanel {
    self.panelOpen = !self.panelOpen;
    [self poll];
    UIView *panel = self.panel;
    UIView *btn = self.floatButton;
    if (!panel || !btn) {
        if (panel) panel.hidden = !self.panelOpen;
        return;
    }
    if (self.panelOpen) {
        // Apple-style morph (M1.2): the panel starts as a capsule the size
        // of the Siri bubble at the button, then springs out into the
        // liquid-glass card (corner radius capsule -> 28pt as it grows).
        CGPoint target = self.panelRestCenter;
        if (CGPointEqualToPoint(target, CGPointZero)) target = panel.center;
        CGFloat capsule = MIN(panel.bounds.size.width, panel.bounds.size.height) / 2.0;
        panel.hidden = NO;
        panel.center = btn.center;
        panel.transform = CGAffineTransformMakeScale(0.18, 0.18);
        panel.alpha = 0;
        if (self.panelClipLayer) self.panelClipLayer.cornerRadius = capsule;
        [UIView animateWithDuration:0.55 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.6
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            panel.center = target;
            panel.transform = CGAffineTransformIdentity;
            panel.alpha = 1;
            if (self.panelClipLayer) self.panelClipLayer.cornerRadius = 28;
            btn.alpha = 0.45;
            btn.transform = CGAffineTransformMakeScale(0.85, 0.85);
        } completion:nil];
    } else {
        // Morph back into the bubble: shrink + re-capsulise into the button.
        CGPoint btnCenter = btn.center;
        CGFloat capsule = MIN(panel.bounds.size.width, panel.bounds.size.height) / 2.0;
        [UIView animateWithDuration:0.32 delay:0 options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            panel.center = btnCenter;
            panel.transform = CGAffineTransformMakeScale(0.18, 0.18);
            panel.alpha = 0;
            if (self.panelClipLayer) self.panelClipLayer.cornerRadius = capsule;
            btn.alpha = 1;
            btn.transform = CGAffineTransformIdentity;
        } completion:^(BOOL finished) {
            (void)finished;
            panel.hidden = YES;
            panel.transform = CGAffineTransformIdentity;
            panel.alpha = 1;
            if (self.panelClipLayer) self.panelClipLayer.cornerRadius = 28;
            panel.center = self.panelRestCenter;
        }];
    }
}

- (void)teardownController {
    [self cancelHints];
    self.userSideKnown = NO;
    if (self.controller) {
        [self.controller cancelPendingMove];
        [self.controller terminateEngine];
        self.controller = nil;
    }
    self.adapter = nil;
    self.engineStarted = NO;
    self.lastFEN = nil;
}

- (void)settingsChanged {
    // v18: the only setting left is the threats toggle. Hints (the green
    // brilliant/best arrow) are always on; there is no AI auto-play mode.
    if (!self.threatSwitch.on) {
        [self.arrowView clearThreats];
        CH44DiagThreat = nil;
        self.threatFEN = nil;
    } else {
        self.threatFEN = nil; // redraw on next poll
    }
    [self pollSafe];
}
- (void)setStatus:(NSString *)text {
    if (![self.statusLabel.text isEqualToString:text]) self.statusLabel.text = text;
}

- (void)pollSafe {
    // Last line of defence (v19 crash fix): discovery pokes arbitrary app
    // objects; no exception may ever escape the timer and kill the host app.
    @try { [self poll]; } @catch (id e) {}
}
- (void)poll {
    NSTimeInterval now = CACurrentMediaTime();
    // v17 visibility guard: LiveContainer can resize/reposition the guest
    // window after install, stranding the fixed-frame float button
    // off-screen (reported: menu "disappeared", button sliver at edge).
    // Re-clamp it into the overlay window every poll and re-show the
    // window if something hid it.
    if (self.floatButton && self.window) {
        if (self.window.hidden) [self.window makeKeyAndVisible];
        CGRect wb = self.window.bounds;
        if (wb.size.width > 80 && wb.size.height > 80) {
            CGPoint c = self.floatButton.center;
            CGFloat half = self.floatButton.bounds.size.width / 2.0;
            CGFloat nx = MIN(MAX(c.x, half + 8), wb.size.width - half - 8);
            CGFloat ny = MIN(MAX(c.y, half + 8), wb.size.height - half - 8);
            if (!CGPointEqualToPoint(c, CGPointMake(nx, ny))) self.floatButton.center = CGPointMake(nx, ny);
            // Keep the floating hint pill fully on-screen whatever the
            // button position (v17 screenshot: pill clipped at right edge).
            if (self.hintBox) {
                CGFloat btnOriginX = nx - self.floatButton.bounds.size.width / 2.0;
                CGFloat minX = 4.0 - btnOriginX;
                CGFloat maxX = wb.size.width - 4.0 - self.hintBox.bounds.size.width - btnOriginX;
                CGFloat wantX = -46.0; // centred on the button whenever it fits
                CGFloat pillX = MIN(MAX(wantX, minX), maxX);
                if (fabs(pillX - wantX) > 0.5) {
                    CGRect hf = self.hintBox.frame;
                    hf.origin.x = pillX;
                    self.hintBox.frame = hf;
                }
            }
        }
    }
    // Fast path (v14): once a game is live, polling must stay cheap — the
    // full discovery below walks the whole view tree and probes every VC,
    // which cost visible frame drops. The cheap path revalidates the cached
    // board/context and only reads the position.
    if (self.gameObj && self.controller && self.boardView && self.adapter) {
        BOOL cheapOK = NO;
        @try { cheapOK = [self pollCheap]; } @catch (id e) { cheapOK = NO; }
        if (cheapOK) return;
        [self teardownController];
        self.gameObj = nil;
        self.boardView = nil;
    }
    if (self.lastFullDiscovery > 0 && now - self.lastFullDiscovery < 1.2) return; // throttle expensive rediscovery
    self.lastFullDiscovery = now;
    id board = nil;
    @try { board = CH44FindBoardView(); } @catch (id e) { board = nil; }
    if (!board) {
        if (self.controller || self.gameObj) [self teardownController];
        self.boardView = nil; self.gameObj = nil;
        [self setStatus:[NSString stringWithFormat:@"No game board found. M1.2 diag w=%d views=%d exact=%d boardNamed=%d gameChains=%d gameVCs=%d\nboard: %@\nvc: %@\n%@",
                         CH44DiagWindows, CH44DiagViews, CH44DiagExact, CH44DiagBoardNamed, CH44DiagGameChains, CH44DiagGameVCs,
                         CH44DiagBoardClasses ?: @"-", CH44DiagVCClasses ?: @"-", CH44DiagExtra ?: @"-"]];
        return;
    }
    self.boardView = board;
    id game = nil;
    @try { game = CH44GameInResponderChain(board); } @catch (id e) { game = nil; }
    if (!game) {
        // SwiftUI bot boards: reconstruct the position from the square
        // views' accessibility labels and play through them directly.
        CH44ReconstructedModel *recon = [CH44ReconstructedModel sharedModel];
        [recon updateWithSquareViews:CH44DiagSquareViews];
        if ([recon currentFEN]) {
            game = recon;
            CH44DiagGameVia = @"reconstructed";
        }
    }
    if (!game) {
        [self setStatus:[NSString stringWithFormat:@"Board found, game model unavailable. M1.2 diag w=%d views=%d exact=%d boardNamed=%d gameChains=%d gameVCs=%d\nboard: %@\nvc: %@\n%@",
                         CH44DiagWindows, CH44DiagViews, CH44DiagExact, CH44DiagBoardNamed, CH44DiagGameChains, CH44DiagGameVCs,
                         CH44DiagBoardClasses ?: @"-", CH44DiagVCClasses ?: @"-", CH44DiagExtra ?: @"-"]];
        return;
    }

    if (game != self.gameObj) {
        // New game (or new screen): rebuild adapter+controller for its context.
        [self teardownController];
        self.gameObj = game;
        NSString *detail = nil;
        @try { self.context = CH44ContextForBoard(board, &detail); } @catch (id e) { self.context = SFGameContextUnknown; }
        self.contextDetail = detail;
        if (self.context == SFGameContextOnlineLiveOrDaily || self.context == SFGameContextUnknown) {
            NSString *reason = self.context == SFGameContextOnlineLiveOrDaily
                ? @"Live/daily games are intentionally blocked."
                : @"No engine started because the screen could not be safely classified.";
            [self setStatus:[NSString stringWithFormat:@"%@\n%@\nowner:%@",
                            detail ?: @"Unsupported context.", reason,
                            CH44DiagContextOwner ?: @"not-found"]];
            return;
        }
        self.adapter = [[CH44GameAdapter alloc] initWithGame:game];
        self.controller = [[StockfishAIController alloc] initWithGameModel:self.adapter context:self.context];
        __weak CH44Manager *weakSelf = self;
        // nil eval path: Stockfish uses the default net embedded in
        // libstockfish.a (INCBIN in Stockfish's network.cpp).
        [self.controller startEngineWithEvalFilePath:nil completion:^(NSError *error) {
            CH44Manager *s = weakSelf;
            if (!s) return;
            s.engineStarted = (error == nil);
            if (error) {
                [s setStatus:[NSString stringWithFormat:@"%@\nEngine start failed: %@", s.contextDetail ?: @"", error.localizedDescription]];
            } else {
                s.lastFEN = nil;
            }
        }];
    }

    if (!self.controller) return;

    // v18: no auto-play — the human makes every move. The controller exists
    // only to run hint/brilliant analysis for the side to move.
    @try {
    NSString *fen = [self.adapter sf_fenForCurrentPosition];
    if (fen.length > 0) self.lastFEN = fen;
    if (fen.length > 0) [self updateHintsForFEN:fen];
    if (fen.length > 0) [self updateThreatsForFEN:fen];
    } @catch (id e) {}
    NSString *rej = self.controller.lastRejectionReason;
    NSString *state = self.analyzing ? @"Calculating best move (deep)…" : (self.engineStarted ? @"Ready." : @"Starting engine…");
    [self setStatus:[NSString stringWithFormat:@"%@\n%@%@%@%@%@%@%@%@", self.contextDetail ?: @"", state, rej ? [NSString stringWithFormat:@"\n%@", rej] : @"", CH44DiagIcon ? [NSString stringWithFormat:@"\nicon:%@", CH44DiagIcon] : @"", CH44DiagTap ? [NSString stringWithFormat:@"\n%@", CH44DiagTap] : @"", CH44DiagProbe ? [NSString stringWithFormat:@"\nprobe:%@", CH44DiagProbe] : @"", CH44DiagHint ? [NSString stringWithFormat:@"\n%@", CH44DiagHint] : @"", CH44DiagThreat ? [NSString stringWithFormat:@"\n%@", CH44DiagThreat] : @"", CH44DiagEndgame ? [NSString stringWithFormat:@"\n%@", CH44DiagEndgame] : @""]];
}
// Cheap live-game poll (v14 lag fix): no view-tree walks, no discovery
// scans, no diagnostics. Validates the cached board is still on screen
// and the context unchanged, then reads the position (64 cached square
// labels for reconstructed boards) and notifies only on change.
// Returns NO when the cache is stale, sending poll to full rediscovery.
- (BOOL)pollCheap {
    id board = self.boardView;
    if (!board) return NO;
    id sample = CH44DiagSquareViews.firstObject;
    if (sample && [sample isKindOfClass:[UIView class]] && !((UIView *)sample).window) return NO;
    NSString *detail = nil;
    if (CH44ContextForBoard(board, &detail) != self.context) return NO;
    CH44ReconstructedModel *recon = [self.gameObj isKindOfClass:[CH44ReconstructedModel class]] ? (CH44ReconstructedModel *)self.gameObj : nil;
    if (recon && ![recon updateWithSquareViews:CH44DiagSquareViews]) return NO;
    NSString *fen = [self.adapter sf_fenForCurrentPosition];
    if (!fen.length) return NO;
    self.lastFEN = fen;
    [self updateHintsForFEN:fen];
    [self updateThreatsForFEN:fen]; // the human plays the suggested move themselves
    NSString *rej = self.controller.lastRejectionReason;
    NSString *state = self.analyzing ? @"Calculating best move (deep)…" : (self.engineStarted ? @"Ready." : @"Starting engine…");
    [self setStatus:[NSString stringWithFormat:@"%@\n%@%@%@%@%@%@%@%@", self.contextDetail ?: @"", state, rej ? [NSString stringWithFormat:@"\n%@", rej] : @"", CH44DiagIcon ? [NSString stringWithFormat:@"\nicon:%@", CH44DiagIcon] : @"", CH44DiagTap ? [NSString stringWithFormat:@"\n%@", CH44DiagTap] : @"", CH44DiagProbe ? [NSString stringWithFormat:@"\nprobe:%@", CH44DiagProbe] : @"", CH44DiagHint ? [NSString stringWithFormat:@"\n%@", CH44DiagHint] : @"", CH44DiagThreat ? [NSString stringWithFormat:@"\n%@", CH44DiagThreat] : @"", CH44DiagEndgame ? [NSString stringWithFormat:@"\n%@", CH44DiagEndgame] : @""]];
    return YES;
}

- (void)cancelHints {
    self.hintToken++;
    self.analyzing = NO;
    self.hintFEN = nil;
    self.hintStage = 0;
    if (self.controller) [self.controller cancelAnalysis];
    if (self.arrowView) [self.arrowView clearArrow];
    if (self.arrowView) [self.arrowView clearThreats];
    self.threatFEN = nil;
    CH44DiagThreat = nil;
    CH44DiagEndgame = nil;
    if (self.hintLabel) self.hintLabel.text = @"Hint: …";
    CH44DiagHint = nil;
}

// Hint state machine, called every poll with the live FEN. New position:
// clear the old arrow and search quick (v19: 300ms MultiPV-10) so the arrow
// appears almost immediately; when that lands, search maximum strength
// (v20: 10s MultiPV-15 extreme hunt, movetime-
// bounded depth hunt for the fastest forced mate / most brilliant move)
// and redraw with the refined best move. The human plays in between.
- (BOOL)isOpponentTurnInBotGame:(NSString *)fen {
    if (self.context != SFGameContextVsComputerOffline || !fen.length) return NO;
    if (!self.userSideKnown) {
        CH44ReconstructedModel *recon = [self.gameObj isKindOfClass:[CH44ReconstructedModel class]] ? (CH44ReconstructedModel *)self.gameObj : nil;
        UIView *a1 = recon ? [recon squareViewAtIndex:0] : nil;
        UIView *h8 = recon ? [recon squareViewAtIndex:63] : nil;
        if (a1 && h8) {
            @try {
                CGPoint c1 = [a1 convertPoint:CH44BoundsCenter(a1) toView:nil];
                CGPoint c8 = [h8 convertPoint:CH44BoundsCenter(h8) toView:nil];
                if (fabs(c1.y - c8.y) > 20) {
                    self.userSideWhite = c1.y > c8.y;
                    self.userSideKnown = YES;
                }
            } @catch (id e) {}
        }
    }
    if (!self.userSideKnown) return NO;
    NSArray *parts = [fen componentsSeparatedByString:@" "];
    if (parts.count < 2) return NO;
    BOOL whiteToMove = [parts[1] isEqualToString:@"w"];
    return whiteToMove != self.userSideWhite;
}

- (void)updateHintsForFEN:(NSString *)fen {
    if (!fen.length || !self.controller) return;
    CH44ReconstructedModel *reconNow = [self.gameObj isKindOfClass:[CH44ReconstructedModel class]] ? (CH44ReconstructedModel *)self.gameObj : nil;
    CH44DiagEndgame = reconNow ? [reconNow endgameOracleDetail] : nil;
    if ([self isOpponentTurnInBotGame:fen]) {
        self.hintFEN = nil; self.hintStage = 0;
        if (self.arrowView) [self.arrowView clearArrow];
        if (self.hintLabel) self.hintLabel.text = @"Hint: …";
        CH44DiagHint = nil;
        return;
    }
    if (self.analyzing) return;
    if ([fen isEqualToString:self.hintFEN]) {
        if (self.hintStage == 0) {
            [self startHintAnalysisForFEN:fen movetimeMs:200 stage:0];
        } else if (self.hintStage == 1) {
            [self startHintAnalysisForFEN:fen movetimeMs:10000 stage:1];
        }
        return; // stage 2 = deep result already shown for this position
    }
    self.hintFEN = [fen copy];
    self.hintStage = 0;
    [self.arrowView clearArrow];
    self.hintLabel.text = @"Hint: …";
    CH44DiagHint = nil;
    [self startHintAnalysisForFEN:fen movetimeMs:200 stage:0];
}

- (void)startHintAnalysisForFEN:(NSString *)fen movetimeMs:(NSInteger)movetimeMs stage:(NSInteger)stage {
    StockfishAIController *controller = self.controller;
    if (!controller) return;
    NSUInteger token = ++self.hintToken;
    self.analyzing = YES;
    __weak CH44Manager *weakSelf = self;
    if (stage == 0) {
        // Quick arrow first (M1.1 faster: 200ms MultiPV-6) so the ENGINE
        // BEST move shows almost immediately — always the top move at this
        // shallow depth, no brilliant/gambit/human-like override yet. The
        // deep hunt (stage 1, 10s MultiPV-15) then confirms/refines it and
        // only a strict, truly-qualified sacrifice/gambit may relabel it.
        [controller analyzeCurrentPositionWithMultipv:6 movetimeMs:200 completion:^(NSString *bestmoveUCI, NSArray<NSDictionary<NSString *, id> *> *candidates, NSError *error) {
            CH44Manager *s = weakSelf;
            if (!s || token != s.hintToken || controller != s.controller) return;
            s.analyzing = NO;
            NSString *curFen = [s.adapter sf_fenForCurrentPosition];
            if (![curFen isEqualToString:fen]) {
                s.hintFEN = nil; s.hintStage = 0;
                [s.arrowView clearArrow];
                s.hintLabel.text = @"Hint: …";
                CH44DiagHint = nil;
                return;
            }
            if (error || !bestmoveUCI.length) {
                if (error && [error.domain isEqualToString:SFUCIClientErrorDomain] && error.code == SFUCIClientErrorEngineBusy) {
                    s.hintStage = stage; // engine busy: retry this stage next poll
                } else {
                    s.hintStage = 1; // quick failed for real: go straight to the hunt
                }
                return;
            }
            (void)candidates;
            [s drawHintForUCI:bestmoveUCI brilliant:NO great:NO gambitShort:@"" extraDetail:nil]; // M1.1: fast arrow = engine best, always
            s.hintStage = 1;
            [s startHintAnalysisForFEN:fen movetimeMs:10000 stage:1]; // deep confirmation (M1.1: 10s MultiPV-15, no rush)
        }];
        return;
    }
    // Stage 1: deep confirmation (M1.1, no rush). One full-strength
    // MultiPV-15 search; the arrow shows its best move unless a candidate
    // strictly qualifies as brilliant (top/30cp sound sacrifice) or a
    // gambit the engine itself rates top/15cp. Technique labels explain
    // the chosen move. The quick arrow stays up meanwhile.
    [controller analyzeCurrentPositionWithMultipv:15 movetimeMs:(movetimeMs > 0 ? movetimeMs : 10000) completion:^(NSString *bestmoveUCI, NSArray<NSDictionary<NSString *, id> *> *candidates, NSError *error) {
        CH44Manager *s = weakSelf;
        if (!s || token != s.hintToken || controller != s.controller) return;
        s.analyzing = NO;
        NSString *curFen = [s.adapter sf_fenForCurrentPosition];
        if (![curFen isEqualToString:fen]) {
            s.hintFEN = nil; s.hintStage = 0;
            [s.arrowView clearArrow];
            s.hintLabel.text = @"Hint: …";
            CH44DiagHint = nil;
            return;
        }
        if (error || !bestmoveUCI.length) {
            if (error && [error.domain isEqualToString:SFUCIClientErrorDomain] && error.code == SFUCIClientErrorEngineBusy) {
                s.hintStage = stage; // retry next poll
            } else {
                s.hintStage = 2; // keep whatever quick arrow is showing
            }
            return;
        }
        NSDictionary *choice = [s brilliantChoiceForCandidates:candidates bestmove:bestmoveUCI];
        NSString *chosen = choice[@"move"];
        BOOL brilliant = [choice[@"brilliant"] boolValue];
        BOOL great = [choice[@"great"] boolValue];
        NSString *extra = choice[@"detail"];
        [s drawHintForUCI:chosen.length ? chosen : bestmoveUCI brilliant:brilliant great:great gambitShort:choice[@"gambitShort"] ?: @"" extraDetail:extra.length ? extra : nil];
        s.hintStage = 2;
    }];
}
// Brilliant selection (v18), implementing Chess.com's current definition:
// a Brilliant move is a good piece sacrifice that is the best or nearly
// best move, after which you are not in a bad position, and (unless it is
// itself the top move) you were not already completely winning without it.
// Candidates arrive best-first with normalised scores (side-to-move POV,
// mate1 = +29900). M1.1 accuracy-first: "nearly best" is now strict —
// brilliant only for the top move or within 30cp, so !! stays rare.
// Returns @{move, brilliant, detail}; falls back to the engine best move.
- (NSDictionary *)brilliantChoiceForCandidates:(NSArray<NSDictionary<NSString *, id> *> *)candidates bestmove:(NSString *)bestmove {
    NSDictionary *fallback = @{ @"move": bestmove ?: @"", @"brilliant": @NO, @"great": @NO, @"gambitShort": @"", @"detail": @"" };
    CH44ReconstructedModel *recon = [self.gameObj isKindOfClass:[CH44ReconstructedModel class]] ? (CH44ReconstructedModel *)self.gameObj : nil;
    if (!recon || candidates.count == 0 || bestmove.length == 0) return fallback;
    NSDictionary *bestCand = nil;
    for (NSDictionary<NSString *, id> *cand in candidates) {
        if ([cand[@"move"] isEqualToString:bestmove]) { bestCand = cand; break; }
    }
    if (!bestCand) bestCand = candidates.firstObject;
    NSInteger bestNorm = [bestCand[@"normCp"] integerValue];
    NSInteger bestMate = [bestCand[@"mate"] integerValue];
    NSInteger bestDepth = [bestCand[@"depth"] integerValue];
    BOOL alreadyWinning = (bestMate > 0 && bestMate <= 2) || bestNorm >= 400;
    // Gambit advisor (M1): a named gambit offer that the engine also rates
    // (top move, or within 15cp of it, and not losing after) wins the arrow
    // and carries its name/blurb in the status detail.
    NSArray<NSDictionary<NSString *, id> *> *gambits = [recon gambitOffersAtCurrentPosition];
    for (NSDictionary<NSString *, id> *g in gambits) {
        NSString *gmove = g[@"uci"];
        NSDictionary *gcand = nil;
        for (NSDictionary<NSString *, id> *cand in candidates) {
            if ([cand[@"move"] isEqualToString:gmove]) { gcand = cand; break; }
        }
        if (!gcand) continue;
        NSInteger gNorm = [gcand[@"normCp"] integerValue];
        NSInteger gMate = [gcand[@"mate"] integerValue];
        if (!(gMate > 0 || gNorm >= -150)) continue;
        BOOL gTop = [gmove isEqualToString:bestmove];
        NSInteger gLoss = bestNorm - gNorm;
        if (gLoss > 15 && !gTop) continue;
        if (alreadyWinning && !gTop) continue;
        NSDictionary *ginfo = [recon brilliantInfoForUCI:gmove];
        BOOL gSac = ginfo && [ginfo[@"sacrifice"] boolValue];
        NSMutableArray<NSString *> *gParts = [NSMutableArray array];
        [gParts addObject:[NSString stringWithFormat:@"%@ \u2014 %@", g[@"name"], g[@"blurb"]]];
        if (gSac) [gParts addObject:[NSString stringWithFormat:@"sacrifice net%ldcp", (long)[ginfo[@"netCp"] integerValue]]];
        [gParts addObject:@"gambit!"];
        if (gMate > 0) [gParts addObject:[NSString stringWithFormat:@"mate in %ld", (long)gMate]];
        else [gParts addObject:[NSString stringWithFormat:@"%+ldcp", (long)gNorm]];
        NSInteger gDepth = [gcand[@"depth"] integerValue];
        if (gDepth > 0) [gParts addObject:[NSString stringWithFormat:@"depth%ld", (long)gDepth]];
        id gwObj = gcand[@"win"];
        if (gwObj) [gParts addObject:[NSString stringWithFormat:@"win%ld%%", (long)([gwObj integerValue] / 10)]];
        if (gLoss > 0) [gParts addObject:[NSString stringWithFormat:@"-%ldcp vs best", (long)gLoss]];
        return @{ @"move": gmove, @"brilliant": @(gSac), @"great": @NO, @"gambitShort": g[@"short"], @"detail": [gParts componentsJoinedByString:@" \u00b7 "] };
    }
    for (NSDictionary<NSString *, id> *cand in candidates) {
        NSString *move = cand[@"move"];
        if (![move isKindOfClass:[NSString class]] || move.length < 4) continue;
        NSDictionary *info = [recon brilliantInfoForUCI:move];
        if (!info) continue;
        BOOL sac = [info[@"sacrifice"] boolValue];
        BOOL under = [info[@"underpromotion"] boolValue];
        if (!sac && !under) continue;
        NSInteger candNorm = [cand[@"normCp"] integerValue];
        NSInteger candMate = [cand[@"mate"] integerValue];
        BOOL goodAfter = candMate > 0 || candNorm >= -150;
        if (!goodAfter) continue;
        BOOL isTop = [move isEqualToString:bestmove];
        NSInteger loss = bestNorm - candNorm;
        if (loss > 30 && !isTop) continue;
        if (alreadyWinning && !isTop) continue;
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        if (sac) [parts addObject:[NSString stringWithFormat:@"sacrifice net%ldcp", (long)[info[@"netCp"] integerValue]]];
        if (under) [parts addObject:@"underpromotion"];
        [parts addObject:@"brilliant!!"];
        if (alreadyWinning) [parts addObject:@"already winning"];
        if (candMate > 0) [parts addObject:[NSString stringWithFormat:@"mate in %ld", (long)candMate]];
        else [parts addObject:[NSString stringWithFormat:@"%+ldcp", (long)candNorm]];
        NSInteger candDepth = [cand[@"depth"] integerValue];
        if (candDepth > 0) [parts addObject:[NSString stringWithFormat:@"depth%ld", (long)candDepth]];
        id wObj = cand[@"win"];
        if (wObj) [parts addObject:[NSString stringWithFormat:@"win%ld%%", (long)([wObj integerValue] / 10)]];
        if (loss > 0) [parts addObject:[NSString stringWithFormat:@"-%ldcp vs best", (long)loss]];
        return @{ @"move": move, @"brilliant": @YES, @"great": @NO, @"gambitShort": @"", @"detail": [parts componentsJoinedByString:@" · "] };
    }
    // Human-like note (M1.1): the near-equal forcing-move preference no
    // longer steals the arrow from the engine best move (accuracy first).
    // It survives only as an explanation when the best move itself is the
    // forcing move a human spots first.
    // Great (Chess.com Classification V2): the only good move — critical to
    // the game. Detected by a big evaluation gap to the runner-up candidate.
    BOOL great = NO;
    if (bestMate == 0 && bestNorm >= -400) {
        NSInteger runnerNorm = NSIntegerMin;
        BOOL haveRunner = NO;
        for (NSDictionary<NSString *, id> *cand in candidates) {
            if ([cand[@"move"] isEqualToString:bestCand[@"move"]]) continue;
            NSInteger n = [cand[@"normCp"] integerValue];
            if (!haveRunner || n > runnerNorm) { runnerNorm = n; haveRunner = YES; }
        }
        if (haveRunner && bestNorm - runnerNorm >= 150) great = YES;
    }
    NSMutableArray<NSString *> *dParts = [NSMutableArray array];
    if (great) [dParts addObject:@"only good move · great!"];
    NSString *bestHd = [recon hintDetailForUCI:bestmove];
    if ([bestHd containsString:@"capture"] || [bestHd containsString:@"check"] || [bestHd containsString:@"promote"])
        [dParts addObject:@"forcing move humans spot first"];
    if (bestMate > 0) [dParts addObject:[NSString stringWithFormat:@"mate in %ld", (long)bestMate]];
    else [dParts addObject:[NSString stringWithFormat:@"%+ldcp", (long)bestNorm]];
    if (bestDepth > 0) [dParts addObject:[NSString stringWithFormat:@"depth%ld", (long)bestDepth]];
    id bwObj = bestCand[@"win"];
    if (bwObj) [dParts addObject:[NSString stringWithFormat:@"win%ld%%", (long)([bwObj integerValue] / 10)]];
    for (NSDictionary<NSString *, id> *g in gambits) {
        if ([g[@"uci"] isEqualToString:bestmove]) continue;
        for (NSDictionary<NSString *, id> *cand in candidates) {
            if ([cand[@"move"] isEqualToString:g[@"uci"]]) {
                [dParts addObject:[NSString stringWithFormat:@"%@ available: %@ (%+ldcp)", g[@"name"], g[@"uci"], (long)[cand[@"normCp"] integerValue]]];
                break;
            }
        }
    }
    return @{ @"move": bestmove, @"brilliant": @NO, @"great": @(great), @"gambitShort": @"", @"detail": [dParts componentsJoinedByString:@" · "] };
}

- (void)drawHintForUCI:(NSString *)uci brilliant:(BOOL)brilliant great:(BOOL)great gambitShort:(NSString *)gambitShort extraDetail:(NSString *)extraDetail {
    CH44ReconstructedModel *recon = [self.gameObj isKindOfClass:[CH44ReconstructedModel class]] ? (CH44ReconstructedModel *)self.gameObj : nil;
    NSString *detail = recon ? [recon hintDetailForUCI:uci] : @"";
    char piece = recon ? [recon hintPieceForUCI:uci] : 0;
    BOOL aggressive = detail.length > 0;
    NSMutableArray<NSString *> *diagParts = [NSMutableArray array];
    if (detail.length) [diagParts addObject:detail];
    NSString *tech = recon ? [recon techniqueDetailForUCI:uci] : @"";
    if (tech.length) [diagParts addObject:tech];
    if (extraDetail.length) [diagParts addObject:extraDetail];
    NSString *diagDetail = [diagParts componentsJoinedByString:@" · "];

    int from = 0, to = 0; char promo = 0;
    NSString *text = [NSString stringWithFormat:@"%@ %@", CH44HintPieceSymbol(piece), uci ?: @"?"];
    BOOL parsed = CH44ParseUCI5(uci, &from, &to, &promo);
    if (parsed) {
        NSString *fromStr = [uci substringWithRange:NSMakeRange(0, 2)];
        NSString *toStr = [uci substringWithRange:NSMakeRange(2, 2)];
        text = [NSString stringWithFormat:@"%@ %@→%@", CH44HintPieceSymbol(piece), fromStr, toStr];
        if (promo) {
            char pp = piece ? (isupper((unsigned char)piece) ? toupper((unsigned char)promo) : promo) : promo;
            text = [text stringByAppendingFormat:@"=%@", CH44HintPieceSymbol(pp)];
        }
    }
    if ([detail containsString:@"CHECKMATE"]) text = [text stringByAppendingString:@" 🏆"];
    else if (brilliant) text = [text stringByAppendingString:@" !!"];
    else if (great) text = [text stringByAppendingString:@" !"];
    else if (gambitShort.length) text = [text stringByAppendingString:[NSString stringWithFormat:@" ⚔%@", gambitShort]];
    else if (aggressive) text = [text stringByAppendingString:@" ⚔"];
    self.hintLabel.font = [UIFont systemFontOfSize:(text.length > 18 ? 12 : 14) weight:UIFontWeightSemibold];
    self.hintLabel.text = text;
    CH44DiagHint = [NSString stringWithFormat:@"hint:%@%@", uci ?: @"?", diagDetail.length ? [@" " stringByAppendingString:diagDetail] : @""];

    if (!parsed || !recon || !self.window) return;
    UIView *src = [recon squareViewAtIndex:from];
    UIView *dst = [recon squareViewAtIndex:to];
    if (!src || !dst) return;
    CGPoint sp = [src convertPoint:CH44BoundsCenter(src) toView:nil];
    sp = [self.window convertPoint:sp fromWindow:nil];
    CGPoint dp = [dst convertPoint:CH44BoundsCenter(dst) toView:nil];
    dp = [self.window convertPoint:dp fromWindow:nil];
    [self.arrowView setFromPoint:sp toPoint:dp knight:CH44IsKnightSquares(from, to) aggressive:brilliant];
}

// Opponent threats (toggleable, v18): red attacker->victim arrows for the
// side-to-move's pieces the opponent can capture next move, recomputed only
// on FEN change (local movegen, no engine search — instant). A mate-in-1
// threat gets brighter/thicker arrows plus a warning in the status line.
- (void)updateThreatsForFEN:(NSString *)fen {
    if (!self.threatSwitch.on || !fen.length) return;
    if ([fen isEqualToString:self.threatFEN]) return;
    if ([self isOpponentTurnInBotGame:fen]) {
        self.threatFEN = [fen copy];
        [self.arrowView clearThreats];
        CH44DiagThreat = nil;
        return;
    }
    self.threatFEN = [fen copy];
    CH44ReconstructedModel *recon = [self.gameObj isKindOfClass:[CH44ReconstructedModel class]] ? (CH44ReconstructedModel *)self.gameObj : nil;
    if (!recon || !self.window) {
        [self.arrowView clearThreats];
        CH44DiagThreat = nil;
        return;
    }
    // v18 screenshot style: a red arrow from EACH threatening opponent
    // piece to the friendly piece it attacks (not just a ring on the victim).
    NSMutableArray<NSArray<NSNumber *> *> *pairs = [[recon threatCapturePairs] mutableCopy];
    NSString *mate = [recon opponentMateThreatUCI];
    if (mate.length) {
        int mFrom = 0, mTo = 0; char mPromo = 0;
        if (CH44ParseUCI5(mate, &mFrom, &mTo, &mPromo)) {
            BOOL hasMatePair = NO;
            for (NSArray<NSNumber *> *pr in pairs) {
                if ([pr[0] intValue] == mFrom && [pr[1] intValue] == mTo) { hasMatePair = YES; break; }
            }
            if (!hasMatePair) [pairs insertObject:@[@(mFrom), @(mTo)] atIndex:0];
        }
    }
    NSMutableArray<NSArray<NSValue *> *> *arrows = [NSMutableArray array];
    for (NSArray<NSNumber *> *pr in pairs) {
        if (arrows.count >= 24) break; // layer pool cap; pairs are pre-sorted by victim value
        int fi = [pr[0] intValue], ti = [pr[1] intValue];
        UIView *src = [recon squareViewAtIndex:fi];
        UIView *dst = [recon squareViewAtIndex:ti];
        if (!src || !dst) continue;
        CGPoint sp = [src convertPoint:CH44BoundsCenter(src) toView:nil];
        sp = [self.window convertPoint:sp fromWindow:nil];
        CGPoint dp = [dst convertPoint:CH44BoundsCenter(dst) toView:nil];
        dp = [self.window convertPoint:dp fromWindow:nil];
        [arrows addObject:@[[NSValue valueWithCGPoint:sp], [NSValue valueWithCGPoint:dp], @(CH44IsKnightSquares(fi, ti))]];
    }
    [self.arrowView setThreatArrows:arrows mateThreat:mate.length > 0];
    if (mate.length) {
        CH44DiagThreat = [NSString stringWithFormat:@"threat: ⚠ opponent mates in 1: %@", mate];
    } else {
        NSArray<NSNumber *> *squares = [recon threatenedSquares];
        if (squares.count) {
            NSMutableArray<NSString *> *names = [NSMutableArray array];
            for (NSNumber *n in squares) {
                if (names.count >= 4) break;
                int idx = n.intValue;
                [names addObject:[NSString stringWithFormat:@"%@%c%c", CH44HintPieceSymbol([recon pieceAtSquareIndex:idx]), 'a' + idx % 8, '1' + idx / 8]];
            }
            CH44DiagThreat = [NSString stringWithFormat:@"threat: hangs %@ (%lu)", [names componentsJoinedByString:@" "], (unsigned long)squares.count];
        } else {
            CH44DiagThreat = nil;
        }
    }
}


@end

// ---------------------------------------------------------------------------
// Entry point: install once the app's UI exists (classes are registered by
// dyld before this constructor runs; windows appear shortly after launch).
// ---------------------------------------------------------------------------

__attribute__((constructor))
static void CH44TweakEntry(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        __block int attempts = 0;
        __block void (^attempt)(void);
        attempt = ^{
            // Wait for the app's own window (scene exists by then), not just
            // any window — in LiveContainer the host's windows exist from
            // the start, before the guest scene is ready.
            BOOL ready = NO;
            for (UIWindow *w in UIApplication.sharedApplication.windows) {
                if (w.windowLevel == UIWindowLevelNormal) { ready = YES; break; }
            }
            if (ready) {
                [[CH44Manager sharedManager] install];
            } else if (++attempts < 120) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), attempt);
            }
        };
        attempt();
    });
}
