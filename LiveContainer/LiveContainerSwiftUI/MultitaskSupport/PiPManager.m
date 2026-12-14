//
//  PiPManager.m
//  LiveContainer
//
//  Created by s s on 2025/6/3.
//
#include "PiPManager.h"
#include "AppSceneViewController.h"
#include "DecoratedAppSceneViewController.h"
#include "../../LiveContainer/utils.h"

API_AVAILABLE(ios(16.0))
@interface PiPManager()
@property(nonatomic, strong) UIView *pipVideoCallContentView;
@property(nonatomic, strong) AVPictureInPictureVideoCallViewController *pipVideoCallViewController;
@property(nonatomic, strong) AVPictureInPictureController *pipController;
@property(nonatomic) AppSceneViewController* displayingVC;
// Custom: weak registry of decorated windows for auto-PiP on background.
@property(nonatomic, strong) NSHashTable<DecoratedAppSceneViewController*> *decoratedVCs;
// Custom v10: foreground return asked to end PiP while it was still
// starting; honored as soon as PiP actually starts.
@property(nonatomic) BOOL pendingStopOnStart;
@end


@implementation PiPManager
API_AVAILABLE(ios(16.0))
static PiPManager* sharedInstance = nil;

+ (instancetype)shared {
    if(!sharedInstance)
        sharedInstance = [[self alloc] init];
    return sharedInstance;
}

- (DecoratedAppSceneViewController *)displayingDecoratedVC {
    return (id)self.displayingVC.delegate;
}

- (BOOL)isPiP {
    return self.pipController.isPictureInPictureActive;
}

- (BOOL)isPiPWithVC:(AppSceneViewController*)vc {
    return self.pipController.isPictureInPictureActive && self.displayingVC == vc;
}

- (BOOL)isPiPWithDecoratedVC:(UIViewController*)vc {
    return self.pipController.isPictureInPictureActive && self.displayingDecoratedVC == vc;
}

- (instancetype)init {
    self = [super init];
    if(self) {
        NSError* error = nil;
        [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:&error];
        [[AVAudioSession sharedInstance] setActive:YES withOptions:1 error:&error];
        // Custom: auto-PiP for the frontmost guest when host enters background.
        self.decoratedVCs = [NSHashTable weakObjectsHashTable];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(hostDidEnterBackground)
                                                     name:UIApplicationDidEnterBackgroundNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(hostWillEnterForeground)
                                                     name:UIApplicationWillEnterForegroundNotification
                                                   object:nil];
    }
    return self;
}

// Custom
- (void)registerDecoratedVC:(DecoratedAppSceneViewController*)vc {
    [self.decoratedVCs addObject:vc];
}

// Custom
- (void)hostDidEnterBackground {
    if(self.isPiP) {
        return;
    }
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;
    // Custom v10: PiP is manual by default; auto-PiP only when the user
    // explicitly turned 自动画中画 on.
    if(![defaults boolForKey:@"LCAutoPiPOnBackground"]) {
        return;
    }
    DecoratedAppSceneViewController *frontmost = nil;
    NSInteger frontmostIndex = -1;
    for(DecoratedAppSceneViewController *vc in self.decoratedVCs) {
        UIView *view = vc.view;
        if(!view.window || view.hidden || view.alpha < 0.5 || !vc.appSceneVC.isAppRunning) {
            continue;
        }
        NSInteger index = [view.superview.subviews indexOfObject:view];
        if(index != NSNotFound && index > frontmostIndex) {
            frontmostIndex = index;
            frontmost = vc;
        }
    }
    if(frontmost) {
        [self startPiPWithVC:frontmost.appSceneVC];
    }
}

// Custom: returning to foreground ends PiP and restores the guest window
// (LCAutoEndPiPOnForeground, unset means on).
// v10 fix: isPictureInPictureActive is still NO while PiP is starting, so
// the old check missed that window and PiP finished starting in the
// foreground. Now any displaying VC counts, and a stop requested during
// start is replayed from DidStart.
- (void)hostWillEnterForeground {
    if(!self.displayingVC && !self.isPiP) {
        return;
    }
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;
    if([defaults objectForKey:@"LCAutoEndPiPOnForeground"]
       && ![defaults boolForKey:@"LCAutoEndPiPOnForeground"]) {
        return;
    }
    if(self.isPiP) {
        [self stopPiP];
    } else {
        self.pendingStopOnStart = YES;
        // Also try stopping now; harmless if PiP has not started yet.
        [self stopPiP];
    }
}

- (void)startPiPWithVC:(AppSceneViewController*)vc {
    self.pendingStopOnStart = NO;
    [self.pipController stopPictureInPicture];
    if(self.displayingVC) {
        [self.displayingDecoratedVC unminimizeWindowPiP];
        [self pictureInPictureControllerDidStopPictureInPicture:self.pipController];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([self.pipController isPictureInPictureActive] * 0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.displayingVC = vc;
        self.pipVideoCallViewController = [AVPictureInPictureVideoCallViewController new];
        self.pipVideoCallViewController.preferredContentSize = vc.view.bounds.size;
        if(vc.usesHostingControllerAPI) {
            self.pipVideoCallContentView = [[UIView alloc] initWithFrame:self.pipVideoCallViewController.view.bounds];
            //self.pipVideoCallContentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            self.pipVideoCallContentView.layer.anchorPoint = CGPointMake(0, 0);
            self.pipVideoCallContentView.layer.position = CGPointMake(0, 0);
            [self.pipVideoCallViewController.view addSubview:self.pipVideoCallContentView];
        } else {
            self.pipVideoCallContentView = vc.contentView;
        }
        AVPictureInPictureControllerContentSource* contentSource =  [[AVPictureInPictureControllerContentSource alloc] initWithActiveVideoCallSourceView:vc.view contentViewController:self.pipVideoCallViewController];
        self.pipController = [[AVPictureInPictureController alloc] initWithContentSource:contentSource];
        self.pipController.canStartPictureInPictureAutomaticallyFromInline = YES;
        self.pipController.delegate = self;
        [self.pipController setValue:@1 forKey:@"controlsStyle"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self.pipController startPictureInPicture];
        });
    });

}

- (void)stopPiP {
    [self.pipController stopPictureInPicture];
}

// PIP delegate
- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    [self.displayingDecoratedVC minimizeWindowPiP];
    if(self.displayingVC.usesHostingControllerAPI) {
        self.pipVideoCallContentView.frame = CGRectMake(0, 0, self.displayingVC.view.bounds.size.width, self.displayingVC.view.bounds.size.height);
        self.pipVideoCallViewController.additionalSafeAreaInsets = self.displayingVC.view.safeAreaInsets;
        [self.pipVideoCallContentView addSubview:self.displayingVC.contentView];
    } else {
        self.displayingVC.contentView.frame = CGRectMake(0, 0, self.displayingVC.view.bounds.size.width, self.displayingVC.view.bounds.size.height);
    }
    [self.pipVideoCallViewController.view addSubview:self.pipVideoCallContentView];
    [self.pipVideoCallViewController.view.layer addObserver:self
                                forKeyPath:@"bounds"
                                   options:NSKeyValueObservingOptionNew
                                   context:NULL];
    self.pipVideoCallViewController.preferredContentSize = self.displayingVC.view.bounds.size;
    [self.displayingVC setBackgroundNotificationEnabled:false];
    self.displayingVC.shouldIgnoreSceneUpdates = YES;
}



- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    // Custom v10: foreground return during PiP start asked to end it.
    if(self.pendingStopOnStart) {
        self.pendingStopOnStart = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self stopPiP];
        });
    }
}

- (void)pictureInPictureControllerWillStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    self.displayingVC.shouldIgnoreSceneUpdates = NO;
    [self.displayingDecoratedVC unminimizeWindowPiP];
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    self.pendingStopOnStart = NO;
    [self.displayingVC.view insertSubview:self.displayingVC.contentView atIndex:0];
    // Custom v10: restore guest window geometry/visibility so it does not
    // come back black or hidden after PiP ends.
    self.displayingVC.contentView.frame = self.displayingVC.view.bounds;
    self.displayingVC.contentView.alpha = 1;
    self.displayingVC.contentView.hidden = NO;
    [self.displayingDecoratedVC unminimizeWindowPiP];
    [self.displayingVC setBackgroundNotificationEnabled:true];
    // resize if needed (eg orientation differs)
    [self.displayingDecoratedVC updateVerticalConstraints];
    
    self.pipVideoCallContentView.transform = CGAffineTransformIdentity;
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCAutoEndPiP"]) {
        self.pipController = nil;
        self.pipVideoCallViewController = nil;
    }
    // FIXME: HostingController path causes a tiny flicker during transition to and from PiP.
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController failedToStartPictureInPictureWithError:(NSError *)error {
    NSLog(@"%@", error.description);
}

- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(NSObject*)object change:(NSDictionary<NSString *,id> *) change context:(void *) context {
    CGRect rect = [change[@"new"] CGRectValue];
    CGFloat scale = self.displayingVC.usesHostingControllerAPI ? self.displayingVC.scaleRatio : 1;
    CGAffineTransform transform1 = CGAffineTransformScale(CGAffineTransformIdentity, rect.size.width / self.displayingVC.contentView.bounds.size.width/scale,rect.size.height /self.displayingVC.contentView.bounds.size.height/scale);
    self.pipVideoCallContentView.transform = transform1;
}

@end
