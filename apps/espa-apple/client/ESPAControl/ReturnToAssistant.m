// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#import <UIKit/UIKit.h>

// A standalone XCTest host has no app UI. Give the foreground back to the ESPA
// scene using its public URL route, leaving the authorized testing session free to start.
@interface ESPAControlHandoff : NSObject
@end

@implementation ESPAControlHandoff
+ (void)load {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(activated:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [center addObserver:self selector:@selector(activated:) name:UISceneDidActivateNotification object:nil];
        [self activated:nil];
    });
}

+ (void)activated:(NSNotification *)note {
#if !TARGET_OS_SIMULATOR
    NSDictionary *environment = NSProcessInfo.processInfo.environment;
    // XCTest's runner must remain active while it initializes UI automation.
    // During a managed test the test entry point activates ESPA after initialization.
    if (environment[@"XCTestConfigurationFilePath"] ||
        environment[@"XCTestSessionIdentifier"] ||
        environment[@"ESPA_VERIFY_CONTROL_SUITE"] ||
        environment[@"ESPA_VERIFY_SETTINGS_TASK"]) return;
    static BOOL opening = NO;
    if (opening) return;
    opening = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        UIApplication *app = UIApplication.sharedApplication;
        if (app.applicationState != UIApplicationStateActive) {
            opening = NO;
            return;
        }
        [app openURL:[NSURL URLWithString:@"dapa://phone-control"] options:@{} completionHandler:^(BOOL success) {
            opening = NO;
        }];
    });
#endif
}
@end
