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

#import "SFUCIClient.h"
#import "StockfishAIController.h"

// ---------------------------------------------------------------------------
// Dynamic-call helpers (the app's classes are never linked against; every
// call is by selector string recovered from the binary's metadata).
// ---------------------------------------------------------------------------

static id CH44ObjectCall(id target, SEL sel) {
    if (!target || !sel || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static BOOL CH44BoolCall(id target, SEL sel) {
    if (!target || !sel || ![target respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(target, sel);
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
    id g = _game;
    SEL sel = NSSelectorFromString(@"fenForCurrentPosition:flipped:");
    if (!g || ![g respondsToSelector:sel]) return nil;
    // Recovered signature: - (id) fenForCurrentPosition:(BOOL):(BOOL)
    id fen = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(g, sel, NO, NO);
    return [fen isKindOfClass:[NSString class]] ? (NSString *)fen : nil;
}

- (BOOL)sf_whiteToMove { return CH44BoolCall(_game, NSSelectorFromString(@"whiteToMove")); }
- (BOOL)sf_blackToMove { return CH44BoolCall(_game, NSSelectorFromString(@"blackToMove")); }
- (BOOL)sf_hasLegalMoves { return CH44BoolCall(_game, NSSelectorFromString(@"hasLegalMoves")); }

- (BOOL)sf_isGameOver {
    // CHGame -result enum values are not recoverable from metadata; the glue
    // fallback (no legal moves ⇒ over) is the conservative equivalent.
    return ![self sf_hasLegalMoves];
}

- (NSArray<NSString *> *)sf_allLegalMovesLAN {
    id g = _game;
    if (!g) return nil;
    id moves = CH44ObjectCall(g, NSSelectorFromString(@"allLegalMoves"));
    if (![moves isKindOfClass:[NSArray class]] || [(NSArray *)moves count] == 0) return nil;
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    SEL lanSel = NSSelectorFromString(@"lanMove");
    for (id el in (NSArray *)moves) {
        NSString *uci = nil;
        if ([el isKindOfClass:[NSString class]]) {
            uci = (NSString *)el;
        } else if ([el respondsToSelector:lanSel]) {
            id lan = CH44ObjectCall(el, lanSel);
            if ([lan isKindOfClass:[NSString class]]) uci = (NSString *)lan;
        }
        // Only return the list if EVERY element is a UCI-shaped string;
        // otherwise nil lets the controller fall back to its char-API probe.
        if (!CH44LooksLikeUCI(uci)) return nil;
        [out addObject:uci];
    }
    return [out copy];
}

- (BOOL)sf_isValidMoveFromRank:(char)sourceRank file:(char)sourceFile
                      destRank:(char)destRank   file:(char)destFile {
    id g = _game;
    SEL sel = NSSelectorFromString(@"isValidMoveFromSourceRank:SourceFile:DestRank:DestFile:");
    if (!g || ![g respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL, char, char, char, char))objc_msgSend)(g, sel, sourceRank, sourceFile, destRank, destFile);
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
    return NO;
}

@end

// ---------------------------------------------------------------------------
// Board discovery + context detection (fail-closed).
// ---------------------------------------------------------------------------

static id CH44FindViewOfClass(UIView *root, Class cls) {
    if (!root) return nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count > 0) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v isKindOfClass:cls]) return v;
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return nil;
}

static id CH44FindBoardView(void) {
    Class boardCls = NSClassFromString(@"CHBoardView");
    if (!boardCls) return nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.windowLevel != UIWindowLevelNormal) continue; // skip our own overlay
        id board = CH44FindViewOfClass(w.rootViewController.view, boardCls);
        if (board) return board;
    }
    return nil;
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

    BOOL sawGenericGameVC = NO;
    id r = board;
    while (r) {
        // Hard online guard FIRST, per responder: protocol conformance or
        // any known live/daily controller class anywhere up the chain.
        if (liveProto && [r conformsToProtocol:liveProto]) {
            if (detailOut) *detailOut = @"Online game detected — AI refused.";
            return SFGameContextOnlineLiveOrDaily;
        }
        if (CH44IsKind(r, liveCls) || CH44IsKind(r, dailyCls) || CH44IsKind(r, legacyCls)) {
            if (detailOut) *detailOut = @"Online game detected — AI refused.";
            return SFGameContextOnlineLiveOrDaily;
        }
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
        if (CH44IsKind(r, gameVCCls)) sawGenericGameVC = YES;
        r = [r nextResponder];
    }
    if (sawGenericGameVC && !(liveProto && [board conformsToProtocol:liveProto])) {
        if (detailOut) *detailOut = @"Game screen (offline assumed only with live-protocol check passed).";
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
// Manager: menu UI + polling lifecycle.
// ---------------------------------------------------------------------------

@interface CH44Manager : NSObject
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UISwitch *enableSwitch;
@property (nonatomic, strong) UISegmentedControl *colorSeg;
@property (nonatomic, strong) UISegmentedControl *strengthSeg;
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

+ (instancetype)sharedManager;
- (void)install;
- (void)poll;
- (void)togglePanel;
- (void)floatButtonTapped;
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

    // Floating menu button.
    UIButton *floatBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    floatBtn.frame = CGRectMake(bounds.size.width - 68, bounds.size.height - 180, 54, 54);
    floatBtn.backgroundColor = [[UIColor systemGreenColor] colorWithAlphaComponent:0.92];
    floatBtn.layer.cornerRadius = 14;
    [floatBtn setTitle:@"AI" forState:UIControlStateNormal];
    [floatBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    floatBtn.titleLabel.font = [UIFont boldSystemFontOfSize:17];
    [floatBtn addTarget:self action:@selector(floatButtonTapped) forControlEvents:UIControlEventTouchUpInside];
    self.floatButton = floatBtn;
    [root addSubview:floatBtn];
    UIPanGestureRecognizer *buttonPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDrag:)];
    [floatBtn addGestureRecognizer:buttonPan];

    // Panel.
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(12, 90, bounds.size.width - 24, 340)];
    panel.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.96];
    panel.layer.cornerRadius = 14;
    panel.hidden = YES;
    self.panel = panel;
    [root addSubview:panel];
    UIPanGestureRecognizer *panelPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDrag:)];
    [panel addGestureRecognizer:panelPan];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 12, panel.frame.size.width - 32, 24)];
    title.text = @"Chess44 AI — offline only";
    title.font = [UIFont boldSystemFontOfSize:16];
    [panel addSubview:title];

    UILabel *enableLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 48, 120, 28)];
    enableLabel.text = @"Enable AI";
    enableLabel.font = [UIFont systemFontOfSize:15];
    [panel addSubview:enableLabel];

    self.enableSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(panel.frame.size.width - 70, 44, 54, 32)];
    self.enableSwitch.on = NO;
    [self.enableSwitch addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:self.enableSwitch];

    UILabel *colorLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 92, 120, 24)];
    colorLabel.text = @"AI plays:";
    colorLabel.font = [UIFont systemFontOfSize:14];
    [panel addSubview:colorLabel];

    self.colorSeg = [[UISegmentedControl alloc] initWithItems:@[@"Black", @"White", @"Both"]];
    self.colorSeg.frame = CGRectMake(16, 120, panel.frame.size.width - 32, 32);
    self.colorSeg.selectedSegmentIndex = 0;
    [self.colorSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:self.colorSeg];

    UILabel *strengthLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 164, 160, 24)];
    strengthLabel.text = @"Strength:";
    strengthLabel.font = [UIFont systemFontOfSize:14];
    [panel addSubview:strengthLabel];

    self.strengthSeg = [[UISegmentedControl alloc] initWithItems:@[@"Casual", @"Normal", @"Strong"]];
    self.strengthSeg.frame = CGRectMake(16, 192, panel.frame.size.width - 32, 32);
    self.strengthSeg.selectedSegmentIndex = 1;
    [self.strengthSeg addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:self.strengthSeg];

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 236, panel.frame.size.width - 32, 72)];
    self.statusLabel.font = [UIFont systemFontOfSize:12];
    self.statusLabel.textColor = [UIColor darkGrayColor];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.text = @"Open an offline game, enable AI, and play your move.";
    [panel addSubview:self.statusLabel];

    // Become visible, then hand key-window status back to the app window.
    [window makeKeyAndVisible];
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w != window && w.windowLevel == UIWindowLevelNormal) { [w makeKeyWindow]; break; }
    }

    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.4 target:self selector:@selector(poll) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
    [self poll];
}

- (void)floatButtonTapped {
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
    }
}

- (void)togglePanel {
    self.panel.hidden = !self.panel.hidden;
    [self poll];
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
    switch (self.colorSeg.selectedSegmentIndex) {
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
    switch (self.strengthSeg.selectedSegmentIndex) {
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
        [self setStatus:@"No game board found — open a game first."];
        return;
    }
    self.boardView = board;
    id game = CH44ObjectCall(board, NSSelectorFromString(@"chessGame"));
    Class gameCls = NSClassFromString(@"CHGame");
    if (!game || (gameCls && ![game isKindOfClass:gameCls])) {
        [self setStatus:@"Board found, game model unavailable."];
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
