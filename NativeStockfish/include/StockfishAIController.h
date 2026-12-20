#ifndef StockfishAIController_h
#define StockfishAIController_h

#import <Foundation/Foundation.h>
#import "SFUCIClient.h"

NS_ASSUME_NONNULL_BEGIN

/// Where the AI is allowed to play. Supplied by glue from the actual owning
/// view-controller type. Anything other than the three offline contexts —
/// including `SFGameContextUnknown` — refuses every search. Online live/daily
/// controllers (those conforming to CHLiveChessClientDelegate in the recovered
/// Chess.com headers: CHLiveGameViewController, CHDailyGameViewController,
/// CHLegacyRCNGameViewController, …) must be mapped to
/// SFGameContextOnlineLiveOrDaily by glue; see StockfishAIController_CHGameGlue.
typedef NS_ENUM(NSInteger, SFGameContext) {
    SFGameContextUnknown = 0,
    SFGameContextVsComputerOffline,   // play vs computer, offline (eligible)
    SFGameContextPassAndPlay,         // two humans one device; either seat may be AI (eligible)
    SFGameContextAnalysisBoard,       // analysis board (eligible)
    SFGameContextOnlineLiveOrDaily,   // live/daily/correspondence — hard excluded
};

/// Which sides the AI controls. Both bits set = AI vs AI (pass-and-play).
typedef NS_OPTIONS(NSInteger, SFColorOptions) {
    SFColorOptionNone  = 0,
    SFColorOptionWhite = 1 << 0,
    SFColorOptionBlack = 1 << 1,
};

/// The model surface the controller needs, written against the recovered
/// `CHGame` selectors (Chess.h line refs in StockfishAIController_CHGameGlue.mm).
/// The glue adapter maps each requirement to the real CHGame call. Types that
/// the recovery could not resolve (returning `id`, char encodings, enum values)
/// are resolved by glue and/or by the controller's runtime self-checks — the
/// controller itself never guesses at an unrecovered encoding.
@protocol SFGameModel <NSObject>
@required

/// Current position as FEN, from [CHGame fenForCurrentPosition:flipped:] (Chess.h:5509).
- (nullable NSString *)sf_fenForCurrentPosition;

/// Side to move, via [CHGame whiteToMove] / [CHGame blackToMove] (Chess.h:5528-5529).
/// (Used instead of the raw playerToMove NSInteger, whose enum values are
/// not recoverable from the headers.)
- (BOOL)sf_whiteToMove;
- (BOOL)sf_blackToMove;

/// [CHGame hasLegalMoves] (Chess.h:5513).
- (BOOL)sf_hasLegalMoves;

/// Glue-mapped game-over test. The raw [CHGame result] (Chess.h:5527) enum
/// values are UNKNOWN in recovery; glue must map with the project's real enum.
/// Default template implementation: !hasLegalMoves.
- (BOOL)sf_isGameOver;

/// LAN strings of all legal moves from [CHGame allLegalMoves] (Chess.h:5514),
/// or nil if the elements are not LAN strings (element type is UNKNOWN in
/// recovery). When non-nil, the controller validates UCI moves against this
/// set before using the char API at all.
- (nullable NSArray<NSString *> *)sf_allLegalMovesLAN;

/// [CHGame isValidMoveFromSourceRank:SourceFile:DestRank:DestFile:] (Chess.h:5519).
/// Rank/file char basis is UNKNOWN in recovery; the controller runtime-probes
/// candidate bases through this method and fails closed if none validates.
- (BOOL)sf_isValidMoveFromRank:(char)sourceRank file:(char)sourceFile
                      destRank:(char)destRank   file:(char)destFile;

/// Apply+animate a move through the existing model path:
/// CHMoveSourceDestination (initSR:SF:DR:DF:PP:, Chess.h:10476) passed to
/// [CHGame playSourceDestinationMove:validateMove:YES animated:YES
/// nonFatalCode:…] (Chess.h:5537). Returns the model's BOOL result.
/// Promotion char: UCI letter ('q','r','b','n') or 0 for non-promotions —
/// glue confirms the model's promotion-char convention against its real headers.
- (BOOL)sf_applyMoveFromRank:(char)sourceRank file:(char)sourceFile
                    destRank:(char)destRank   file:(char)destFile
               promotedPiece:(char)promotedPiece;

@end

/// Tunables for the AI player. Depth/movetime/skill map onto SFUCIOptions.
@interface SFControllerOptions : NSObject
@property (nonatomic) NSInteger depth;          // 0 = use movetimeMs
@property (nonatomic) NSInteger movetimeMs;     // default 1000
@property (nonatomic) NSInteger skillLevel;     // 0...20, default 20
@property (nonatomic) BOOL limitStrength;       // default NO
@property (nonatomic) NSInteger elo;            // used when limitStrength
@property (nonatomic) NSInteger threads;        // default 1
@property (nonatomic) NSInteger hashMB;         // default 16
/// Client-side ceiling for one search before it is stopped + drained. Default 15s.
@property (nonatomic) NSTimeInterval searchTimeoutSeconds;
/// Pause between receiving the engine move and applying it (watchability). Default 0.35s.
@property (nonatomic) NSTimeInterval moveDelaySeconds;
@end

/// AI player controller: replaces human input for the configured color(s) in
/// supported offline contexts by driving the existing game model + board
/// animation path. Attachment protocol:
///
///  1. Glue creates the controller with the mode's real context, sets
///     `aiColors`, and clears the board's allow-user flags for AI colors
///     (CHBoardView.allowUserToMakeWhiteMoves/BlackMoves — recovered
///     properties, Chess.h:4287-4288). That flag flip, not any UI change, is
///     what "replaces the human-controlled player" while preserving the
///     original board/menus/animations/sounds/navigation.
///  2. Glue calls `notifyPositionChanged` after setup and after every applied
///     move (the recovered CHGameDelegate/CHBoardViewDelegate protocols are
///     empty — Chess.h:93231/93249 — so notifications must be forwarded by
///     glue using the project's real headers).
///  3. The controller then, only if it is an AI color's turn in an offline
///     context: snapshots FEN from the model, asks Stockfish, validates the
///     UCI move against the model (legal-set membership, then the char-API
///     self-check), re-verifies the position is unchanged, and applies the
///     move through the model's animated path. For AI-vs-AI it re-triggers
///     itself after applying, until the game ends or it is cancelled.
///
/// Fail-closed everywhere: unknown context, unknown position, invalid move,
/// stale position, or engine error ⇒ no move is applied and
/// `lastRejectionReason` explains why.
@interface StockfishAIController : NSObject

@property (nonatomic, weak, readonly) id<SFGameModel> gameModel;
@property (nonatomic, readonly) SFGameContext context;
/// Sides controlled by the AI. Settable at any time; takes effect on the next notify.
@property (nonatomic) SFColorOptions aiColors;
@property (nonatomic, strong) SFControllerOptions *options;
/// The engine client owned by this controller (started via startEngineWithEvalFilePath:).
@property (nonatomic, strong, readonly) SFUCIClient *engineClient;
/// Human-readable reason for the most recent refusal/failure (diagnostics; never nil after a rejection).
@property (nonatomic, copy, readonly, nullable) NSString *lastRejectionReason;
/// YES while an engine search (or its delayed application) is pending.
@property (nonatomic, readonly, getter=isSearchInFlight) BOOL searchInFlight;

- (instancetype)initWithGameModel:(id<SFGameModel>)gameModel context:(SFGameContext)context;

/// Start the embedded engine. Idempotent (see SFUCIClient).
- (void)startEngineWithEvalFilePath:(nullable NSString *)evalFilePath
                         completion:(void (^)(NSError *_Nullable error))completion;

/// Glue entry point: call after setup and after every move is applied to the model.
/// Safe to call redundantly; ignored while a search is in flight.
- (void)notifyPositionChanged;

/// Abandon any pending AI move (generation-guarded: a late engine reply is dropped).
- (void)cancelPendingMove;

/// Coach/hint analysis: search the current position for the side to move
/// WITHOUT applying anything (the human plays the suggested move).
/// Same hard offline-context guard as gameplay; at most one search (AI or
/// hint) owns the engine at a time — a busy engine completes with
/// SFUCIClientErrorEngineBusy so the caller can retry on the next poll.
/// Completion fires on the main queue; a superseded/cancelled analysis
/// never completes.
- (void)analyzeCurrentPositionWithMovetimeMs:(NSInteger)movetimeMs
                                  completion:(void (^)(NSString *_Nullable bestmoveUCI, NSError *_Nullable error))completion;

/// Brilliant-hunt analysis: like the plain hint analysis but requests
/// `multipv` ranked candidate moves WITH scores (see SFAnalysisCompletion
/// in SFUCIClient.h for candidate keys), so the caller can pick a sound
/// sacrifice that is best/nearly-best. Candidates filtered to legal moves
/// when the model provides them. Same guards and busy error.
- (void)analyzeCurrentPositionWithMultipv:(NSInteger)multipv
                              movetimeMs:(NSInteger)movetimeMs
                              completion:(void (^)(NSString *_Nullable bestmoveUCI, NSArray<NSDictionary<NSString *, id> *> *_Nullable candidates, NSError *_Nullable error))completion;

/// Abandon a pending hint analysis (late reply dropped); gameplay/plain
/// searches already in flight are left running.
- (void)cancelAnalysis;

/// Cancel pending work and terminate the engine.
- (void)terminateEngine;

@end

NS_ASSUME_NONNULL_END

#endif /* StockfishAIController_h */
