//
//  XPCClient.m
//  AltStore
//
//  Created by s s on 2025/7/20.
//  Copyright © 2025 SideStore. All rights reserved.
//
#include "XPCServer.h"
#include "../LiveContainer/utils.h"
#include "../LiveContainer/LCSharedUtils.h"
@import UIKit;

@interface SideStoreClient(Swift)
- (void)performRefreshForRealWithIdentifier:(NSString*)identifier
                            mangledTypeName:(NSString*)mangledTypeName
                                     server:(id <RefreshServer> _Nonnull)server;

@end

// Custom v21: headless sign-in facade added to embedded SideStore
// by SideStorePatches/sidestore-6c257acf-headless-signin.patch.
// Resolved by name so this framework does not link SideStore types.
@interface LCHeadlessSignIn : NSObject
+ (void)signInWithEmail:(NSString*)email
               password:(NSString*)password
       verificationCode:(void (^)(NSString* prompt, void (^reply)(NSString* _Nullable code)))verificationCode
        twoFactorMethod:(void (^)(NSString* optionsJSON, void (^reply)(NSString* _Nullable choice)))twoFactorMethod
               progress:(void (^)(NSString* stage))progress
             completion:(void (^)(NSString* _Nullable error))completion;
@end

static LiveProcessSideStoreHandler* handler = nil;
void installSideStoreHooks(void);

@implementation SideStoreClient

+ (SideStoreClient*)shared {
    static SideStoreClient* sharedClient = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedClient = [SideStoreClient new];
    });

    return sharedClient;
}

+ (void)load {
    if(!NSUserDefaults.isSideStore) return;
    
    installSideStoreHooks();
    
    if(!NSUserDefaults.isLiveProcess) return;
    
    handler = [PrivClass(LiveProcessSideStoreHandler) shared];
    installSideStoreNotificationHooks();
    handler.connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RefreshClient)];
    handler.connection.exportedObject = SideStoreClient.shared;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidFinishLaunching:)
                                                 name:UIApplicationDidFinishLaunchingNotification
                                               object:nil];
}

// Implement the callback method
+ (void)appDidFinishLaunching:(NSNotification *)notification {
    NSDictionary *launchOptions = notification.userInfo;
    [handler.server finishedLaunching];
}

- (void) relaunchLC {
    [LCSharedUtils launchToGuestAppWithClassicMode:0];
}

- (void)refreshAllAppsWithIdentifier:(NSString*)identifier mangledTypeName:(NSString *)mangledTypeName {
    if(!handler) {
        return;
    }
    [self performRefreshForRealWithIdentifier:identifier mangledTypeName:mangledTypeName server:handler.server];
}

// Custom v21: headless sign-in. Password transits local XPC only
// and is handed straight to the facade; never logged here.
- (void)signInWithEmail:(NSString*)email password:(NSString*)password {
    if(!handler) {
        return;
    }
    // Custom v24: v23 diagnostics showed the hang sits between
    // "解析无头入口" and the facade's first progress line, i.e. in
    // class resolution / Swift entry dispatch on the XPC queue
    // thread. Move the whole invocation off the XPC queue so a
    // wedged entry cannot block the connection, and bracket each
    // sub-step with progress so any residual hang localizes.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    [handler.server signInProgress:@"客人：收到登录请求，解析无头入口"];
    Class facade = NSClassFromString(@"LCHeadlessSignIn");
    if(!facade) {
        [handler.server signInFinished:@"内嵌 SideStore 缺少无头登录入口，请打开内嵌 SideStore 登录"];
        return;
    }
    [handler.server signInProgress:@"客人：无头入口类已解析，调用登录入口"];
    [facade signInWithEmail:email
                   password:password
           verificationCode:^(NSString* prompt, void (^reply)(NSString* _Nullable code)) {
               [handler.server requestVerificationCodeWithPrompt:prompt reply:^(NSString* _Nullable code) {
                   reply(code);
               }];
           }
           twoFactorMethod:^(NSString* optionsJSON, void (^reply)(NSString* _Nullable choice)) {
               [handler.server requestTwoFactorMethodWithOptions:optionsJSON reply:^(NSString* _Nullable choice) {
                   reply(choice);
               }];
           }
                 progress:^(NSString* stage) {
                     [handler.server signInProgress:stage];
                 }
                 completion:^(NSString* _Nullable error) {
                     [handler.server signInFinished:error];
                 }];
    [handler.server signInProgress:@"客人：登录入口调用已返回，等待登录核心"];
    });
}

@end
