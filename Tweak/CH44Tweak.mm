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
        if ([obj respondsToSelector:flipped]) {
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
// is not reac