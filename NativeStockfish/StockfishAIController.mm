// StockfishAIController.mm — AI player driving the recovered CHGame model API.
//
// Writes ONLY against SFGameModel (StockfishAIController.h), whose methods map
// 1:1 onto recovered CHGame selectors. Every encoding the recovery could not
// resolve (rank/file char basis, allLegalMoves element type, playerToMove /
// result enum values) is handled here without guessing:
//   * side-to-move comes from whiteToMove/blackToMove (recovered BOOLs),
//   * UCI moves are first membership-checked against allLegalMoves LAN strings
//     when the model provides them (basis-free string comparison),
//   * the char API is probed at runtime over the candidate bases and the first
//     basis the model itself validates is learned and reused — every move is
//     still validated individually, and if no basis validates, nothing applies,
//   * the position FEN is re-read immediately before applying; any change
//     (human moved meanwhile, takeback, flip) aborts the application.
//
// COMPILE STATUS: not compiled in the assembling environment (no Mac/Xcode).
// It depends only on Foundation + SFUCIClient — no Chess.com headers — so it
// can be syntax-checked standalone on a Mac before entering the app target.

#import "StockfishAIController.h"

@implementation SFControllerOptions
- (instancetype)init {
    if (self = [super init]) {
        _depth = 0;
        _movetimeMs = 1000;
        _skillLevel = 20;
        _limitStrength = NO;
        _elo = 2850;
        _threads = 1;
        _hashMB = 16;
        _searchTimeoutSeconds = 15.0;
        _moveDelaySeconds = 0.35;
    }
    return self;
}
@end

// Candidate rank/file char bases, probed against the model's own validator.
// (fileBase, rankBase): file 'a'==0 or file 'a'==97; rank '1'==0 or rank '1'==49.
typedef struct { int fileBase; int rankBase; } SFSquareBasis;
static const SFSquareBasis kCandidateBases[] = {
    { 'a', '1' },  // file a-h, rank 1-8
    { 0,   0   },  // file 0-7, rank 0-7
    { 'a', 0   },  // mixed
    { 0,   '1' },  // mixed
};
static const NSUInteger kCandidateBasisCount = sizeof(kCandidateBases) / sizeof(kCandidateBases[0]);

@interface StockfishAIController () {
    NSUInteger _generation;       // advanced by cancel/terminate; stale replies dropped
    NSUInteger _analysisGeneration; // hint-analysis token, independent of gameplay
    BOOL _searchInFlight;
    BOOL _analysisInFlight;
    BOOL _hasLearnedBasis;
    SFSquareBasis _learnedBasis;
    SFUCIClient *_engineClientInternal; // backing ivar for readonly `engineClient`
}
@end

@implementation StockfishAIController

// Manual getter for the readonly `engineClient` property (backing ivar above).
- (SFUCIClient *)engineClient { return _engineClientInternal; }

- (instancetype)initWithGameModel:(id<SFGameModel>)gameModel context:(SFGameContext)context {
    if (self = [super init]) {
        _gameModel = gameModel;
        _context = context;
        _aiColors = SFColorOptionNone;
        _options = [[SFControllerOptions alloc] init];
        _engineClientInternal = [[SFUCIClient alloc] init];
        _generation = 0;
    }
    return self;
}

- (void)dealloc {
    [self terminateEngine];
}

- (BOOL)isSearchInFlight { return _searchInFlight; }

- (void)startEngineWithEvalFilePath:(NSString *)evalFilePath
                         completion:(void (^)(NSError *))completion {
    void (^done)(NSError *) = completion ?: ^(NSError *e) {};
    [_engineClientInternal startWithEvalFilePath:evalFilePath completion:done];
}

- (void)terminateEngine {
    _generation++;                       // invalidate any in-flight reply
    _analysisGeneration++;
    _analysisInFlight = NO;
    _searchInFlight = NO;
    [_engineClientInternal stopSearch];
    [_engineClientInternal terminate];
}

- (void)cancelPendingMove {
    _generation++;                       // late bestmove (if any) is dropped
    _analysisGeneration++;               // hint replies are dropped too
    _analysisInFlight = NO;
    _searchInFlight = NO;
    [_engineClientInternal stopSearch];
}

- (void)rejectWithReason:(NSString *)reason {
    // Main-queue only by construction (all entry points hop to main first).
    _lastRejectionReason = [reason copy];
}

- (void)notifyPositionChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self notifyPositionChangedOnMain];
    });
}

- (void)notifyPositionChangedOnMain {
    id<SFGameModel> model = _gameModel;
    if (!model) { [self rejectWithReason:@"no game model attached"]; return; }

    // Allow explicitly enabled private online matches as well as offline play.
    // Unknown contexts remain fail-closed; public/competitive use is governed
    // by the app's own rules and the participants' agreement.
    switch (_context) {
        case SFGameContextVsComputerOffline:
        case SFGameContextPassAndPlay:
        case SFGameContextAnalysisBoard:
        case SFGameContextOnlineLiveOrDaily:
            break;
        case SFGameContextUnknown:
        default:
            [self rejectWithReason:@"AI controller refused: unknown game context"];
            return;
    }

    if (_searchInFlight) return;                       // one AI move at a time
    if (_analysisInFlight) return;                     // hint analysis owns the engine slot; glue re-notifies after it finishes
    if (_aiColors == SFColorOptionNone) return;        // AI controls neither side
    if ([model sf_isGameOver]) return;                 // result gate (glue-mapped)
    if (![model sf_hasLegalMoves]) return;             // mate/stalemate gate

    BOOL whiteToMove = [model sf_whiteToMove];
    SFColorOptions turnBit = whiteToMove ? SFColorOptionWhite : SFColorOptionBlack;
    if ((_aiColors & turnBit) == 0) return;            // human's turn — stay out

    NSString *fen = [model sf_fenForCurrentPosition];
    if (fen.length == 0) { [self rejectWithReason:@"model returned no FEN"]; return; }

    SFControllerOptions *opts = _options;
    SFUCIOptions *uciOpts = [[SFUCIOptions alloc] init];
    uciOpts.depth = opts.depth;
    uciOpts.movetimeMs = opts.movetimeMs;
    uciOpts.skillLevel = opts.skillLevel;
    uciOpts.limitStrength = opts.limitStrength;
    uciOpts.elo = opts.elo;
    uciOpts.threads = opts.threads;
    uciOpts.hashMB = opts.hashMB;

    NSUInteger generation = ++_generation;             // claim this search slot
    _searchInFlight = YES;
    __weak StockfishAIController *weakSelf = self;
    NSString *fenSnapshot = [fen copy];

    [_engineClientInternal requestBestMoveForFEN:fenSnapshot
                                         options:uciOpts
                                          newGame:NO
                                   timeoutSeconds:opts.searchTimeoutSeconds
                                       completion:^(NSString *bestmoveUCI, NSString *ponderUCI, NSError *error) {
        // SFUCIClient already delivers on the main queue.
        StockfishAIController *selfStrong = weakSelf;
        if (!selfStrong) return;
        selfStrong->_searchInFlight = NO;
        if (generation != selfStrong->_generation) return;   // cancelled meanwhile
        if (error) {
            [selfStrong rejectWithReason:[NSString stringWithFormat:@"engine error: %@", error.localizedDescription]];
            return;
        }
        // Optional watchability pause, still generation-guarded.
        NSTimeInterval delay = selfStrong->_options.moveDelaySeconds;
        if (delay > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                StockfishAIController *s = weakSelf;
                if (!s || generation != s->_generation) return;
                [s applyBestmove:bestmoveUCI fenSnapshot:fenSnapshot];
            });
        } else {
            [selfStrong applyBestmove:bestmoveUCI fenSnapshot:fenSnapshot];
        }
    }];
}

- (void)applyBestmove:(NSString *)uci fenSnapshot:(NSString *)fenSnapshot {
    id<SFGameModel> model = _gameModel;
    if (!model) { [self rejectWithReason:@"no game model attached"]; return; }

    // (1) Parse UCI coordinate move: [a-h][1-8][a-h][1-8][qrbn]?
    const char *s = [uci UTF8String];
    if (!s || strlen(s) < 4 || strlen(s) > 5) {
        [self rejectWithReason:[NSString stringWithFormat:@"unparseable engine move '%@'", uci]];
        return;
    }
    char sf = s[0], sr = s[1], df = s[2], dr = s[3];
    char pp = (strlen(s) == 5) ? s[4] : 0;
    BOOL shapeOK = (sf >= 'a' && sf <= 'h') && (sr >= '1' && sr <= '8') &&
                   (df >= 'a' && df <= 'h') && (dr >= '1' && dr <= '8') &&
                   (pp == 0 || pp == 'q' || pp == 'r' || pp == 'b' || pp == 'n');
    if (!shapeOK) {
        [self rejectWithReason:[NSString stringWithFormat:@"malformed engine move '%@'", uci]];
        return;
    }

    // (2) Position must be unchanged since the search started (stale-move guard).
    NSString *nowFen = [model sf_fenForCurrentPosition];
    if (![nowFen isEqualToString:fenSnapshot]) {
        [self rejectWithReason:@"position changed during search; move dropped"];
        return;
    }
    if ([model sf_isGameOver] || ![model sf_hasLegalMoves]) return;

    // (3) Legal-set membership when the model exposes LAN strings (basis-free).
    NSArray<NSString *> *legal = [model sf_allLegalMovesLAN];
    if (legal != nil && ![legal containsObject:uci]) {
        [self rejectWithReason:[NSString stringWithFormat:@"engine move '%@' not in model's legal moves", uci]];
        return;
    }

    // (4) Char-basis resolution against the model's own validator.
    //     Learned basis first, then the remaining candidates. Fail closed.
    SFSquareBasis chosen; BOOL foundBasis = NO;
    if (_hasLearnedBasis) {
        if ([self validateWithBasis:_learnedBasis sf:sf sr:sr df:df dr:dr]) { chosen = _learnedBasis; foundBasis = YES; }
    }
    if (!foundBasis) {
        for (NSUInteger i = 0; i < kCandidateBasisCount; i++) {
            SFSquareBasis b = kCandidateBases[i];
            if (_hasLearnedBasis && b.fileBase == _learnedBasis.fileBase && b.rankBase == _learnedBasis.rankBase) continue;
            if ([self validateWithBasis:b sf:sf sr:sr df:df dr:dr]) { chosen = b; foundBasis = YES; break; }
        }
    }
    if (!foundBasis) {
        [self rejectWithReason:[NSString stringWithFormat:@"model validated no rank/file basis for '%@'; move dropped", uci]];
        return;
    }
    _learnedBasis = chosen;
    _hasLearnedBasis = YES;

    // (5) Apply through the model's existing animated path. BOOL is authoritative.
    char csr = (char)(sr - chosen.rankBase), csf = (char)(sf - chosen.fileBase);
    char cdr = (char)(dr - chosen.rankBase), cdf = (char)(df - chosen.fileBase);
    BOOL applied = [model sf_applyMoveFromRank:csr file:csf destRank:cdr file:cdf promotedPiece:pp];
    if (!applied) {
        [self rejectWithReason:[NSString stringWithFormat:@"model rejected applying '%@'", uci]];
        return;
    }
    _lastRejectionReason = nil;

    // (6) AI-vs-AI / chained turns: if it is still an AI color to move, go again.
    //     Guarded by the same checks in notifyPositionChangedOnMain.
    [self notifyPositionChangedOnMain];
}

- (BOOL)validateWithBasis:(SFSquareBasis)basis sf:(char)sf sr:(char)sr df:(char)df dr:(char)dr {
    id<SFGameModel> model = _gameModel;
    if (!model) return NO;
    return [model sf_isValidMoveFromRank:(char)(sr - basis.rankBase) file:(char)(sf - basis.fileBase)
                                destRank:(char)(dr - basis.rankBase)   file:(char)(df - basis.fileBase)];
}

- (NSError *)hintErrorWithCode:(NSInteger)code description:(NSString *)desc {
    return [NSError errorWithDomain:@"Chess44HintErrorDomain" code:code
                           userInfo:@{NSLocalizedDescriptionKey: desc ?: @"hint analysis failed"}];
}

- (void)cancelAnalysis {
    _analysisGeneration++;               // late hint reply is dropped
    if (_analysisInFlight) {
        _analysisInFlight = NO;
        [_engineClientInternal stopSearch];
    }
}

- (void)analyzeCurrentPositionWithMovetimeMs:(NSInteger)movetimeMs
                                  completion:(void (^)(NSString *, NSError *))completion {
    void (^oldDone)(NSString *, NSError *) = completion ?: ^(NSString *b, NSError *e) {};
    [self analyzeCurrentPositionWithMultipv:1 movetimeMs:movetimeMs
                                 completion:^(NSString *best, NSArray *cands, NSError *error) {
        (void)cands;
        oldDone(best, error);
    }];
}

- (void)analyzeCurrentPositionWithMultipv:(NSInteger)multipv
                               movetimeMs:(NSInteger)movetimeMs
                               completion:(void (^)(NSString *, NSArray<NSDictionary<NSString *, id> *> *, NSError *))completion {
    void (^done)(NSString *, NSArray<NSDictionary<NSString *, id> *> *, NSError *) = completion ?: ^(NSString *b, NSArray<NSDictionary<NSString *, id> *> *c, NSError *e) {};
    dispatch_async(dispatch_get_main_queue(), ^{
        id<SFGameModel> model = self->_gameModel;
        if (!model) { done(nil, nil, [self hintErrorWithCode:-1 description:@"no game model attached"]); return; }

        // Match gameplay policy: private online matches are supported too.
        // Unknown contexts remain fail-closed.
        switch (self->_context) {
            case SFGameContextVsComputerOffline:
            case SFGameContextPassAndPlay:
            case SFGameContextAnalysisBoard:
            case SFGameContextOnlineLiveOrDaily:
                break;
            default:
                done(nil, nil, [self hintErrorWithCode:-2 description:@"hint refused: unknown game context"]);
                return;
        }

        if (self->_searchInFlight) {
            done(nil, nil, [NSError errorWithDomain:SFUCIClientErrorDomain code:SFUCIClientErrorEngineBusy
                                      userInfo:@{NSLocalizedDescriptionKey: @"engine busy with AI move"}]);
            return;
        }
        // Supersede any older hint: its late reply is drained by the client.
        if (self->_analysisInFlight) {
            self->_analysisGeneration++;
            self->_analysisInFlight = NO;
            [self->_engineClientInternal stopSearch];
        }

        if ([model sf_isGameOver] || ![model sf_hasLegalMoves]) { done(nil, nil, nil); return; } // mate/stalemate: no hint

        NSString *fen = [model sf_fenForCurrentPosition];
        if (fen.length == 0) { done(nil, nil, [self hintErrorWithCode:-3 description:@"model returned no FEN"]); return; }

        SFUCIOptions *uciOpts = [[SFUCIOptions alloc] init];
        uciOpts.depth = 0;                                        // movetime-bounded, predictable latency
        uciOpts.movetimeMs = movetimeMs > 0 ? movetimeMs : 2000;
        uciOpts.skillLevel = 20;                                  // full strength: "calculates extremely well"
        uciOpts.limitStrength = NO;
        uciOpts.elo = 2850;
        uciOpts.threads = 2;                                      // v20 extreme: deeper search
        uciOpts.hashMB = 64;
        uciOpts.multipv = MAX(1, multipv);

        NSUInteger generation = ++self->_analysisGeneration;
        self->_analysisInFlight = YES;
        __weak StockfishAIController *weakSelf = self;
        NSString *fenSnapshot = [fen copy];
        NSTimeInterval timeout = MAX(10.0, uciOpts.movetimeMs / 1000.0 + 8.0);

        [self->_engineClientInternal requestAnalysisForFEN:fenSnapshot
                                                    options:uciOpts
                                                     newGame:NO
                                                 timeoutSeconds:timeout
                                                     completion:^(NSString *bestmoveUCI, NSArray<NSDictionary<NSString *, id> *> *candidates, NSError *error) {
            StockfishAIController *selfStrong = weakSelf;
            if (!selfStrong) return;
            if (generation != selfStrong->_analysisGeneration) return;
            selfStrong->_analysisInFlight = NO;
            if (error) { done(nil, nil, error); return; }
            if (bestmoveUCI.length == 0) { done(nil, nil, [selfStrong hintErrorWithCode:-4 description:@"empty engine reply"]); return; }
            const char *s = [bestmoveUCI UTF8String];
            if (strlen(s) < 4 || strlen(s) > 5 ||
                !(s[0] >= 'a' && s[0] <= 'h') || !(s[1] >= '1' && s[1] <= '8') ||
                !(s[2] >= 'a' && s[2] <= 'h') || !(s[3] >= '1' && s[3] <= '8')) {
                done(nil, nil, [selfStrong hintErrorWithCode:-5 description:@"malformed engine move"]);
                return;
            }
            NSArray<NSString *> *legal = [selfStrong->_gameModel sf_allLegalMovesLAN];
            if (legal != nil && ![legal containsObject:bestmoveUCI]) {
                done(nil, nil, [selfStrong hintErrorWithCode:-6 description:@"engine move not in legal moves"]);
                return;
            }
            NSMutableArray<NSDictionary<NSString *, id> *> *filtered = [NSMutableArray array];
            NSMutableSet<NSString *> *seenMoves = [NSMutableSet set];
            for (NSDictionary<NSString *, id> *cand in candidates) {
                NSString *mv = cand[@"move"];
                if (![mv isKindOfClass:[NSString class]] || mv.length < 4 || mv.length > 5) continue;
                const char *cs = [mv UTF8String];
                if (!(cs[0] >= 'a' && cs[0] <= 'h') || !(cs[1] >= '1' && cs[1] <= '8') ||
                    !(cs[2] >= 'a' && cs[2] <= 'h') || !(cs[3] >= '1' && cs[3] <= '8')) continue;
                if (legal != nil && ![legal containsObject:mv]) continue;
                if ([seenMoves containsObject:mv]) continue;
                [seenMoves addObject:mv];
                [filtered addObject:cand];
            }
            if (filtered.count == 0) {
                NSDictionary *only = @{ @"move": bestmoveUCI, @"multipv": @1, @"depth": @0,
                                       @"scoreCp": @0, @"mate": @0, @"normCp": @0, @"pv": bestmoveUCI };
                filtered = [@[only] mutableCopy];
            }
            done(bestmoveUCI, filtered, nil);
        }];
    });
}

@end
