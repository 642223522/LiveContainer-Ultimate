#import "DecoratedAppSceneViewController.h"
#import "ResizeHandleView.h"
#import "LiveContainerSwiftUI-Swift.h"
#import "AppSceneViewController.h"
#import "UIKitPrivate+MultitaskSupport.h"
#import "PiPManager.h"
#import "VirtualWindowsHostView.h"
#import "../../LiveContainer/Localization.h"
#import "utils.h"

@interface DecoratedAppSceneViewController()
@property(nonatomic) NSArray* activatedVerticalConstraints;
@property(nonatomic) NSString* dataUUID;
@property(nonatomic) int pid;
@property(nonatomic) CGRect originalFrame;
@property(nonatomic) UIBarButtonItem *maximizeButton;
@property(nonatomic) bool isAppTerminationRequested;
// Custom v12: Gnoix-style title bar (icon + status dot + name + scale%).
@property(nonatomic) NSString* bundleId;
@property(nonatomic) UILabel* titleLabel;
@property(nonatomic) UIView* statusDotView;
// Custom v13: compact title bar — cap title-view width so the five
// buttons can never be pushed off/clipped in a narrow window.
@property(nonatomic) UIStackView* titleStackView;
@property(nonatomic) UIImageView* titleIconView;
@property(nonatomic) NSLayoutConstraint* titleWidthConstraint;
@property(nonatomic) BOOL isMigratingToNative;
@property(nonatomic, weak) UIViewController* rootVC;
@property(nonatomic) BOOL titleBarWasNarrow;
@end

@implementation DecoratedAppSceneViewController
- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID rootVC:(UIViewController*)rootVC {
    return [self initWindowName:windowName bundleId:bundleId dataUUID:dataUUID rootVC:rootVC existingSceneVC:nil];
}

- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID rootVC:(UIViewController*)rootVC existingSceneVC:(AppSceneViewController*)existingSceneVC {
    self = [super initWithNibName:nil bundle:nil];
    self.view = [[UIStackView alloc] initWithFrame:self.view.frame];
    [MultitaskDockManager.shared.windowHostingView addSubview:self.view];
    [rootVC addChildViewController:self];
    _rootVC = rootVC;

    _dataUUID = dataUUID;
    _bundleId = bundleId;
    _scaleRatio = 1.0;
    _isMaximized = existingSceneVC ? NO : [NSUserDefaults.lcUserDefaults boolForKey:@"LCLaunchMultitaskMaximized"];
    if (existingSceneVC) {
        // Custom v15: live rehost back into a virtual window — same
        // guest process, just a new decorated shell around it.
        _appSceneVC = existingSceneVC;
        _appSceneVC.delegate = self;
        [_appSceneVC prepareForRehostToNative:NO];
        _pid = _appSceneVC.pid;
    } else {
        _appSceneVC = [[AppSceneViewController alloc] initWithBundleId:bundleId dataUUID:dataUUID delegate:self];
    }
    self.title = windowName;
    [self setupDecoratedView];
    
    [MultitaskDockManager.shared addRunningApp:windowName appUUID:dataUUID view:self.view];
    
    // Custom v12: window menu is built deferred (fresh PID/state on open)
    // and exposed via a visible menu button, not only the title long-press.
    __weak typeof(self) weakSelf = self;
    [self.navigationItem setTitleMenuProvider:^UIMenu *(NSArray<UIMenuElement *> *suggestedActions){
        return [weakSelf buildWindowMenu];
    }];

    // Custom: visible PiP button in the title bar (was only in title menu).
    // PiP is manual only (v10: v9 auto-PiP removed).
    UIImage *pipImage = [UIImage systemImageNamed:@"pip.enter"];
    UIImageConfiguration *pipConfig = [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightMedium];
    pipImage = [pipImage imageWithConfiguration:pipConfig];
    UIBarButtonItem *pipButton = [[UIBarButtonItem alloc] initWithImage:pipImage style:UIBarButtonItemStylePlain target:self action:@selector(togglePiP)];
    pipButton.tintColor = [UIColor systemBlueColor];

    UIImage *minimizeImage = [UIImage systemImageNamed:@"minus.circle"];
    UIImageConfiguration *minimizeConfig = [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightMedium];
    minimizeImage = [minimizeImage imageWithConfiguration:minimizeConfig];
    UIBarButtonItem *minimizeButton = [[UIBarButtonItem alloc] initWithImage:minimizeImage style:UIBarButtonItemStylePlain target:self action:@selector(minimizeWindow)];
    minimizeButton.tintColor = [UIColor systemYellowColor];
    
    NSString *maximizeImageName = _isMaximized ? @"arrow.down.right.and.arrow.up.left.circle" : @"arrow.up.left.and.arrow.down.right.circle";
    UIImage *maximizeImage = [UIImage systemImageNamed:maximizeImageName];
    UIImageConfiguration *maximizeConfig = [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightMedium];
    maximizeImage = [maximizeImage imageWithConfiguration:maximizeConfig];
    self.maximizeButton = [[UIBarButtonItem alloc] initWithImage:maximizeImage style:UIBarButtonItemStylePlain target:self action:@selector(maximizeWindow)];
    self.maximizeButton.tintColor = [UIColor systemGreenColor];
    
    UIImage *closeImage = [UIImage systemImageNamed:@"xmark.circle"];
    UIImageConfiguration *closeConfig = [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightMedium];
    closeImage = [closeImage imageWithConfiguration:closeConfig];
    UIBarButtonItem *closeButton = [[UIBarButtonItem alloc] initWithImage:closeImage style:UIBarButtonItemStylePlain target:self action:@selector(closeWindow)];
    closeButton.tintColor = [UIColor systemRedColor];
    
    // Custom v12: visible menu button (Gnoix title bar: menu/PiP/min/max/close).
    UIImage *menuImage = [UIImage systemImageNamed:@"ellipsis.circle"];
    menuImage = [menuImage imageWithConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightMedium]];
    UIBarButtonItem *menuButton = [[UIBarButtonItem alloc] initWithImage:menuImage style:UIBarButtonItemStylePlain target:nil action:nil];
    menuButton.menu = [self buildWindowMenu];
    // Rebuild on each presentation so PID/toggle states are current.
    menuButton.primaryAction = nil;
    [menuButton setMenu:[self buildWindowMenu]];

    NSArray *barButtonItems = @[closeButton, self.maximizeButton, minimizeButton, pipButton, menuButton];
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"]) {
        // resize handle overlaps the close button, so put the buttons on the left
        self.navigationItem.leftBarButtonItems = barButtonItems;
    } else {
        self.navigationItem.rightBarButtonItems = barButtonItems;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self adjustNavigationBarButtonSpacingWithNegativeSpacing:-16.0 rightMargin:-8.0];
    });

    // Custom v12: icon + green status dot + name (+ scale %) title view.
    [self setupTitleView];
    // Custom v12: double-tap title bar toggles maximize (Gnoix behaviour;
    // guest area untouched to avoid conflicts with guest gestures).
    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(maximizeWindow)];
    doubleTap.numberOfTapsRequired = 2;
    [self.navigationBar addGestureRecognizer:doubleTap];
    // Custom v12: running registry (virtual mode); pid filled in on init.
    [LCRunningGuestRegistry.shared registerGuestWithDataUUID:dataUUID pid:existingSceneVC ? _appSceneVC.pid : 0];
    if (existingSceneVC) {
        [_appSceneVC finishRehost];
    }
    // Custom v12: restore frame handed off by an explicit restart.
    CGRect savedFrame = [LCWindowMenuFacade consumeWindowFrameWithDataUUID:dataUUID];
    if (!CGRectIsEmpty(savedFrame) && !_isMaximized) {
        self.view.frame = savedFrame;
        [self updateOriginalFrame];
    }
    return self;
}

- (void)setupDecoratedView {
    CGFloat navBarHeight = 44;
    BOOL isLandscape = UIInterfaceOrientationIsLandscape(UIApp.statusBarOrientation);
    CGRect frame = CGRectMake(0, 0, isLandscape ? 480 : 320, (isLandscape ? 320 : 480) + navBarHeight);
    CGPoint rootViewCenter = self.view.superview.center;
    frame.origin = CGPointMake(rootViewCenter.x - frame.size.width / 2, rootViewCenter.y - frame.size.height / 2);
    
    if(_isMaximized) {
        CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
        // save origin as normalized coordinates
        frame.origin.x /= maxFrame.size.width;
        frame.origin.y /= maxFrame.size.height;
        self.originalFrame = frame;
    } else {
        self.view.frame = frame;
    }
    
    // Navigation bar
    UINavigationBar *navigationBar = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 0, self.view.frame.size.width, navBarHeight)];
    navigationBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UINavigationItem *navigationItem = [[UINavigationItem alloc] initWithTitle:self.title];
    navigationBar.items = @[navigationItem];
    
    self.view.axis = UILayoutConstraintAxisVertical;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.view.layer.cornerRadius = 10;
    self.view.layer.masksToBounds = YES;

    self.navigationBar = navigationBar;
    self.navigationItem = navigationBar.items.firstObject;
    if (!self.navigationBar.superview) {
        [self.view addArrangedSubview:self.navigationBar];
    }
    
    CGRect contentFrame = CGRectMake(0, 0, self.view.frame.size.width, self.view.frame.size.height - navBarHeight);
    UIView *fixedPositionContentView = [[UIView alloc] initWithFrame:contentFrame];
    self.contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"]) {
        [self.view insertArrangedSubview:fixedPositionContentView atIndex:0];
    } else {
        [self.view addArrangedSubview:fixedPositionContentView];
    }
    [self.view sendSubviewToBack:fixedPositionContentView];
    
    self.contentView = [[UIView alloc] initWithFrame:contentFrame];
    self.contentView.layer.anchorPoint = self.contentView.layer.position = CGPointMake(0, 0);
    self.contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [fixedPositionContentView addSubview:self.contentView];
    
    UIPanGestureRecognizer *moveGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(moveWindow:)];
    moveGesture.minimumNumberOfTouches = 1;
    moveGesture.maximumNumberOfTouches = 1;
    [self.navigationBar addGestureRecognizer:moveGesture];

    // Resize handle (idea stolen from Notes debugging window)
    UIPanGestureRecognizer *resizeGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(resizeWindow:)];
    resizeGesture.minimumNumberOfTouches = 1;
    resizeGesture.maximumNumberOfTouches = 1;
    self.resizeHandle = [[ResizeHandleView alloc] initWithFrame:CGRectMake(self.view.frame.size.width - navBarHeight, self.view.frame.size.height - navBarHeight, navBarHeight, navBarHeight)];
    self.resizeHandle.alpha = _isMaximized ? 0.0 : 1.0;
    [self.resizeHandle addGestureRecognizer:resizeGesture];
    [self.view addSubview:self.resizeHandle];
    
    self.view.layer.borderWidth = _isMaximized ? 0.0 : 1.0;
    self.view.layer.borderColor = UIColor.secondarySystemBackgroundColor.CGColor;
    
    [self attachGuestView];
    
    
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;

    [defaults addObserver:self forKeyPath:@"LCMultitaskBottomWindowBar" options:NSKeyValueObservingOptionNew context:NULL];
    [self updateOriginalFrame];
}



- (void)attachGuestView {
    [self addChildViewController:_appSceneVC];
    [self.view insertSubview:_appSceneVC.view atIndex:0];
    _appSceneVC.view.translatesAutoresizingMaskIntoConstraints = NO;
    [self updateVerticalConstraints];
    [NSLayoutConstraint activateConstraints:@[
        [_appSceneVC.view.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_appSceneVC.view.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];
    [_appSceneVC didMoveToParentViewController:self];
}

// Custom v15: native window never adopted the guest (scene request
// failed) — restore the decorated window around the still-running guest.
- (void)reattachGuestAfterFailedNativeMigration {
    self.isMigratingToNative = NO;
    if (!self.view.superview) {
        [MultitaskDockManager.shared.windowHostingView addSubview:self.view];
    }
    if (!self.parentViewController && self.rootVC) {
        [self.rootVC addChildViewController:self];
        [self didMoveToParentViewController:self.rootVC];
    }
    [_appSceneVC prepareForRehostToNative:NO];
    [self attachGuestView];
    [_appSceneVC finishRehost];
    [MultitaskDockManager.shared addRunningApp:self.title appUUID:self.dataUUID view:self.view];
}

- (void)dealloc {
    @try {
        [NSUserDefaults.lcSharedDefaults removeObserver:self forKeyPath:@"LCMultitaskBottomWindowBar"];
    } @catch (__unused NSException *e) {}
}

// Custom v12: Gnoix-style title view — app icon, green status dot,
// name and current scale percentage.
- (void)setupTitleView {
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 4;

    self.titleStackView = stack;
    UIImage *icon = [LCWindowMenuFacade iconForBundlePath:self.bundleId];
    if (icon) {
        UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
        self.titleIconView = iconView;
        iconView.contentMode = UIViewContentModeScaleAspectFill;
        iconView.clipsToBounds = YES;
        iconView.layer.cornerRadius = 5;
        [iconView.widthAnchor constraintEqualToConstant:20].active = YES;
        [iconView.heightAnchor constraintEqualToConstant:20].active = YES;
        [stack addArrangedSubview:iconView];
    }

    self.statusDotView = [[UIView alloc] init];
    self.statusDotView.backgroundColor = UIColor.systemGreenColor;
    self.statusDotView.layer.cornerRadius = 3;
    [self.statusDotView.widthAnchor constraintEqualToConstant:6].active = YES;
    [self.statusDotView.heightAnchor constraintEqualToConstant:6].active = YES;
    [stack addArrangedSubview:self.statusDotView];

    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    // Name truncates first; buttons never give up space.
    [self.titleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [stack addArrangedSubview:self.titleLabel];
    [self updateTitleLabel];

    self.navigationItem.titleView = stack;
    // Hard cap, tightened per-layout in viewDidLayoutSubviews.
    self.titleWidthConstraint = [stack.widthAnchor constraintLessThanOrEqualToConstant:220];
    self.titleWidthConstraint.active = YES;
}

// Custom v13: keep all five title-bar buttons visible at any window
// width — shrink the title view (hide scale %, then icon, truncate
// name) instead of letting UINavigationBar clip the buttons away.
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat width = self.view.bounds.size.width;
    if (width <= 0) return;
    // Reserve ~150pt for the five compact buttons + margins.
    CGFloat cap = MAX(56, width - 158);
    if (fabs(self.titleWidthConstraint.constant - cap) > 1) {
        self.titleWidthConstraint.constant = cap;
    }
    BOOL narrow = width < 340;
    BOOL veryNarrow = width < 260;
    if (self.titleIconView.hidden != veryNarrow) {
        self.titleIconView.hidden = veryNarrow;
    }
    if (self.statusDotView.hidden != veryNarrow) {
        self.statusDotView.hidden = veryNarrow;
    }
    // Scale % is the first thing dropped when narrow.
    if (narrow != self.titleBarWasNarrow) {
        self.titleBarWasNarrow = narrow;
        [self updateTitleLabel];
    }
}

- (void)updateTitleLabel {
    BOOL narrow = self.view.bounds.size.width > 0 && self.view.bounds.size.width < 340;
    if (self.scaleRatio != 1.0 && !narrow) {
        self.titleLabel.text = [NSString stringWithFormat:@"%@ · %d%%", self.title, (int)lround(self.scaleRatio * 100)];
    } else {
        self.titleLabel.text = self.title;
    }
}

// Custom v12: full window menu, built deferred so PID and toggle states
// are computed fresh every time it opens.
- (UIMenu *)buildWindowMenu {
    __weak typeof(self) weakSelf = self;
    UIDeferredMenuElement *deferred = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        completion([weakSelf windowMenuItems]);
    }];
    NSString *pidText = weakSelf.appSceneVC.isAppRunning
        ? [NSString stringWithFormat:@"PID: %d", weakSelf.appSceneVC.pid]
        : NSLocalizedString(@"lc.multitaskAppWindow.appTerminated", nil);
    return [UIMenu menuWithTitle:pidText children:@[deferred]];
}

- (NSArray<UIMenuElement *> *)windowMenuItems {
    __weak typeof(self) weakSelf = self;
    BOOL running = self.appSceneVC.isAppRunning;
    NSMutableArray<UIMenuElement *> *items = [NSMutableArray array];

    NSString *copyTitle = [NSString stringWithFormat:@"%@ (%d)", @"lc.multitask.copyPid".loc, self.appSceneVC.pid];
    UIAction *copyPid = [UIAction actionWithTitle:copyTitle image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(UIAction *action) {
        UIPasteboard.generalPasteboard.string = @(weakSelf.appSceneVC.pid).stringValue;
    }];
    copyPid.attributes = running ? 0 : UIMenuElementAttributesDisabled;
    [items addObject:copyPid];

    UIAction *jit = [UIAction actionWithTitle:@"StikDebug JIT" image:[UIImage systemImageNamed:@"bolt.fill"] identifier:nil handler:^(UIAction *action) {
        [LCWindowMenuFacade openJITWithPid:weakSelf.appSceneVC.pid];
    }];
    jit.attributes = running ? 0 : UIMenuElementAttributesDisabled;
    [items addObject:jit];

    // Custom v14: switch this guest into a native system window.
    // Live rehost, no restart (v15, Gnoix-style same-VC adoption);
    // label says so honestly.
    UIAction *toNative = [UIAction actionWithTitle:@"在独立系统窗口打开（原生分屏）" image:[UIImage systemImageNamed:@"rectangle.split.2x1"] identifier:nil handler:^(UIAction *action) {
        [weakSelf switchToNativeWindow];
    }];
    toNative.attributes = (running && UIApplication.sharedApplication.supportsMultipleScenes) ? 0 : UIMenuElementAttributesDisabled;
    [items addObject:toNative];

    BOOL pipActive = [PiPManager.shared isPiPWithVC:self.appSceneVC];
    UIAction *pip = [UIAction actionWithTitle:@"lc.multitask.enablePip".loc image:[UIImage systemImageNamed:@"pip.enter"] identifier:nil handler:^(UIAction *action) {
        [weakSelf togglePiP];
    }];
    pip.state = pipActive ? UIMenuElementStateOn : UIMenuElementStateOff;
    pip.attributes = running ? 0 : UIMenuElementAttributesDisabled;
    [items addObject:pip];

    // Per-window keep-alive: reference-counted in the manager, never
    // fights the global toggle or auto-restart.
    BOOL keepAliveOn = [LCWindowMenuFacade isWindowKeepAlive:self.dataUUID];
    UIAction *keepAlive = [UIAction actionWithTitle:@"后台保活运行" image:[UIImage systemImageNamed:@"heart.fill"] identifier:nil handler:^(UIAction *action) {
        [LCWindowMenuFacade setWindowKeepAlive:!keepAliveOn windowId:weakSelf.dataUUID];
    }];
    keepAlive.state = keepAliveOn ? UIMenuElementStateOn : UIMenuElementStateOff;
    [items addObject:keepAlive];

    // Discrete scale steps plus the existing fine slider.
    NSMutableArray<UIMenuElement *> *scaleItems = [NSMutableArray array];
    for (NSNumber *step in @[@0.5, @0.75, @1.0, @1.25, @1.5, @2.0]) {
        CGFloat value = step.doubleValue;
        UIAction *scaleAction = [UIAction actionWithTitle:[NSString stringWithFormat:@"%d%%", (int)lround(value * 100)] image:nil identifier:nil handler:^(UIAction *action) {
            [weakSelf applyScale:value];
        }];
        scaleAction.state = fabs(weakSelf.scaleRatio - value) < 0.01 ? UIMenuElementStateOn : UIMenuElementStateOff;
        [scaleItems addObject:scaleAction];
    }
    [scaleItems addObject:[UICustomViewMenuElement elementWithViewProvider:^UIView *(UICustomViewMenuElement *element) {
        return [weakSelf scaleSliderViewWithTitle:@"lc.multitask.scale".loc min:0.5 max:2.0 value:weakSelf.scaleRatio stepInterval:0.01];
    }]];
    [items addObject:[UIMenu menuWithTitle:@"lc.multitask.scale".loc image:[UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right"] identifier:nil options:0 children:scaleItems]];

    UIAction *swap = [UIAction actionWithTitle:@"切换横竖屏比例" image:[UIImage systemImageNamed:@"rectangle.2.swap"] identifier:nil handler:^(UIAction *action) {
        [weakSelf swapWindowOrientation];
    }];
    swap.attributes = self.isMaximized ? UIMenuElementAttributesDisabled : 0;
    [items addObject:swap];

    UIAction *restart = [UIAction actionWithTitle:@"重启进程" image:[UIImage systemImageNamed:@"arrow.clockwise"] identifier:nil handler:^(UIAction *action) {
        [weakSelf restartGuest];
    }];
    restart.attributes = running ? 0 : UIMenuElementAttributesDisabled;
    [items addObject:restart];

    return items;
}

- (void)applyScale:(CGFloat)value {
    self.scaleRatio = value;
    self.appSceneVC.scaleRatio = value;
    if (self.appSceneVC.usesHostingControllerAPI) {
        self.appSceneVC.contentView.transform = CGAffineTransformMakeScale(value, value);
    } else {
        self.appSceneVC.contentView.layer.sublayerTransform = CATransform3DMakeScale(value, value, 1.0);
    }
    [self updateTitleLabel];
    __weak typeof(self) weakSelf = self;
    [self.appSceneVC updateFrameWithSettingsBlock:^(UIMutableApplicationSceneSettings *settings) {
        if (weakSelf.isMaximized) {
            [weakSelf updateMaximizedSafeAreaWithSettings:settings];
        } else {
            settings.peripheryInsets = UIEdgeInsetsZero;
            settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
        }
    }];
}

// Custom v12: windowed-mode orientation swap (width/height exchange,
// clamped to the host window). Maximized host rotation is out of scope.
- (void)swapWindowOrientation {
    if (self.isMaximized) return;
    CGRect frame = self.view.frame;
    CGPoint center = self.view.center;
    CGSize swapped = CGSizeMake(frame.size.height, frame.size.width);
    CGRect bounds = UIEdgeInsetsInsetRect(self.view.window.bounds, self.view.window.safeAreaInsets);
    swapped.width = MIN(swapped.width, bounds.size.width);
    swapped.height = MIN(swapped.height, bounds.size.height);
    CGRect newFrame = CGRectMake(center.x - swapped.width / 2, center.y - swapped.height / 2, swapped.width, swapped.height);
    newFrame.origin.x = MAX(bounds.origin.x, MIN(newFrame.origin.x, CGRectGetMaxX(bounds) - newFrame.size.width));
    newFrame.origin.y = MAX(bounds.origin.y, MIN(newFrame.origin.y, CGRectGetMaxY(bounds) - newFrame.size.height));
    [UIView animateWithDuration:0.3 animations:^{
        self.view.frame = newFrame;
        [self.view layoutIfNeeded];
    }];
    [self updateOriginalFrame];
    __weak typeof(self) weakSelf = self;
    [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
        [weakSelf updateWindowedFrameWithSettings:settings];
    }];
}

// Custom v12: explicit restart — save frame, terminate as manual close
// (so auto-restart does not also fire), relaunch via the facade which
// waits for the old pid to die. No double-launch, no toggle interference.
- (void)restartGuest {
    if (!self.appSceneVC.isAppRunning) return;
    [LCWindowMenuFacade saveWindowFrame:self.view.frame dataUUID:self.dataUUID];
    int32_t pid = self.appSceneVC.pid;
    NSString *bundleId = self.bundleId;
    NSString *dataUUID = self.dataUUID;
    [self closeWindow];
    [LCWindowMenuFacade restartGuestWithBundleId:bundleId dataUUID:dataUUID pid:pid];
}

// Stolen from UIKitester
- (UIView *)scaleSliderViewWithTitle:(NSString *)title min:(CGFloat)minValue max:(CGFloat)maxValue value:(CGFloat)initialValue stepInterval:(CGFloat)step {
    UIView *containerView = [[UIView alloc] init];
    containerView.translatesAutoresizingMaskIntoConstraints = NO;
    containerView.exclusiveTouch = YES;

    UIStackView *stackView = [[UIStackView alloc] init];
    stackView.axis = UILayoutConstraintAxisVertical;
    stackView.spacing = 0.0;
    stackView.translatesAutoresizingMaskIntoConstraints = NO;
    [containerView addSubview:stackView];
    
    [NSLayoutConstraint activateConstraints:@[
        [stackView.topAnchor constraintEqualToAnchor:containerView.topAnchor constant:10.0],
        [stackView.bottomAnchor constraintEqualToAnchor:containerView.bottomAnchor constant:-8.0],
        [stackView.leadingAnchor constraintEqualToAnchor:containerView.leadingAnchor constant:16.0],
        [stackView.trailingAnchor constraintEqualToAnchor:containerView.trailingAnchor constant:-16.0]
    ]];
    
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [UIFont boldSystemFontOfSize:12.0];
    [stackView addArrangedSubview:label];
    
    _UIPrototypingMenuSlider *slider = [[_UIPrototypingMenuSlider alloc] init];
    slider.minimumValue = minValue;
    slider.maximumValue = maxValue;
    slider.value = initialValue;
    slider.stepSize = step;
    
    NSLayoutConstraint *sliderHeight = [slider.heightAnchor constraintEqualToConstant:40.0];
    sliderHeight.active = YES;
    
    [stackView addArrangedSubview:slider];
    
    [slider addTarget:self action:@selector(scaleSliderChanged:) forControlEvents:UIControlEventValueChanged];
    
    return containerView;
}

- (void)scaleSliderChanged:(_UIPrototypingMenuSlider *)slider {
    [self applyScale:slider.value];
}

// Custom v15: virtual → native LIVE switch (no restart).
- (void)switchToNativeWindow {
    if (self.isMigratingToNative || !self.appSceneVC.isAppRunning) return;
    if (!UIApplication.sharedApplication.supportsMultipleScenes) return;
    self.isMigratingToNative = YES;
    NSString *dataUUID = self.dataUUID;
    NSString *bundleId = self.bundleId;
    NSString *displayName = self.title;
    if ([PiPManager.shared isPiPWithVC:self.appSceneVC]) {
        [PiPManager.shared stopPiP];
    }
    // Custom v15: LIVE migration — detach the same guest scene VC and
    // hand it to the native SwiftUI window for adoption. Guest process
    // keeps running; registry/keep-alive (keyed by dataUUID) untouched.
    // Facade keeps this shell for fallback if adoption never happens.
    [_appSceneVC prepareForRehostToNative:YES];
    [LCWindowMenuFacade stashSceneVCForNativeAdoption:_appSceneVC dataUUID:dataUUID decorated:self];
    [_appSceneVC willMoveToParentViewController:nil];
    [_appSceneVC.view removeFromSuperview];
    [_appSceneVC removeFromParentViewController];
    [self.view removeFromSuperview];
    [self willMoveToParentViewController:nil];
    [self removeFromParentViewController];
    [MultitaskDockManager.shared removeRunningApp:dataUUID];
    [LCWindowMenuFacade openNativeWindowForAdoptionWithDisplayName:displayName bundleId:bundleId dataUUID:dataUUID];
}

// Custom: title-bar PiP toggle.
- (void)togglePiP {
    if ([PiPManager.shared isPiPWithVC:self.appSceneVC]) {
        [PiPManager.shared stopPiP];
    } else if (self.appSceneVC.isAppRunning) {
        [PiPManager.shared startPiPWithVC:self.appSceneVC];
    }
}

- (void)closeWindow {
    _isAppTerminationRequested = true;
    if([_appSceneVC isAppRunning]) {
        [_appSceneVC terminate];
    } else {
        [self appSceneVCAppDidExit:self.appSceneVC];
    }
}

- (void)minimizeWindow {
    if (self.view.hidden) return;
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.alpha = 0;
        self.view.transform = CGAffineTransformMakeScale(0.1, 0.1);
    } completion:^(BOOL finished) {
        if (!finished) return;
        self.view.hidden = YES;
        self.view.transform = CGAffineTransformIdentity;
        [self.view.superview sendSubviewToBack:self.view];
    }];
}

- (void)minimizeWindowPiP {
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.alpha = 0;
    } completion:^(BOOL finished) {
        self.view.hidden = YES;
    }];
}

- (void)unminimizeWindowPiP {
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.hidden = NO;
        self.view.alpha = 1;
    } completion:nil];
}

- (void)maximizeWindow {
    void (^updateSettingsBlock)(UIMutableApplicationSceneSettings *settings);
    
    [self.view layoutIfNeeded];
    if (self.isMaximized) {
        updateSettingsBlock = ^(UIMutableApplicationSceneSettings *settings) {
            [self updateWindowedFrameWithSettings:settings];
        };
        CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
        CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width, self.originalFrame.origin.y * maxFrame.size.height, self.originalFrame.size.width, self.originalFrame.size.height);
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.view.frame = newFrame;
            self.view.layer.borderWidth = 1;
            self.resizeHandle.alpha = 1;
            
            [self.appSceneVC updateSettingsWithBlock:updateSettingsBlock];
            
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
            self.isMaximized = NO;
            UIImage *maximizeImage = [UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right.circle"];
            UIImageConfiguration *maximizeConfig = [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightMedium];
            self.maximizeButton.image = [maximizeImage imageWithConfiguration:maximizeConfig];
        }];
    } else {
        updateSettingsBlock = ^(UIMutableApplicationSceneSettings *settings) {
            [self updateMaximizedFrameWithSettings:settings];
        };
        [self updateOriginalFrame];
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.isMaximized = YES;
            [self updateVerticalConstraints];
            
            self.view.layer.borderWidth = 0;
            self.resizeHandle.alpha = 0;
            
            [self.appSceneVC updateSettingsWithBlock:updateSettingsBlock];
            
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
            UIImage *restoreImage = [UIImage systemImageNamed:@"arrow.down.right.and.arrow.up.left.circle"];
            UIImageConfiguration *restoreConfig = [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightMedium];
            self.maximizeButton.image = [restoreImage imageWithConfiguration:restoreConfig];
        }];
    }
}

- (void)appSceneVCAppDidExit:(AppSceneViewController*)vc {
    // Custom v14: window-mode switch — facade owns dock/registry/
    // keep-alive hand-off to the relaunched native guest; only tear
    // down this decorated shell (avoid racing the facade's dock add).
    if (self.isMigratingToNative) {
        self.view.layer.masksToBounds = NO;
        [UIView transitionWithView:self.view duration:0.4 options:UIViewAnimationOptionTransitionCurlUp animations:^{
            self.view.hidden = YES;
        } completion:^(BOOL b){
            [self.view removeFromSuperview];
        }];
        return;
    }
    // Custom v10 false-exit guard: guest process still alive and nobody
    // asked to close it — keep the window, do not auto-restart.
    if(!_isAppTerminationRequested && vc.isAppRunning) {
        return;
    }
    // Custom: auto-restart toggles (unset means on) also skip the terminated
    // screen so MultitaskRelaunchManager can relaunch the guest.
    NSUserDefaults *sharedDefaults = NSUserDefaults.lcSharedDefaults;
    BOOL autoRestartOn = ([sharedDefaults objectForKey:@"LCBackgroundAutoRestartEnabled"] == nil
                            || [sharedDefaults boolForKey:@"LCBackgroundAutoRestartEnabled"])
        || ([sharedDefaults objectForKey:@"LCCrashAutoReconnectEnabled"] == nil
            || [sharedDefaults boolForKey:@"LCCrashAutoReconnectEnabled"]);
    BOOL skipTerminationScreen = [sharedDefaults boolForKey:@"LCSkipTerminatedScreen"] || autoRestartOn;
    BOOL isManual = _isAppTerminationRequested;
    // Custom v12: guest really exited — drop running dot and any
    // per-window keep-alive request held by this window.
    [LCRunningGuestRegistry.shared unregisterGuestWithDataUUID:self.dataUUID];
    [LCWindowMenuFacade setWindowKeepAlive:NO windowId:self.dataUUID];
    self.statusDotView.backgroundColor = UIColor.systemGrayColor;
    if(isManual || skipTerminationScreen) {
        
        MultitaskDockManager *dock = [MultitaskDockManager shared];
        [dock removeRunningApp:self.dataUUID];
        
        self.view.layer.masksToBounds = NO;
        [UIView transitionWithView:self.view duration:0.4 options:UIViewAnimationOptionTransitionCurlUp animations:^{
            self.view.hidden = YES;
        } completion:^(BOOL b){
            [self.view removeFromSuperview];
        }];
        
        if(skipTerminationScreen) {
            [MultitaskRelaunchManager scheduleRelaunchIfNeededWithBundleId:self.appSceneVC.bundleId dataUUID:self.dataUUID isManualTermination:isManual pid:self.appSceneVC.pid];
        }
    } else {
        UILabel *label = [[UILabel alloc] initWithFrame:self.view.bounds];
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        label.lineBreakMode = NSLineBreakByWordWrapping;
        label.numberOfLines = 0;
        label.text = NSLocalizedString(@"lc.multitaskAppWindow.appTerminated", @"");
        label.textAlignment = NSTextAlignmentCenter;
        [self.view insertSubview:label atIndex:0];
    }
}

- (void)appSceneVC:(AppSceneViewController*)vc didInitializeWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if(error) {
            [vc appTerminationCleanUp];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"lc.common.error".loc message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.copy".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
                UIPasteboard.generalPasteboard.string = error.localizedDescription;
            }]];
            [self presentViewController:alert animated:YES completion:nil];
        } else {
            self.pid = vc.pid;
            [LCRunningGuestRegistry.shared registerGuestWithDataUUID:self.dataUUID pid:vc.pid];
            self.statusDotView.backgroundColor = UIColor.systemGreenColor;
            [self updateOriginalFrame];
            if (self.pidAvailableHandler) {
                self.pidAvailableHandler(@(self.pid), nil);
            }
        }
    });
}

- (void)appSceneVCWillActivateScene:(AppSceneViewController *)vc {
    // Set up initial settings such as frame, safe area, etc
    [self appSceneVC:vc didUpdateFromSettings:vc.presenter.scene.settings.mutableCopy transitionContext:nil lifecycleActionType:0];
}

- (void)appSceneVC:(AppSceneViewController*)vc didUpdateFromSettings:(UIMutableApplicationSceneSettings *)baseSettings transitionContext:(id)newContext lifecycleActionType:(uint32_t)actionType {
    [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
        settings.userInterfaceStyle = baseSettings.userInterfaceStyle;
        settings.interfaceOrientation = baseSettings.interfaceOrientation;
        settings.deviceOrientation = baseSettings.deviceOrientation;
        settings.foreground = YES;
        
        if(self.isMaximized) {
            [self updateMaximizedFrameWithSettings:settings];
        } else {
            [self updateWindowedFrameWithSettings:settings];
        }
        CGRect newFrame = CGRectMake(0, 0, self.view.bounds.size.width, self.view.bounds.size.height - self.navigationBar.frame.size.height/self.scaleRatio);
        
        if(UIInterfaceOrientationIsLandscape(baseSettings.interfaceOrientation)) {
            settings.frame = CGRectMake(0, 0, newFrame.size.height, newFrame.size.width);
        } else {
            settings.frame = CGRectMake(0, 0, newFrame.size.width, newFrame.size.height);
        }
    }];
}

- (void)adjustNavigationBarButtonSpacingWithNegativeSpacing:(CGFloat)spacing rightMargin:(CGFloat)margin {
    if (!self.navigationBar) return;
    [self findAndAdjustButtonBarStackView:self.navigationBar withSpacing:spacing rightMargin:margin];
}

- (void)findAndAdjustButtonBarStackView:(UIView *)view withSpacing:(CGFloat)spacing rightMargin:(CGFloat)margin {
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:NSClassFromString(@"_UIButtonBarStackView")]) {
            if ([subview respondsToSelector:@selector(setSpacing:)]) {
                [(_UIButtonBarStackView *)subview setSpacing:spacing];
            }
            
            if (subview.superview) {
                for (NSLayoutConstraint *constraint in subview.superview.constraints) {
                    if ((constraint.firstItem == subview && constraint.firstAttribute == NSLayoutAttributeTrailing) ||
                        (constraint.secondItem == subview && constraint.secondAttribute == NSLayoutAttributeTrailing)) {
                        constraint.constant = (constraint.firstItem == subview) ? -margin : margin;
                        break;
                    }
                }
                
                [subview setNeedsLayout];
                [subview.superview setNeedsLayout];
            }
            
            return;
        }
        
        [self findAndAdjustButtonBarStackView:subview withSpacing:spacing rightMargin:margin];
    }
}


- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    [self.view layoutIfNeeded];
    [UIView animateWithDuration:0.3 animations:^{
        BOOL bottomWindowBar = [change[NSKeyValueChangeNewKey] boolValue];
        if(bottomWindowBar) {
            self.navigationItem.leftBarButtonItems = self.navigationItem.rightBarButtonItems;
            self.navigationItem.rightBarButtonItems = nil;
            [self.view addArrangedSubview:self.navigationBar];
        } else {
            self.navigationItem.rightBarButtonItems = self.navigationItem.leftBarButtonItems;
            self.navigationItem.leftBarButtonItems = nil;
            [self.view insertArrangedSubview:self.navigationBar atIndex:0];
        }
        
        [self updateVerticalConstraints];
        [self adjustNavigationBarButtonSpacingWithNegativeSpacing:-16.0 rightMargin:-8.0];
        
        if(_isMaximized) {
            [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                [self updateMaximizedFrameWithSettings:settings];
            }];
        }
        [self.view layoutIfNeeded];
    }];
}

- (void)moveWindow:(UIPanGestureRecognizer*)sender {
    if(_isMaximized) return;
    
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];

    self.view.center = CGPointMake(self.view.center.x + point.x, self.view.center.y + point.y);
    [self updateOriginalFrame];
}

- (void)resizeWindow:(UIPanGestureRecognizer*)sender {
    if(_isMaximized) return;
    
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];

    CGRect frame = self.view.frame;
    frame.size.width = MAX(50, frame.size.width + point.x);
    frame.size.height = MAX(50, frame.size.height + point.y);
    self.view.frame = frame;
    [self updateOriginalFrame];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    // FIXME: how to bring view to front when touching the passthrough view?
    [self.view.superview bringSubviewToFront:self.view];
}

- (void)updateVerticalConstraints {
    [self.view layoutIfNeeded];
    [UIView animateWithDuration:0.3 animations:^{
        BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
        BOOL hideWindowBar = MultitaskDockManager.shared.isCollapsed && self.isMaximized;
        CGFloat navBarHeight = hideWindowBar ? 0 : 44;
        self.navigationBar.alpha = hideWindowBar ? 0 : 1;
        self.navigationBar.hidden = hideWindowBar;
        
        // Update safe area insets
        if(self.isMaximized) {
            self.appSceneVC.shouldSkipDebounceOnce = YES;
            __weak typeof(self) weakSelf = self;
            [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                [weakSelf updateMaximizedFrameWithSettings:settings];
            }];
        }
        
        [NSLayoutConstraint deactivateConstraints:self.activatedVerticalConstraints];
        if(bottomWindowBar) {
            self.activatedVerticalConstraints = @[
                [self.appSceneVC.view.topAnchor constraintEqualToAnchor:self.view.topAnchor],
                [self.appSceneVC.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-navBarHeight],
                [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight]
            ];
        } else {
            self.activatedVerticalConstraints = @[
                [self.appSceneVC.view.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:navBarHeight],
                [self.appSceneVC.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
                [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight]
            ];
        }
        [NSLayoutConstraint activateConstraints:self.activatedVerticalConstraints];

        [self.view layoutIfNeeded];
    }];
}

- (UIEdgeInsets)updateMaximizedSafeAreaWithSettings:(UIMutableApplicationSceneSettings *)settings {
    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    UIEdgeInsets safeAreaInsets = self.view.window.safeAreaInsets;
    if(self.navigationBar.hidden) {
        settings.peripheryInsets = safeAreaInsets;
        safeAreaInsets = UIEdgeInsetsZero;
    } else if(bottomWindowBar) {
        // allow the control bar to overlap the bottom safe area
        safeAreaInsets.bottom = 0;
        settings.peripheryInsets = safeAreaInsets;
        safeAreaInsets.top = safeAreaInsets.left = safeAreaInsets.right = 0;
    } else {
        settings.peripheryInsets = UIEdgeInsetsMake(0, safeAreaInsets.left, safeAreaInsets.bottom, safeAreaInsets.right);
        safeAreaInsets.bottom = safeAreaInsets.left = safeAreaInsets.right = 0;
    }
    
    // scale peripheryInsets to match the scale ratio
    settings.peripheryInsets = UIEdgeInsetsMake(settings.peripheryInsets.top/_scaleRatio, settings.peripheryInsets.left/_scaleRatio, settings.peripheryInsets.bottom/_scaleRatio, settings.peripheryInsets.right/_scaleRatio);
    if(UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPad) {
        UIInterfaceOrientation currentOrientation = UIApp.statusBarOrientation;
        if(UIInterfaceOrientationIsLandscape(currentOrientation)) {
            safeAreaInsets.top = 0;
        }
        settings.safeAreaInsetsPortrait = LCUIEdgeInsetsRotateToOrientation(settings.peripheryInsets, currentOrientation);

    } else {
        settings.safeAreaInsetsPortrait = UIEdgeInsetsMake(settings.peripheryInsets.top, settings.peripheryInsets.left, settings.peripheryInsets.bottom, settings.peripheryInsets.right);
    }
    
    safeAreaInsets.bottom = 0;
    return safeAreaInsets;
}

- (void)updateMaximizedFrameWithSettings:(UIMutableApplicationSceneSettings *)settings {
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, [self updateMaximizedSafeAreaWithSettings:settings]);
    self.view.frame = maxFrame;
}

- (void)updateWindowedFrameWithSettings:(UIMutableApplicationSceneSettings *)settings {
    UIEdgeInsets safeAreaInsets = self.view.window.safeAreaInsets;
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, safeAreaInsets);
    settings.peripheryInsets = UIEdgeInsetsZero;
    settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
    
    CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width, self.originalFrame.origin.y * maxFrame.size.height, self.originalFrame.size.width, self.originalFrame.size.height);
    CGPoint center = self.view.center;
    CGRect frame = CGRectZero;
    frame.size.width = MIN(newFrame.size.width, maxFrame.size.width);
    frame.size.height = MIN(newFrame.size.height, maxFrame.size.height);
    CGFloat oobOffset = MAX(30, frame.size.width - 30);
    frame.origin.x = MAX(maxFrame.origin.x - oobOffset, MIN(CGRectGetMaxX(maxFrame) - frame.size.width + oobOffset, center.x - frame.size.width / 2));
    frame.origin.y = MAX(maxFrame.origin.y, MIN(center.y - frame.size.height / 2, CGRectGetMaxY(maxFrame) - frame.size.height));
    [UIView animateWithDuration:0.3 animations:^{
        self.view.frame = frame;
    }];
}

- (void)updateOriginalFrame {
    if(_isMaximized) return;
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
    // save origin as normalized coordinates
    self.originalFrame = CGRectMake(self.view.frame.origin.x / maxFrame.size.width, self.view.frame.origin.y / maxFrame.size.height, self.view.frame.size.width, self.view.frame.size.height);
}

@end
