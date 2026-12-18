#ifndef SFUCIClient_h
#define SFUCIClient_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Errors produced by SFUCIClient. Domain: @"SFUCIClientErrorDomain".
extern NSString *const SFUCIClientErrorDomain;
typedef NS_ERROR_ENUM(SFUCIClientErrorDomain, SFUCIClientError) {
    SFUCIClientErrorNotStarted = 1,   // startWithEvalFilePath:completion: has not succeeded
    SFUCIClientErrorEngineBusy = 2,   // a search is already in flight (one search at a time)
    SFUCIClientErrorTimeout = 3,      // no bestmove within the requested timeout; search was stopped and its reply drained
    SFUCIClientErrorCancelled = 4,    // stopSearch / terminate interrupted the pending request
    SFUCIClientErrorEngineDied = 5,   // engine output stream closed unexpectedly
    SFUCIClientErrorInvalidFEN = 6,   // FEN string failed the client's lightweight sanity check
};

/// Search-strength options sent to the engine as UCI `setoption`s / `go` limits.
/// Defaults mirror a sane mobile configuration: full skill, depth-limited search.
@interface SFUCIOptions : NSObject

/// UCI "Skill Level" 0...20. Default 20 (full strength). Applied only when > 0 changed from default engine state tracking is skipped: the client sends it on every start.
@property (nonatomic) NSInteger skillLevel;
/// When YES, sends UCI_LimitStrength=true and UCI_Elo.
@property (nonatomic) BOOL limitStrength;
/// UCI_Elo value used when limitStrength is YES. Default 2850 (engine maximum region).
@property (nonatomic) NSInteger elo;
/// UCI "Threads". Default 1. On iOS prefer 1-2; Stockfish's own thread pool handles the rest.
@property (nonatomic) NSInteger threads;
/// UCI "Hash" in MiB. Default 16.
@property (nonatomic) NSInteger hashMB;
/// If > 0, search is `go depth N`. Default 0 = use movetimeMs.
@property (nonatomic) NSInteger depth;
/// Search time in milliseconds, used when depth == 0. Default 1000.
@property (nonatomic) NSInteger movetimeMs;

@end

typedef void (^SFBestMoveCompletion)(NSString *_Nullable bestmoveUCI,
                                     NSString *_Nullable ponderUCI,
                                     NSError *_Nullable error);

/// In-process Stockfish UCI client for iOS.
///
/// iOS applications cannot spawn a helper executable, so this client runs
/// Stockfish's own UCI loop (`Stockfish::UCIEngine::loop()`, Stockfish 19
/// `src/uci.cpp`) on a dedicated thread inside the app process, with the
/// process's stdin/stdout redirected to pipes for the loop's lifetime
/// (original fds are saved and restored on termination — see SFUCIClient.mm).
/// Commands are written to the pipe; engine output lines are read on a reader
/// thread and parsed for `uciok` / `readyok` / `bestmove`.
///
/// Lifecycle contract (mirrors the semantics verified for the earlier adapter):
///  - `startWithEvalFilePath:completion:` is idempotent: concurrent/repeated
///    calls share one startup; it times out loudly instead of hanging.
///  - `stopSearch` sends UCI `stop` only — it never quits the engine. A pending
///    request completes with SFUCIClientErrorCancelled and the engine's late
///    bestmove reply is drained (ignored exactly once), so the next request
///    can never receive a stale move.
///  - `terminate` is the only path that sends `quit`; it is idempotent and the
///    client can be started again afterwards.
///  - At most one search is in flight; a second request fails immediately
///    with SFUCIClientErrorEngineBusy instead of queueing silently.
///  - Every request completion fires exactly once, on the requested queue
///    (main queue by default).
@interface SFUCIClient : NSObject

/// Start the engine thread and perform the UCI handshake (`uci` → `uciok`,
/// options, `isready` → `readyok`). Safe to call repeatedly and concurrently.
/// @param evalFilePath Absolute path to the bundled NNUE net, or nil to let
///        Stockfish use its default net name (`EvalFileDefaultName` in
///        Stockfish's evaluate.h — the file must then sit next to the app
///        executable under that exact name).
/// @param completion   Called on the main queue. error == nil on success.
- (void)startWithEvalFilePath:(nullable NSString *)evalFilePath
                   completion:(void (^)(NSError *_Nullable error))completion;

/// Request a move for an arbitrary FEN (position synchronization is the
/// caller's FEN string; the client sends `position fen <fen>` verbatim).
/// @param timeoutSeconds Upper bound for the search. On expiry the client
///        sends `stop`, drains the late bestmove, and completes with
///        SFUCIClientErrorTimeout. Pass 0 for no client-side timeout
///        (not recommended; engine-side depth/movetime still bounds search).
/// @param completion Exactly-once callback on the main queue.
- (void)requestBestMoveForFEN:(NSString *)fen
                      options:(SFUCIOptions *)options
                       newGame:(BOOL)newGame
                timeoutSeconds:(NSTimeInterval)timeoutSeconds
                    completion:(SFBestMoveCompletion)completion;

/// Stop the current search only (UCI `stop`). Never terminates the engine.
/// A pending request (if any) completes with SFUCIClientErrorCancelled and
/// the engine's eventual bestmove is drained.
- (void)stopSearch;

/// Terminate the engine (UCI `quit`, threads joined, stdio restored).
/// Idempotent; the client may be started again afterwards.
- (void)terminate;

/// YES between a successful start and terminate.
@property (nonatomic, readonly, getter=isStarted) BOOL started;
/// YES while a search request is pending.
@property (nonatomic, readonly, getter=isSearchInFlight) BOOL searchInFlight;

@end

NS_ASSUME_NONNULL_END

#endif /* SFUCIClient_h */
