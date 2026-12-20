// SFUCIClient.mm — in-process Stockfish UCI client (Stockfish 19, sf_19).
//
// ENGINE ENTRY POINT (verified against the official sf_19 sources, see
// STOCKFISH-NATIVE.md): Stockfish's main() (src/main.cpp:39-52) does
//   Attacks::init(); Position::init();
//   auto uci = std::make_unique<UCIEngine>(CommandLine(argc, argv));
//   Tune::init(uci->engine_options());
//   uci->loop();
// and UCIEngine::loop() (src/uci.cpp:94) reads commands from std::cin when
// argc == 1 and exits only on `quit` (src/uci.cpp:188). This file replicates
// main() minus `main`, on a dedicated thread, with fd 0 / fd 1 redirected to
// pipes. The reader thread parses the engine's stdout lines.
//
// REQUIRES: Stockfish headers (attacks.h, position.h, tune.h, uci.h, misc.h)
// on the header search path and libstockfish.a built by build-stockfish-ios.sh
// (all SRCS from Stockfish's Makefile:79-84 except main.cpp).
//
// API SIGNATURES VERIFIED (2026-12-18) against the fetched sf_19 headers:
//   CommandLine(int, char**)        misc.h:515-517 (move ctor default :521)
//   Attacks::init()                 attacks.h:42
//   Position::init()                position.h:88
//   Tune::init(OptionsMap&)         tune.h:159
//   EvalFileDefaultName             evaluate.h:36 = "nn-1a298aa575a0.nnue"
// COMPILE STATUS: still not compiled — no Mac/Xcode/iOS SDK in the assembling
// environment and the browser toolchain cannot execute here (see
// BUILD-ENVIRONMENT-AUDIT.md in the reconstruction package).

#import "SFUCIClient.h"

#if __has_include("Tablebase/CH44TBData.h")
#import "Tablebase/CH44TBData.h"
#define CH44_HAS_TB 1
#else
#define CH44_HAS_TB 0
#endif

#include <unistd.h>
#include <fcntl.h>
#include <thread>
#include <memory>
#include <string>
#include <vector>

#include "attacks.h"
#include "misc.h"
#include "position.h"
#include "tune.h"
#include "uci.h"

NSString *const SFUCIClientErrorDomain = @"SFUCIClientErrorDomain";

@implementation SFUCIOptions
- (instancetype)init {
    if (self = [super init]) {
        _skillLevel = 20;
        _limitStrength = NO;
        _elo = 2850;
        _threads = 1;
        _hashMB = 16;
        _depth = 0;
        _movetimeMs = 1000;
        _multipv = 1;
    }
    return self;
}
@end

// ---------------------------------------------------------------------------
// Engine thread body: replicates Stockfish main() with redirected stdio.
// Runs until the UCI loop exits (on `quit` or stdin EOF), then restores fds.
static void SFRunEngineLoop(int inReadFd, int outWriteFd, int savedInFd, int savedOutFd) {
    // Redirect process stdin/stdout to the pipes for the engine's lifetime.
    // NOTE: this is process-wide. Stockfish's sync_cout mutex protects its own
    // output; application code must not use printf/std::cout while the engine
    // is started (use os_log instead). Original fds are restored below.
    dup2(inReadFd, 0);
    dup2(outWriteFd, 1);

    Stockfish::Attacks::init();
    Stockfish::Position::init();

    char arg0[] = "stockfish";
    char *argv[] = { arg0, nullptr };
    Stockfish::CommandLine cli(1, argv);
    auto uci = std::make_unique<Stockfish::UCIEngine>(std::move(cli));
    Stockfish::Tune::init(uci->engine_options());
    uci->loop();

    // Restore the process's original stdin/stdout before tearing down.
    dup2(savedInFd, 0);
    dup2(savedOutFd, 1);
}

@interface SFUCIClient () {
    NSCondition *_cond;          // guards all mutable state below
    int _cmdWriteFd;             // pipe: client -> engine stdin
    int _outReadFd;              // pipe: engine stdout -> client
    int _engineStdinReadFd;      // parent copies, closed after thread join (avoid dup2 race)
    int _engineStdoutWriteFd;
    std::thread _engineThread;
    std::thread _readerThread;
    BOOL _started;
    BOOL _terminated;
    BOOL _engineDied;
    BOOL _sawUciOk;
    BOOL _sawReadyOk;
    // Pending search state (all guarded by _cond):
    BOOL _searchActive;
    BOOL _drainNextBestmove;     // swallow one stale bestmove after stop/timeout
    NSUInteger _searchGeneration;
    SFBestMoveCompletion _pendingCompletion; // copied block, nil when idle
    SFAnalysisCompletion _pendingAnalysisCompletion; // non-nil for analysis requests
    NSMutableDictionary<NSNumber *, NSDictionary *> *_candidatesByMultipv; // guarded by _cond
    dispatch_queue_t _pendingQueue;
    NSString *_startEvalFilePath;
}
- (void)recordInfoLine:(NSString *)t;
- (NSArray<NSDictionary *> *)snapshotCandidatesLocked;
@end

@implementation SFUCIClient

- (instancetype)init {
    if (self = [super init]) {
        _cond = [[NSCondition alloc] init];
        _cmdWriteFd = -1;
        _outReadFd = -1;
        _engineStdinReadFd = -1;
        _engineStdoutWriteFd = -1;
        _pendingQueue = dispatch_get_main_queue();
    }
    return self;
}

- (void)dealloc {
    // Best effort synchronous teardown; callers should prefer -terminate.
    [self terminate];
}

- (BOOL)isStarted { [_cond lock]; BOOL v = _started && !_terminated; [_cond unlock]; return v; }
- (BOOL)isSearchInFlight { [_cond lock]; BOOL v = _searchActive; [_cond unlock]; return v; }

#pragma mark - lifecycle

- (void)startWithEvalFilePath:(NSString *)evalFilePath
                   completion:(void (^)(NSError *))completion {
    void (^done)(NSError *) = completion ?: ^(NSError *e) {};
    [_cond lock];
    if (_started && !_terminated) {           // idempotent: already up
        [_cond unlock];
        dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
        return;
    }
    if (_terminated) {                        // restart after terminate: reset flags
        _terminated = NO; _engineDied = NO; _sawUciOk = NO; _sawReadyOk = NO;
        _searchActive = NO; _drainNextBestmove = NO;
    }
    [_cond unlock];

    // Create pipes: engine stdin (client writes), engine stdout (client reads).
    int inPipe[2], outPipe[2];
    if (pipe(inPipe) != 0 || pipe(outPipe) != 0) {
        done([self errorWithCode:SFUCIClientErrorEngineDied description:@"pipe() failed"]);
        return;
    }
    int savedIn = dup(0), savedOut = dup(1);

    [_cond lock];
    _startEvalFilePath = [evalFilePath copy];
    _cmdWriteFd = inPipe[1];
    _outReadFd = outPipe[0];
    _engineStdinReadFd = inPipe[0];
    _engineStdoutWriteFd = outPipe[1];
    _started = YES;
    _candidatesByMultipv = [NSMutableDictionary dictionary];
    [_cond unlock];

    // Reader thread: engine stdout -> handleEngineLine:
    __weak SFUCIClient *weakSelf = self;
    int outRead = outPipe[0];
    _readerThread = std::thread([weakSelf, outRead]() {
        FILE *f = fdopen(outRead, "r");
        if (!f) return;
        char *line = nullptr; size_t cap = 0; ssize_t n;
        while ((n = getline(&line, &cap, f)) >= 0) {
            NSString *s = [[NSString alloc] initWithBytes:line length:(NSUInteger)n encoding:NSUTF8StringEncoding];
            SFUCIClient *selfStrong = weakSelf;
            if (selfStrong) [selfStrong handleEngineLine:s];
        }
        free(line);
        fclose(f);
        SFUCIClient *selfStrong = weakSelf;
        if (selfStrong) [selfStrong handleEngineEOF];
    });

    // Engine thread: Stockfish UCI loop over redirected stdin/stdout.
    _engineThread = std::thread([inPipe, outPipe, savedIn, savedOut]() {
        SFRunEngineLoop(inPipe[0], outPipe[1], savedIn, savedOut);
    });
    // Parent copies of the engine-side ends are intentionally kept open
    // until terminate() joins the threads: closing them here could race the
    // engine thread's dup2() (EBADF if the fd number is closed/reused first).
    // terminate() closes them after join.

    // Handshake on a background queue so callers never block.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self sendCommand:@"uci"];
        BOOL ok = [self waitForFlag:^BOOL{ return self->_sawUciOk; } timeout:10.0];
        if (!ok) {
            dispatch_async(dispatch_get_main_queue(), ^{
                done([self errorWithCode:SFUCIClientErrorTimeout description:@"no uciok within 10s"]);
            });
            return;
        }
        if (evalFilePath.length > 0) {
            [self sendCommand:[NSString stringWithFormat:@"setoption name EvalFile value %@", evalFilePath]];
        }
        SFUCIOptions *opts = [[SFUCIOptions alloc] init];
        [self sendOptions:opts];
        [self sendCommand:@"isready"];
        ok = [self waitForFlag:^BOOL{ return self->_sawReadyOk; } timeout:10.0];
        dispatch_async(dispatch_get_main_queue(), ^{
            done(ok ? nil : [self errorWithCode:SFUCIClientErrorTimeout description:@"no readyok within 10s"]);
        });
    });
}

- (void)terminate {
    [_cond lock];
    if (_terminated || !_started) { [_cond unlock]; return; }
    _terminated = YES;
    SFBestMoveCompletion pending = _pendingCompletion;
    SFAnalysisCompletion pendingAnalysis = _pendingAnalysisCompletion;
    dispatch_queue_t q = _pendingQueue;
    _pendingCompletion = nil;
    _pendingAnalysisCompletion = nil;
    _searchActive = NO;
    int cmdFd = _cmdWriteFd;
    [_cond broadcast];
    [_cond unlock];

    if (pending) {
        NSError *e = [self errorWithCode:SFUCIClientErrorCancelled description:@"client terminated"];
        dispatch_async(q, ^{ pending(nil, nil, e); });
    }
    if (pendingAnalysis) {
        NSError *e = [self errorWithCode:SFUCIClientErrorCancelled description:@"client terminated"];
        dispatch_async(q, ^{ pendingAnalysis(nil, @[], e); });
    }
    if (cmdFd >= 0) {
        [self sendCommand:@"stop"];   // let any search wind down before quit
        [self sendCommand:@"quit"];   // the ONLY quit this client ever sends
    }
    if (_engineThread.joinable()) _engineThread.join();
    if (cmdFd >= 0) { close(cmdFd); _cmdWriteFd = -1; }
    // The engine thread is gone, so closing the parent copies of its pipe
    // ends is now race-free — and closing the stdout write end is what lets
    // the reader thread observe EOF and finish. Joining the reader before
    // this close would deadlock (the reader blocks in getline forever).
    [_cond lock];
    if (_engineStdinReadFd >= 0) { close(_engineStdinReadFd); _engineStdinReadFd = -1; }
    if (_engineStdoutWriteFd >= 0) { close(_engineStdoutWriteFd); _engineStdoutWriteFd = -1; }
    [_cond unlock];
    if (_readerThread.joinable()) _readerThread.join();
    [_cond lock];
    _started = NO; _outReadFd = -1;
    if (_engineStdinReadFd >= 0) { close(_engineStdinReadFd); _engineStdinReadFd = -1; }
    if (_engineStdoutWriteFd >= 0) { close(_engineStdoutWriteFd); _engineStdoutWriteFd = -1; }
    [_cond unlock];
}

#pragma mark - search

- (void)requestBestMoveForFEN:(NSString *)fen
                      options:(SFUCIOptions *)options
                      newGame:(BOOL)newGame
               timeoutSeconds:(NSTimeInterval)timeoutSeconds
                   completion:(SFBestMoveCompletion)completion {
    SFBestMoveCompletion done = completion ?: ^(NSString *b, NSString *p, NSError *e) {};
    if (fen.length == 0 || ![fen containsString:@"/"] || ![fen containsString:@" "]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            done(nil, nil, [self errorWithCode:SFUCIClientErrorInvalidFEN description:@"FEN failed sanity check"]);
        });
        return;
    }
    [_cond lock];
    if (!_started || _terminated) {
        [_cond unlock];
        dispatch_async(dispatch_get_main_queue(), ^{
            done(nil, nil, [self errorWithCode:SFUCIClientErrorNotStarted description:@"call startWithEvalFilePath:completion: first"]);
        });
        return;
    }
    if (_searchActive) {
        [_cond unlock];
        dispatch_async(dispatch_get_main_queue(), ^{
            done(nil, nil, [self errorWithCode:SFUCIClientErrorEngineBusy description:@"a search is already in flight"]);
        });
        return;
    }
    _searchActive = YES;
    _drainNextBestmove = NO;
    NSUInteger generation = ++_searchGeneration;
    _pendingCompletion = [done copy];
    _pendingAnalysisCompletion = nil;
    if (!_candidatesByMultipv) _candidatesByMultipv = [NSMutableDictionary dictionary];
    [_candidatesByMultipv removeAllObjects];
    _pendingQueue = dispatch_get_main_queue();
    [_cond unlock];

    [self sendOptions:options];
    if (newGame) [self sendCommand:@"ucinewgame"];
    [self sendCommand:[NSString stringWithFormat:@"position fen %@", fen]];
    if (options.depth > 0) {
        [self sendCommand:[NSString stringWithFormat:@"go depth %ld", (long)options.depth]];
    } else {
        [self sendCommand:[NSString stringWithFormat:@"go movetime %ld", (long)MAX(1, options.movetimeMs)]];
    }

    if (timeoutSeconds > 0) {
        __weak SFUCIClient *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutSeconds * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            SFUCIClient *s = weakSelf;
            if (!s) return;
            [s failPendingIfGeneration:generation
                                 error:[s errorWithCode:SFUCIClientErrorTimeout description:@"search timed out"]
                                  drain:YES sendStop:YES];
        });
    }
}

- (void)requestAnalysisForFEN:(NSString *)fen
                      options:(SFUCIOptions *)options
                      newGame:(BOOL)newGame
               timeoutSeconds:(NSTimeInterval)timeoutSeconds
                   completion:(SFAnalysisCompletion)completion {
    SFAnalysisCompletion doneA = completion ?: ^(NSString *b, NSArray<NSDictionary<NSString *, id> *> *c, NSError *e) {};
    if (fen.length == 0 || ![fen containsString:@"/"] || ![fen containsString:@" "]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            doneA(nil, @[], [self errorWithCode:SFUCIClientErrorInvalidFEN description:@"FEN failed sanity check"]);
        });
        return;
    }
    [_cond lock];
    if (!_started || _terminated) {
        [_cond unlock];
        dispatch_async(dispatch_get_main_queue(), ^{
            doneA(nil, @[], [self errorWithCode:SFUCIClientErrorNotStarted description:@"call startWithEvalFilePath:completion: first"]);
        });
        return;
    }
    if (_searchActive) {
        [_cond unlock];
        dispatch_async(dispatch_get_main_queue(), ^{
            doneA(nil, @[], [self errorWithCode:SFUCIClientErrorEngineBusy description:@"a search is already in flight"]);
        });
        return;
    }
    _searchActive = YES;
    _drainNextBestmove = NO;
    NSUInteger generation = ++_searchGeneration;
    _pendingCompletion = nil;
    _pendingAnalysisCompletion = [doneA copy];
    if (!_candidatesByMultipv) _candidatesByMultipv = [NSMutableDictionary dictionary];
    [_candidatesByMultipv removeAllObjects];
    _pendingQueue = dispatch_get_main_queue();
    [_cond unlock];

    [self sendOptions:options];
    if (newGame) [self sendCommand:@"ucinewgame"];
    [self sendCommand:[NSString stringWithFormat:@"position fen %@", fen]];
    if (options.depth > 0) {
        [self sendCommand:[NSString stringWithFormat:@"go depth %ld", (long)options.depth]];
    } else {
        [self sendCommand:[NSString stringWithFormat:@"go movetime %ld", (long)MAX(1, options.movetimeMs)]];
    }

    if (timeoutSeconds > 0) {
        __weak SFUCIClient *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutSeconds * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            SFUCIClient *s = weakSelf;
            if (!s) return;
            [s failPendingIfGeneration:generation
                                 error:[s errorWithCode:SFUCIClientErrorTimeout description:@"search timed out"]
                                  drain:YES sendStop:YES];
        });
    }
}

- (void)stopSearch {
    [_cond lock];
    BOOL wasActive = _searchActive;
    NSUInteger generation = _searchGeneration;
    [_cond unlock];
    if (!wasActive) return;               // stopping an idle engine is a no-op
    [self sendCommand:@"stop"];           // UCI stop only — never quit here
    [self failPendingIfGeneration:generation
                            error:[self errorWithCode:SFUCIClientErrorCancelled description:@"search stopped by caller"]
                             drain:YES sendStop:NO];
}

#pragma mark - engine I/O

- (void)sendCommand:(NSString *)command {
    // NOTE: no _terminated check here — terminate() sets _terminated and then
    // sends stop/quit through this method; those must get through. The fd==-1
    // and engine-died checks are the real guards.
    [_cond lock]; int fd = _cmdWriteFd; BOOL dead = _engineDied; [_cond unlock];
    if (fd < 0 || dead) return;
    NSString *line = [command stringByAppendingString:@"\n"];
    const char *bytes = [line UTF8String];
    ssize_t remaining = (ssize_t)strlen(bytes);
    const char *p = bytes;
    while (remaining > 0) {
        ssize_t n = write(fd, p, (size_t)remaining);
        if (n <= 0) break;
        p += n; remaining -= n;
    }
}

- (NSString *)tablebaseDirectoryPath {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
#if CH44_HAS_TB
        if (kCH44TablebaseFileCount > 0) {
            NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"chess44-syzygy"];
            [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            for (NSUInteger i = 0; i < kCH44TablebaseFileCount; i++) {
                NSString *fp = [dir stringByAppendingPathComponent:[NSString stringWithUTF8String:kCH44TablebaseFiles[i].name]];
                NSData *data = [NSData dataWithBytesNoCopy:(void *)kCH44TablebaseFiles[i].data length:kCH44TablebaseFiles[i].len freeWhenDone:NO];
                NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:fp error:nil];
                if (!attrs || [attrs.fileSize unsignedLongLongValue] != data.length) {
                    [data writeToFile:fp atomically:YES];
                }
            }
            path = dir;
        }
#endif
    });
    return path;
}

- (void)sendOptions:(SFUCIOptions *)options {
    if (!options) options = [[SFUCIOptions alloc] init];
    [self sendCommand:[NSString stringWithFormat:@"setoption name Threads value %ld", (long)MAX(1, options.threads)]];
    [self sendCommand:[NSString stringWithFormat:@"setoption name Hash value %ld", (long)MAX(1, options.hashMB)]];
    [self sendCommand:[NSString stringWithFormat:@"setoption name MultiPV value %ld", (long)MAX(1, options.multipv)]];
    [self sendCommand:@"setoption name UCI_ShowWDL value true"];
    NSString *tbPath = [self tablebaseDirectoryPath];
    if (tbPath.length) [self sendCommand:[NSString stringWithFormat:@"setoption name SyzygyPath value %@", tbPath]];
    [self sendCommand:@"setoption name UCI_AnalyseMode value false"];
    if (options.limitStrength) {
        [self sendCommand:@"setoption name UCI_LimitStrength value true"];
        [self sendCommand:[NSString stringWithFormat:@"setoption name UCI_Elo value %ld", (long)options.elo]];
    } else {
        [self sendCommand:@"setoption name UCI_LimitStrength value false"];
        [self sendCommand:[NSString stringWithFormat:@"setoption name Skill Level value %ld", (long)options.skillLevel]];
    }
}

- (void)handleEngineLine:(NSString *)line {
    NSString *t = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (t.length == 0) return;
    if ([t isEqualToString:@"uciok"]) {
        [_cond lock]; _sawUciOk = YES; [_cond broadcast]; [_cond unlock];
        return;
    }
    if ([t isEqualToString:@"readyok"]) {
        [_cond lock]; _sawReadyOk = YES; [_cond broadcast]; [_cond unlock];
        return;
    }
    if ([t hasPrefix:@"bestmove"]) {
        NSArray<NSString *> *parts = [t componentsSeparatedByString:@" "];
        NSString *best = parts.count > 1 ? parts[1] : nil;
        NSString *ponder = (parts.count > 3 && [parts[2] isEqualToString:@"ponder"]) ? parts[3] : nil;

        [_cond lock];
        if (_drainNextBestmove) {          // stale reply after stop/timeout: swallow once
            _drainNextBestmove = NO;
            [_cond unlock];
            return;
        }
        SFBestMoveCompletion pending = _pendingCompletion;
        SFAnalysisCompletion pendingAnalysis = _pendingAnalysisCompletion;
        dispatch_queue_t q = _pendingQueue;
        _pendingCompletion = nil;
        _pendingAnalysisCompletion = nil;
        _searchActive = NO;
        NSArray<NSDictionary *> *candidates = [self snapshotCandidatesLocked];
        [_candidatesByMultipv removeAllObjects];
        [_cond unlock];

        if (pendingAnalysis) {
            if (best.length > 0 && ![best isEqualToString:@"(none)"]) {
                dispatch_async(q, ^{ pendingAnalysis(best, candidates, nil); });
            } else {
                NSError *e = [self errorWithCode:SFUCIClientErrorEngineDied description:@"engine returned no move (mate/stalemate position?)"];
                dispatch_async(q, ^{ pendingAnalysis(nil, candidates, e); });
            }
        } else if (pending) {
            if (best.length > 0 && ![best isEqualToString:@"(none)"]) {
                dispatch_async(q, ^{ pending(best, ponder, nil); });
            } else {
                NSError *e = [self errorWithCode:SFUCIClientErrorEngineDied description:@"engine returned no move (mate/stalemate position?)"];
                dispatch_async(q, ^{ pending(nil, nil, e); });
            }
        }
        return;
    }
    if ([t hasPrefix:@"info "] && [t containsString:@" multipv "] && [t containsString:@" score "] && [t containsString:@" pv "]) {
        [self recordInfoLine:t];
        return;
    }
    // everything else: intentionally ignored by this client.
}

// Parse one `info depth D multipv N ... score cp|mate V ... pv moves...` line
// into the per-rank candidate table (highest depth wins per rank). Bounded
// (lowerbound/upperbound) lines are skipped — their scores are not exact.
- (void)recordInfoLine:(NSString *)t {
    if ([t containsString:@"lowerbound"] || [t containsString:@"upperbound"]) return;
    NSArray<NSString *> *tok = [t componentsSeparatedByString:@" "];
    NSInteger depth = 0, rank = 0, scoreCp = 0, mate = 0;
    NSInteger win = -1, drawv = -1, lossv = -1;
    BOOL isMate = NO, sawScore = NO, sawWdl = NO;
    NSString *firstMove = nil;
    NSMutableArray<NSString *> *pv = [NSMutableArray array];
    for (NSUInteger i = 0; i < tok.count; i++) {
        NSString *w = tok[i];
        if ([w isEqualToString:@"depth"] && i + 1 < tok.count) depth = [tok[i + 1] integerValue];
        else if ([w isEqualToString:@"multipv"] && i + 1 < tok.count) rank = [tok[i + 1] integerValue];
        else if ([w isEqualToString:@"score"] && i + 2 < tok.count) {
            sawScore = YES;
            if ([tok[i + 1] isEqualToString:@"mate"]) { isMate = YES; mate = [tok[i + 2] integerValue]; }
            else scoreCp = [tok[i + 2] integerValue];
        } else if ([w isEqualToString:@"wdl"] && i + 3 < tok.count) {
            sawWdl = YES;
            win = [tok[i + 1] integerValue];
            drawv = [tok[i + 2] integerValue];
            lossv = [tok[i + 3] integerValue];
        } else if ([w isEqualToString:@"pv"]) {
            for (NSUInteger j = i + 1; j < tok.count; j++) {
                if (tok[j].length) [pv addObject:tok[j]];
            }
            break;
        }
    }
    if (rank < 1 || !sawScore || pv.count == 0) return;
    firstMove = pv[0];
    NSInteger normCp = isMate ? (mate > 0 ? 30000 - mate * 100 : (mate < 0 ? -30000 + (-mate) * 100 : 0)) : scoreCp;
    NSMutableDictionary *cand = [@{ @"move": firstMove,
                            @"multipv": @(rank),
                            @"depth": @(depth),
                            @"scoreCp": @(isMate ? 0 : scoreCp),
                            @"mate": @(isMate ? mate : 0),
                            @"normCp": @(normCp),
                            @"pv": [pv componentsJoinedByString:@" "] } mutableCopy];
    if (sawWdl) {
        cand[@"win"] = @(win);
        cand[@"draw"] = @(drawv);
        cand[@"loss"] = @(lossv);
    }
    [_cond lock];
    if (!_candidatesByMultipv) _candidatesByMultipv = [NSMutableDictionary dictionary];
    NSDictionary *prev = _candidatesByMultipv[@(rank)];
    if (!prev || depth >= [prev[@"depth"] integerValue]) _candidatesByMultipv[@(rank)] = cand;
    [_cond unlock];
}

// Candidates sorted best-first by MultiPV rank. Call with _cond HELD.
- (NSArray<NSDictionary *> *)snapshotCandidatesLocked {
    if (!_candidatesByMultipv.count) return @[];
    NSArray<NSNumber *> *ranks = [[_candidatesByMultipv allKeys] sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithCapacity:ranks.count];
    for (NSNumber *r in ranks) [out addObject:_candidatesByMultipv[r]];
    return [out copy];
}

- (void)handleEngineEOF {
    [_cond lock];
    _engineDied = YES;
    SFBestMoveCompletion pending = _pendingCompletion;
    SFAnalysisCompletion pendingAnalysis = _pendingAnalysisCompletion;
    dispatch_queue_t q = _pendingQueue;
    _pendingCompletion = nil;
    _pendingAnalysisCompletion = nil;
    _searchActive = NO;
    [_cond broadcast];
    [_cond unlock];
    if (pending) {
        NSError *e = [self errorWithCode:SFUCIClientErrorEngineDied description:@"engine output stream closed"];
        dispatch_async(q, ^{ pending(nil, nil, e); });
    }
    if (pendingAnalysis) {
        NSError *e = [self errorWithCode:SFUCIClientErrorEngineDied description:@"engine output stream closed"];
        dispatch_async(q, ^{ pendingAnalysis(nil, @[], e); });
    }
}

#pragma mark - helpers

/// Complete the pending request iff its generation still matches (exactly-once).
- (void)failPendingIfGeneration:(NSUInteger)generation error:(NSError *)error drain:(BOOL)drain sendStop:(BOOL)sendStop {
    [_cond lock];
    if (!_searchActive || _searchGeneration != generation) { [_cond unlock]; return; }
    SFBestMoveCompletion pending = _pendingCompletion;
    SFAnalysisCompletion pendingAnalysis = _pendingAnalysisCompletion;
    dispatch_queue_t q = _pendingQueue;
    _pendingCompletion = nil;
    _pendingAnalysisCompletion = nil;
    _searchActive = NO;
    if (drain) _drainNextBestmove = YES;
    [_candidatesByMultipv removeAllObjects];
    [_cond unlock];
    if (sendStop) [self sendCommand:@"stop"];
    if (pending) dispatch_async(q, ^{ pending(nil, nil, error); });
    if (pendingAnalysis) dispatch_async(q, ^{ pendingAnalysis(nil, @[], error); });
}

- (BOOL)waitForFlag:(BOOL (^)(void))predicate timeout:(NSTimeInterval)timeout {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    [_cond lock];
    while (!predicate()) {
        if (_engineDied || _terminated) break;
        if (![_cond waitUntilDate:deadline]) break;   // timed out
    }
    BOOL ok = predicate();
    [_cond unlock];
    return ok;
}

- (NSError *)errorWithCode:(NSInteger)code description:(NSString *)desc {
    return [NSError errorWithDomain:SFUCIClientErrorDomain code:code
                           userInfo:@{ NSLocalizedDescriptionKey: desc }];
}

@end
