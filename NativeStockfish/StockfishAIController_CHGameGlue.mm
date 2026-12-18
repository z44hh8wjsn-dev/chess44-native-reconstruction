// StockfishAIController_CHGameGlue.mm — TEMPLATE, compile only inside the
// original Chess.com app target.
//
// PURPOSE: binds StockfishAIController to the real CHGame/CHBoardView using
// ONLY selectors recovered from the IPA (Chess.h line refs below). It is
// written against forward-declared app classes — in the original project,
// replace the REPLACE-WITH-APP-HEADER imports with the project's real
// CHGame/CHBoardView headers and delete the forward declarations.
//
// The recovered header (native/Chess/Chess.h) is REFERENCE ONLY: it was
// machine-generated from Mach-O metadata and must never be compiled as the
// app's own header. Points the recovery could not resolve are marked
// MISSING-IN-RECOVERY and must be completed against the project's real enum
// definitions (see NATIVE_INVESTIGATION.md §5/§7).
//
// COMPILE STATUS: not compiled (no original project / no Mac in the
// assembling environment). Logic is complete; the marked points are the
// only places project-specific knowledge is required.

#import <Foundation/Foundation.h>
#import "StockfishAIController.h"

// ---------------------------------------------------------------------------
// REPLACE-WITH-APP-HEADER: import the project's real declarations, e.g.
//   #import "CHGame.h"        // provides @interface CHGame (Chess.h:5426)
//   #import "CHBoardView.h"   // provides @interface CHBoardView (:4163)
//   #import "CHMoveSourceDestination.h" // (:10456)
// Until then, forward declarations keep this file self-describing:
@class CHGame;
@class CHBoardView;
@class CHMoveSourceDestination;
// ---------------------------------------------------------------------------

@interface SFCHGameModelAdapter : NSObject <SFGameModel>
@property (nonatomic, weak) CHGame *game;   // CHBoardView.chessGame (Chess.h:4234)
- (instancetype)initWithGame:(CHGame *)game;
@end

@implementation SFCHGameModelAdapter

- (instancetype)initWithGame:(CHGame *)game {
    if (self = [super init]) _game = game;
    return self;
}

- (NSString *)sf_fenForCurrentPosition {
    CHGame *g = _game;
    if (!g || ![g respondsToSelector:@selector(fenForCurrentPosition:flipped:)]) return nil;
    // Recovered: - (id) fenForCurrentPosition:flipped: (Chess.h:5509). The
    // `id` return is an NSString FEN (all callers treat it as such); the cast
    // is the single recovery-uncertain point in this method — verify the
    // project's real return type when dropping in the real header.
    id fen = [g fenForCurrentPosition:NO flipped:NO];
    return [fen isKindOfClass:[NSString class]] ? (NSString *)fen : nil;
}

- (BOOL)sf_whiteToMove {
    // Recovered: - (BOOL) whiteToMove (Chess.h:5528).
    return _game && [_game respondsToSelector:@selector(whiteToMove)] && [_game whiteToMove];
}

- (BOOL)sf_blackToMove {
    // Recovered: - (BOOL) blackToMove (Chess.h:5529).
    return _game && [_game respondsToSelector:@selector(blackToMove)] && [_game blackToMove];
}

- (BOOL)sf_hasLegalMoves {
    // Recovered: - (BOOL) hasLegalMoves (Chess.h:5513).
    return _game && [_game respondsToSelector:@selector(hasLegalMoves)] && [_game hasLegalMoves];
}

- (BOOL)sf_isGameOver {
    // MISSING-IN-RECOVERY: [CHGame result] (Chess.h:5527) returns NSInteger
    // whose enum values (ongoing / white-wins / black-wins / draw / …) exist
    // only in the missing implementation source. REQUIRED PROJECT STEP:
    // replace this fallback with the real mapping, e.g.
    //   return [_game result] != CHGameResultOngoing;   // (name per real header)
    // Fallback below is conservative for move-making purposes: a position
    // with no legal moves is over for AI purposes (mate or stalemate).
    return ![self sf_hasLegalMoves];
}

- (NSArray<NSString *> *)sf_allLegalMovesLAN {
    CHGame *g = _game;
    if (!g || ![g respondsToSelector:@selector(allLegalMoves)]) return nil;
    // Recovered: - (id) allLegalMoves (Chess.h:5514). Element type UNKNOWN in
    // recovery. Return the array only if every element is an NSString;
    // otherwise nil -> controller falls back to the char-API self-check.
    id moves = [g allLegalMoves];
    if (![moves isKindOfClass:[NSArray class]]) return nil;
    for (id m in (NSArray *)moves) {
        if (![m isKindOfClass:[NSString class]]) return nil;
    }
    return (NSArray<NSString *> *)moves;
}

- (BOOL)sf_isValidMoveFromRank:(char)sourceRank file:(char)sourceFile
                      destRank:(char)destRank   file:(char)destFile {
    // Recovered: - (BOOL) isValidMoveFromSourceRank:SourceFile:DestRank:DestFile:
    // (Chess.h:5519), all arguments char. Basis is resolved by the controller.
    CHGame *g = _game;
    if (!g || ![g respondsToSelector:@selector(isValidMoveFromSourceRank:SourceFile:DestRank:DestFile:)]) return NO;
    return [g isValidMoveFromSourceRank:sourceRank SourceFile:sourceFile DestRank:destRank DestFile:destFile];
}

- (BOOL)sf_applyMoveFromRank:(char)sourceRank file:(char)sourceFile
                    destRank:(char)destRank   file:(char)destFile
               promotedPiece:(char)promotedPiece {
    CHGame *g = _game;
    if (!g) return NO;
    // Preferred recovered path: build the move object and use the model's
    // validating, animated apply:
    //   CHMoveSourceDestination initSR:SF:DR:DF:PP: (Chess.h:10476)
    //   -[CHGame playSourceDestinationMove:validateMove:animated:nonFatalCode:] (Chess.h:5537)
    // MISSING-IN-RECOVERY: the promotion char convention (UCI letter vs
    // internal piece char) must be confirmed against the real headers; the
    // controller passes the UCI letter ('q','r','b','n') or 0. The model's
    // validateMove:YES + BOOL result make a wrong convention fail closed
    // (move rejected, logged) rather than corrupting the game.
    if ([g respondsToSelector:@selector(playSourceDestinationMove:validateMove:animated:nonFatalCode:)] &&
        [CHMoveSourceDestination instancesRespondToSelector:@selector(initSR:SF:DR:DF:PP:)]) {
        CHMoveSourceDestination *move =
            [[CHMoveSourceDestination alloc] initSR:sourceRank SF:sourceFile DR:destRank DF:destFile PP:promotedPiece];
        return [g playSourceDestinationMove:move validateMove:YES animated:YES nonFatalCode:0];
    }
    // Fallback recovered path (Chess.h:5520) — used only if the object path
    // is unavailable in the project's headers:
    //   - (BOOL) makeMoveFromSourceRank:…:DestFile:PromotingPiece:Animated:
    if ([g respondsToSelector:@selector(makeMoveFromSourceRank:SourceFile:DestRank:DestFile:PromotingPiece:Animated:)]) {
        return [g makeMoveFromSourceRank:sourceRank SourceFile:sourceFile DestRank:destRank DestFile:destFile
                         PromotingPiece:promotedPiece Animated:YES];
    }
    return NO;
}

@end

// ---------------------------------------------------------------------------
// Attachment factory + board-flag management.
//
// Human-input replacement = clearing CHBoardView's allow-user flags for the
// AI's color(s) (recovered properties allowUserToMakeWhiteMoves /
// allowUserToMakeBlackMoves, Chess.h:4287-4288). Nothing else on screen
// changes: the same CHBoardView animates/sounds every applied move.
// ---------------------------------------------------------------------------

@interface StockfishAIController (SFCHGameGlue)
/// Create a controller for `board` (must expose `chessGame`, Chess.h:4234)
/// owned by `owner` (the owning view controller, used only for the online
/// guard). Returns nil — and attaches nothing — if `owner` conforms to
/// CHLiveChessClientDelegate (online live/daily flows) or the board/game is
/// unavailable. The caller keeps a strong reference to the controller.
+ (nullable StockfishAIController *)sf_controllerForBoardView:(CHBoardView *)board
                                                         owner:(id)owner
                                                     context:(SFGameContext)context;
/// Clear/set the board's allow-user flags for the controller's AI colors.
/// Call with enabled=NO on attach (glue) and enabled=YES on detach/teardown.
- (void)sf_setBoardHumanInputEnabled:(BOOL)enabled boardView:(CHBoardView *)board;
@end

@implementation StockfishAIController (SFCHGameGlue)

+ (StockfishAIController *)sf_controllerForBoardView:(CHBoardView *)board
                                                owner:(id)owner
                                            context:(SFGameContext)context {
    if (!board) return nil;

    // Hard online guard (second layer; the controller's context check is the
    // first). Any owner conforming to CHLiveChessClientDelegate is an online
    // game (verified conformers in Chess.h: CHLiveGameViewController :6159,
    // CHDailyGameViewController :2890, CHLegacyRCNGameViewController :1338,
    // Chess.TabBarCoordinator :26137, Chess.CreateChallengeViewModel :28268…).
    // Protocol lookup by name string: the recovered protocol declaration is
    // empty (Chess.h:92914/:94238) but the protocol object exists at runtime.
    Protocol *liveProto = NSProtocolFromString(@"CHLiveChessClientDelegate");
    if (liveProto && [owner conformsToProtocol:liveProto]) {
        return nil;
    }
    if (context == SFGameContextOnlineLiveOrDaily || context == SFGameContextUnknown) {
        return nil;
    }

    // CHBoardView.chessGame (Chess.h:4234) — guarded for header drift.
    CHGame *game = nil;
    if ([board respondsToSelector:@selector(chessGame)]) {
        id g = [board chessGame];
        if ([g isKindOfClass:NSClassFromString(@"CHGame")]) game = (CHGame *)g;
    }
    if (!game) return nil;

    SFCHGameModelAdapter *adapter = [[SFCHGameModelAdapter alloc] initWithGame:game];
    return [[StockfishAIController alloc] initWithGameModel:adapter context:context];
}

- (void)sf_setBoardHumanInputEnabled:(BOOL)enabled boardView:(CHBoardView *)board {
    if (!board) return;
    // Recovered setter names from the property declarations (Chess.h:4287-4288).
    if ((_aiColors & SFColorOptionWhite) && [board respondsToSelector:@selector(setAllowUserToMakeWhiteMoves:)]) {
        [board setAllowUserToMakeWhiteMoves:enabled];
    }
    if ((_aiColors & SFColorOptionBlack) && [board respondsToSelector:@selector(setAllowUserToMakeBlackMoves:)]) {
        [board setAllowUserToMakeBlackMoves:enabled];
    }
}

@end
