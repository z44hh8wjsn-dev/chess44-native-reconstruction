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
#import <objc/message.h>
#import <objc/runtime.h>
#import <string.h>
#import <ctype.h>
#import <stdlib.h>

#import "SFUCIClient.h"
#import "StockfishAIController.h"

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

- (NSString *)sf_fenForCurrentPosition {
    return CH44FENFromObject(_game);
}

- (BOOL)sf_whiteToMove {
    if ([_game respondsToSelector:NSSelectorFromString(@"whiteToMove")]) {
        return CH44BoolCall(_game, NSSelectorFromString(@"whiteToMove"));
    }
    NSArray *p = [CH44FENFromObject(_game) componentsSeparatedByString:@" "];
    return p.count > 1 && [p[1] isEqualToString:@"w"];
}

- (BOOL)sf_blackToMove {
    if ([_game respondsToSelector:NSSelectorFromString(@"blackToMove")]) {
        return CH44BoolCall(_game, NSSelectorFromString(@"blackToMove"));
    }
    NSArray *p = [CH44FENFromObject(_game) componentsSeparatedByString:@" "];
    return p.count > 1 && [p[1] isEqualToString:@"b"];
}

- (BOOL)sf_hasLegalMoves {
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
    return CH44LegalMovesFromObject(_game);
}

- (BOOL)sf_isValidMoveFromRank:(char)sourceRank file:(char)sourceFile
                      destRank:(char)destRank   file:(char)destFile {
    id g = _game;
    if (!g) return NO;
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
    if (CH44FENFromObject(obj) &&
        (CH44LegalMovesFromObject(obj) != nil || CH44HasUCIApply(obj) ||
         [obj respondsToSelector:NSSelectorFromString(@"allLegalMoves")])) {
        return obj;
    }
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
            id val = object_getIvar(obj, iv);
            if (!val) continue;
            @try {
                if (gameCls && [val isKindOfClass:gameCls]) return val;
                if (CH44FENFromObject(val)) return val;
            } @catch (id e) { continue; }
        }
        free(ivars);
        cls = class_getSuperclass(cls);
    }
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
    return nil;
}

static id CH44GameInResponderChain(id start) {
    id r = start;
    BOOL first = YES;
    while (r) {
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
        first = NO;
        r = [r nextResponder];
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
    for (UIViewController *child in vc.childViewControllers) CH44CollectViewControllers(child, out);
    if (vc.presentedViewController) CH44CollectViewControllers(vc.presentedViewController, out);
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
    return parts.count ? [parts componentsJoinedByString:@" "] : @"-";
}

static id CH44FindBoardView(void) {
    Class boardCls = NSClassFromString(@"CHBoardView");
    Class gameVCCls = NSClassFromString(@"CHGameViewController");
    CH44DiagWindows = CH44DiagViews = CH44DiagExact = 0;
    CH44DiagBoardNamed = CH44DiagGameChains = CH44DiagGameVCs = 0;
    CH44DiagBoardClasses = nil;
    CH44DiagVCClasses = nil;
    CH44DiagExtra = nil;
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
    CH44DiagExtra = CH44BuildExtraDiag(all, vcs);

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

    // Pass 1 (hard guard): live-protocol conformance or any known
    // live/daily/legacy controller ANYWHERE in the chain -> online,
    // regardless of any offline-looking screen nearer the board.
    id r = board;
    while (r) {
        if ((liveProto && [r conformsToProtocol:liveProto]) ||
            CH44IsKind(r, liveCls) || CH44IsKind(r, dailyCls) || CH44IsKind(r, legacyCls)) {
            if (detailOut) *detailOut = @"Online game detected — AI refused.";
            return SFGameContextOnlineLiveOrDaily;
        }
        r = [r nextResponder];
    }

    // Pass 2: positively identified offline screens.
    BOOL sawGenericGameVC = NO;
    r = board;
    while (r) {
        if (CH44IsKind(r, analysisCls)) {
            if (detailOut) *detailOut = @"Analysis board (offline).";
            return SFGameContextAnalysisBoard;
        }
        if (CH44IsKind(r, passPlayCls)) {
            if (detailOut) *detailOut = @"Pass & Play (offline).";
            return SFGameContextPassAndPlay;
        }
        if (CH44IsKind(r, analyzableCls)) {
            if (detailOut) *detailOut = @"Play vs Computer (offline).";
            return SFGameContextVsComputerOffline;
        }
        // Coach/lesson screens (e.g. play vs Zach) are offline content
        // games; pass 1 above has already excluded any live context.
        NSString *clsName = NSStringFromClass([r class]);
        if ([clsName localizedCaseInsensitiveContainsString:@"playbot"]) {
            if (detailOut) *detailOut = @"Bot game (offline).";
            return SFGameContextVsComputerOffline;
        }
        if ([clsName localizedCaseInsensitiveContainsString:@"coach"] ||
            [clsName localizedCaseInsensitiveContainsString:@"lesson"]) {
            if (detailOut) *detailOut = @"Coach/lesson game (offline).";
            return SFGameContextVsComputerOffline;
        }
        if (CH44IsKind(r, gameVCCls)) sawGenericGameVC = YES;
        r = [r nextResponder];
    }
    if (sawGenericGameVC) {
        if (detailOut) *detailOut = @"Game screen (offline; full-chain live scan passed).";
        return SFGameContextVsComputerOffline;
    }
    if (detailOut) *detailOut = @"Unknown context — AI refused (fail-closed).";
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
// Manager: menu UI + polling lifecycle.
// ---------------------------------------------------------------------------

@interface CH44Manager : NSObject
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UISwitch *enableSwitch;
@property (nonatomic, strong) CH44GlassSegmentedControl *colorSeg;
@property (nonatomic, strong) CH44GlassSegmentedControl *strengthSeg;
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
@property (nonatomic, assign) CGPoint dragStartCenter;
@property (nonatomic, assign) CGPoint dragStartLocation;
@property (nonatomic, assign) BOOL dragMoved;
@property (nonatomic, assign) BOOL panelOpen;
@property (nonatomic, assign) CGPoint panelRestCenter;

+ (instancetype)sharedManager;
- (void)install;
- (void)poll;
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

    // Floating menu button: liquid-glass circle, press/drag springs.
    UIButton *floatBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    floatBtn.frame = CGRectMake(bounds.size.width - 84, bounds.size.height - 196, 58, 58);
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
    btnWash.backgroundColor = [[UIColor systemGreenColor] colorWithAlphaComponent:0.35];
    [btnGlass addSubview:btnWash];
    [btnGlass addSubview:CH44SheenView(btnGlass.bounds)];
    [floatBtn addSubview:btnGlass];
    [floatBtn sendSubviewToBack:btnGlass];
    [floatBtn setTitle:@"AI" forState:UIControlStateNormal];
    [floatBtn setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    floatBtn.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    [floatBtn addTarget:self action:@selector(buttonPressed) forControlEvents:UIControlEventTouchDown];
    [floatBtn addTarget:self action:@selector(floatButtonTapped) forControlEvents:UIControlEventTouchUpInside];
    [floatBtn addTarget:self action:@selector(buttonReleased) forControlEvents:UIControlEventTouchUpOutside];
    [floatBtn addTarget:self action:@selector(buttonReleased) forControlEvents:UIControlEventTouchCancel];
    self.floatButton = floatBtn;
    [root addSubview:floatBtn];
    UIPanGestureRecognizer *buttonPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDrag:)];
    [floatBtn addGestureRecognizer:buttonPan];

    // Panel: liquid-glass card — thin-material blur, grey wash, diagonal
    // sheen, hairline border; shadow lives on the outer view, content is
    // clipped by an inner container.
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(12, 90, bounds.size.width - 24, 496)];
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
    title.text = @"Chess44 AI v8";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textColor = [UIColor labelColor];
    [clip addSubview:title];

    UILabel *subtitle = [[UILabel alloc] initWithFrame:CGRectMake(20, 42, pw - 40, 18)];
    subtitle.text = @"Offline only · Stockfish";
    subtitle.font = [UIFont systemFontOfSize:12];
    subtitle.textColor = [UIColor secondaryLabelColor];
    [clip addSubview:subtitle];

    CH44Divider(clip, 68, pw);

    UILabel *enableLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 78, 160, 32)];
    enableLabel.text = @"Enable AI";
    enableLabel.font = [UIFont systemFontOfSize:16];
    enableLabel.textColor = [UIColor labelColor];
    [clip addSubview:enableLabel];

    self.enableSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(pw - 70, 78, 54, 32)];
    self.enableSwitch.on = NO;
    self.enableSwitch.onTintColor = [UIColor systemGreenColor];
    [self.enableSwitch addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    [clip addSubview:self.enableSwitch];

    CH44Divider(clip, 122, pw);

    UILabel *colorLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 132, pw - 40, 18)];
    colorLabel.text = @"AI plays";
    colorLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    colorLabel.textColor = [UIColor secondaryLabelColor];
    [clip addSubview:colorLabel];

    self.colorSeg = [[CH44GlassSegmentedControl alloc] initWithTitles:@[@"Black", @"White", @"Both"]];
    self.colorSeg.frame = CGRectMake(20, 154, pw - 40, 40);
    [self.colorSeg setSelectedIndex:0 animated:NO notify:NO];
    __weak CH44Manager *weakSelf = self;
    self.colorSeg.onSelect = ^(NSInteger idx) { (void)idx; [weakSelf settingsChanged]; };
    [clip addSubview:self.colorSeg];

    UILabel *strengthLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 206, pw - 40, 18)];
    strengthLabel.text = @"Strength";
    strengthLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    strengthLabel.textColor = [UIColor secondaryLabelColor];
    [clip addSubview:strengthLabel];

    self.strengthSeg = [[CH44GlassSegmentedControl alloc] initWithTitles:@[@"Casual", @"Normal", @"Strong"]];
    self.strengthSeg.frame = CGRectMake(20, 228, pw - 40, 40);
    [self.strengthSeg setSelectedIndex:1 animated:NO notify:NO];
    self.strengthSeg.onSelect = ^(NSInteger idx) { (void)idx; [weakSelf settingsChanged]; };
    [clip addSubview:self.strengthSeg];

    CH44Divider(clip, 280, pw);

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 290, pw - 40, 196)];
    self.statusLabel.font = [UIFont systemFontOfSize:12];
    self.statusLabel.textColor = [UIColor secondaryLabelColor];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.text = @"Open an offline game, enable AI, and play your move.";
    [clip addSubview:self.statusLabel];

    // Become visible, then hand key-window status back to the app window.
    [window makeKeyAndVisible];
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w != window && w.windowLevel == UIWindowLevelNormal) { [w makeKeyWindow]; break; }
    }

    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.4 target:self selector:@selector(poll) userInfo:nil repeats:YES];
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
        // Morph: spring out of the button into the panel, settle at rest.
        CGPoint target = self.panelRestCenter;
        if (CGPointEqualToPoint(target, CGPointZero)) target = panel.center;
        panel.hidden = NO;
        panel.center = btn.center;
        panel.transform = CGAffineTransformMakeScale(0.82, 0.82);
        panel.alpha = 0;
        [UIView animateWithDuration:0.55 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.6
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            panel.center = target;
            panel.transform = CGAffineTransformIdentity;
            panel.alpha = 1;
            btn.alpha = 0.45;
            btn.transform = CGAffineTransformMakeScale(0.85, 0.85);
        } completion:nil];
    } else {
        // Morph back: shrink into the button, fade out, restore.
        CGPoint btnCenter = btn.center;
        [UIView animateWithDuration:0.32 delay:0 options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            panel.center = btnCenter;
            panel.transform = CGAffineTransformMakeScale(0.82, 0.82);
            panel.alpha = 0;
            btn.alpha = 1;
            btn.transform = CGAffineTransformIdentity;
        } completion:^(BOOL finished) {
            (void)finished;
            panel.hidden = YES;
            panel.transform = CGAffineTransformIdentity;
            panel.alpha = 1;
            panel.center = self.panelRestCenter;
        }];
    }
}

- (void)teardownController {
    if (self.controller) {
        [self.controller cancelPendingMove];
        [self.controller terminateEngine];
        self.controller = nil;
    }
    self.adapter = nil;
    self.engineStarted = NO;
    self.lastFEN = nil;
    if (self.boardView) CH44SetAllowUser(self.boardView, YES, YES);
}

- (SFColorOptions)selectedAIColors {
    SFColorOptions colors;
    switch (self.colorSeg.selectedIndex) {
        case 1: colors = SFColorOptionWhite; break;
        case 2: colors = (SFColorOptionWhite | SFColorOptionBlack); break;
        default: colors = SFColorOptionBlack; break;
    }
    // In a vs-Computer game the human plays the other side; "Both" would
    // mean the engine also moves for the human — restrict to Black there.
    if (self.context == SFGameContextVsComputerOffline && colors == (SFColorOptionWhite | SFColorOptionBlack)) {
        colors = SFColorOptionBlack;
    }
    return colors;
}

- (void)applySettingsToController {
    if (!self.controller) return;
    self.controller.aiColors = [self selectedAIColors];
    switch (self.strengthSeg.selectedIndex) {
        case 0:
            self.controller.options.depth = 6; self.controller.options.skillLevel = 10;
            self.controller.options.movetimeMs = 300; break;
        case 2:
            self.controller.options.depth = 16; self.controller.options.skillLevel = 20;
            self.controller.options.movetimeMs = 1500; break;
        default:
            self.controller.options.depth = 12; self.controller.options.skillLevel = 20;
            self.controller.options.movetimeMs = 800; break;
    }
    self.controller.options.searchTimeoutSeconds = 20;
    self.controller.options.moveDelaySeconds = 0.35;
    if (self.enableSwitch.on && self.boardView) {
        SFColorOptions colors = self.controller.aiColors;
        CH44SetAllowUser(self.boardView,
                         !(colors & SFColorOptionWhite),
                         !(colors & SFColorOptionBlack));
    }
}

- (void)settingsChanged {
    if (!self.enableSwitch.on) {
        if (self.controller) [self.controller cancelPendingMove];
        if (self.boardView) CH44SetAllowUser(self.boardView, YES, YES);
        [self setStatus:@"AI disabled."];
        return;
    }
    [self applySettingsToController];
    self.lastFEN = nil; // force a fresh notify on next poll
    [self poll];
}

- (void)setStatus:(NSString *)text {
    if (![self.statusLabel.text isEqualToString:text]) self.statusLabel.text = text;
}

- (void)poll {
    id board = CH44FindBoardView();
    if (!board) {
        if (self.controller || self.gameObj) [self teardownController];
        self.boardView = nil; self.gameObj = nil;
        [self setStatus:[NSString stringWithFormat:@"No game board found. v8 diag w=%d views=%d exact=%d boardNamed=%d gameChains=%d gameVCs=%d\nboard: %@\nvc: %@\n%@",
                         CH44DiagWindows, CH44DiagViews, CH44DiagExact, CH44DiagBoardNamed, CH44DiagGameChains, CH44DiagGameVCs,
                         CH44DiagBoardClasses ?: @"-", CH44DiagVCClasses ?: @"-", CH44DiagExtra ?: @"-"]];
        return;
    }
    self.boardView = board;
    id game = CH44GameInResponderChain(board);
    if (!game) {
        [self setStatus:[NSString stringWithFormat:@"Board found, game model unavailable. v8 diag w=%d views=%d exact=%d boardNamed=%d gameChains=%d gameVCs=%d\nboard: %@\nvc: %@\n%@",
                         CH44DiagWindows, CH44DiagViews, CH44DiagExact, CH44DiagBoardNamed, CH44DiagGameChains, CH44DiagGameVCs,
                         CH44DiagBoardClasses ?: @"-", CH44DiagVCClasses ?: @"-", CH44DiagExtra ?: @"-"]];
        return;
    }

    if (game != self.gameObj) {
        // New game (or new screen): rebuild adapter+controller for its context.
        [self teardownController];
        self.gameObj = game;
        NSString *detail = nil;
        self.context = CH44ContextForBoard(board, &detail);
        self.contextDetail = detail;
        if (self.context == SFGameContextOnlineLiveOrDaily || self.context == SFGameContextUnknown) {
            [self setStatus:[NSString stringWithFormat:@"%@\nAI is only available offline.", detail ?: @"Unsupported context."]];
            return;
        }
        self.adapter = [[CH44GameAdapter alloc] initWithGame:game];
        self.controller = [[StockfishAIController alloc] initWithGameModel:self.adapter context:self.context];
        [self applySettingsToController];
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

    if (!self.enableSwitch.on || !self.controller) return;

    SFColorOptions colors = self.controller.aiColors;
    CH44SetAllowUser(board, !(colors & SFColorOptionWhite), !(colors & SFColorOptionBlack));

    NSString *fen = [self.adapter sf_fenForCurrentPosition];
    if (fen.length > 0 && ![fen isEqualToString:self.lastFEN]) {
        self.lastFEN = fen;
        [self.controller notifyPositionChanged];
    }
    NSString *rej = self.controller.lastRejectionReason;
    NSString *state = self.controller.isSearchInFlight ? @"Engine thinking…" : (self.engineStarted ? @"Ready." : @"Starting engine…");
    [self setStatus:[NSString stringWithFormat:@"%@\n%@%@", self.contextDetail ?: @"", state, rej ? [NSString stringWithFormat:@"\n%@", rej] : @""]];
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
