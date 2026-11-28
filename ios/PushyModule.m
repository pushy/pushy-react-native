#import "PushyModule.h"
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>

@import Pushy;

// Cold-start notification tap captured before JS calls listen()
static NSDictionary *coldStartNotification;
// YES after the cold-start tap has been emitted to JS
static BOOL coldStartClickEmitted;
// YES after the cold-start receive event has been emitted to JS
static BOOL coldStartReceiveEmitted;
// Time of the cold-start JS delivery, used to drop the native echo of the same tap
static CFAbsoluteTime coldStartDeliveredAt;

@interface PushyModule (ColdStart)
// Remember a launch payload until listen() runs
+ (void)storeColdStartUserInfo:(NSDictionary *)userInfo fromUserTap:(BOOL)fromUserTap;
// Read a pre-scene launchOptions payload
+ (void)storeColdStartFromLaunchOptions:(NSDictionary *)launchOptions;
// Read a notification the user tapped to launch the app
+ (void)storeColdStartNotificationResponse:(UNNotificationResponse *)response;
// Receive the launch tap if no other notification delegate is installed yet
+ (void)installLaunchNotificationDelegateIfNeeded;
// Wrap the scene delegate named in Info.plist
+ (void)hookSceneDelegatesFromInfoPlist;
// Wrap scene:willConnectToSession:options: so the launch tap can be read
+ (void)hookSceneDelegateClass:(Class)sceneDelegateClass;
// Wrap the app delegate launch callbacks
+ (void)hookAppDelegateClass:(Class)appDelegateClass;
// Install the launch hooks once
+ (void)installColdStartCapture;
@end

// Holds the notification center delegate until Pushy.listen() replaces it
@interface PushyLaunchNotificationProxy : NSObject <UNUserNotificationCenterDelegate>
@end

@implementation PushyLaunchNotificationProxy

// Shared proxy for the launch-time notification response
+ (instancetype)sharedProxy {
    // One proxy for the process
    static PushyLaunchNotificationProxy *proxy = nil;
    // Create it once
    static dispatch_once_t onceToken;
    // Allocate the proxy on first use
    dispatch_once(&onceToken, ^{
        // Keep the proxy for the lifetime of the process
        proxy = [PushyLaunchNotificationProxy new];
    });
    // Return the shared proxy
    return proxy;
}

// Cold start and background notification taps arrive here when this proxy is the delegate
- (void)userNotificationCenter:(UNUserNotificationCenter *)center didReceiveNotificationResponse:(UNNotificationResponse *)response withCompletionHandler:(void (^)(void))completionHandler {
    // Save the tapped notification for listen()
    [PushyModule storeColdStartNotificationResponse:response];
    // Always finish the system callback
    if (completionHandler != nil) {
        // Tell iOS the response was handled
        completionHandler();
    }
}

@end

// Remember whether a class/selector pair was already wrapped
static BOOL PushyMarkHooked(Class cls, NSString *selectorName) {
    // Hooked keys live for the process
    static NSMutableSet<NSString *> *hooked = nil;
    // Create the set on first use
    if (hooked == nil) {
        // Store class and selector names
        hooked = [NSMutableSet set];
    }
    // One key per class and selector
    NSString *key = [NSString stringWithFormat:@"%@ %@", NSStringFromClass(cls), selectorName];
    // Already wrapped
    if ([hooked containsObject:key]) {
        // Tell the caller to skip
        return NO;
    }
    // Record the hook
    [hooked addObject:key];
    // Tell the caller to wrap it
    return YES;
}

// Install a block in front of cls's method, adding an override when the method is inherited
static void PushyInstallMethodHook(Class cls, SEL selector, id block) {
    // No block to install
    if (block == nil) {
        // Leave the method alone
        return;
    }
    // Method on this class or its superclass
    Method method = class_getInstanceMethod(cls, selector);
    // Selector is not implemented
    if (method == NULL) {
        // Nothing to wrap
        return;
    }
    // Encoding of the existing method
    const char *encoding = method_getTypeEncoding(method);
    // Block IMP that omits the hidden SEL argument
    IMP replacement = imp_implementationWithBlock(block);
    // Add an override when the implementation belongs to a superclass
    if (!class_addMethod(cls, selector, replacement, encoding)) {
        // The class already implements the method, so replace that implementation
        method_setImplementation(method, replacement);
    }
}

@implementation PushyModule

// Runs when the class is first used, including from RCT_EXPORT_MODULE's +load
+ (void)initialize {
    // Only for this class, not for subclasses
    if (self == [PushyModule class]) {
        // Hook launch before UIApplicationMain connects the scene
        [self installColdStartCapture];
    }
}

// Install launch hooks before main returns into UIApplicationMain
__attribute__((constructor)) static void PushyColdStartCaptureConstructor(void) {
    // Same installer as +initialize, guarded so it runs once
    [PushyModule installColdStartCapture];
}

// Swizzle the app delegate assignment so launch callbacks can be wrapped first
+ (void)installColdStartCapture {
    // Install the hooks once
    static dispatch_once_t onceToken;
    // Skip repeat calls from +initialize and the constructor
    dispatch_once(&onceToken, ^{
        // Observe launchOptions for apps that do not use scenes
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(applicationDidFinishLaunching:)
                                                     name:UIApplicationDidFinishLaunchingNotification
                                                   object:nil];
        // Setter that UIApplicationMain uses for the app delegate
        Method setDelegate = class_getInstanceMethod([UIApplication class], @selector(setDelegate:));
        // Nothing to wrap
        if (setDelegate == NULL) {
            // Leave launch capture to the notification observer
            return;
        }
        // Current setter implementation
        IMP originalSetDelegate = method_getImplementation(setDelegate);
        // Wrap delegate assignment
        id setDelegateBlock = ^void(id application, id delegate) {
            // Wrap the real app delegate before UIKit calls it
            if (delegate != nil) {
                // Hook launch and scene callbacks on this delegate
                [PushyModule hookAppDelegateClass:[delegate class]];
            }
            // Continue UIKit's original assignment
            ((void (*)(id, SEL, id))originalSetDelegate)(application, @selector(setDelegate:), delegate);
        };
        // Replace the setter
        method_setImplementation(setDelegate, imp_implementationWithBlock(setDelegateBlock));
    });
}

RCT_EXPORT_MODULE();

Pushy *pushy;

- (Pushy *) getPushyInstance
{
    // Pushy instance singleton
    if (!pushy) {
        pushy = [[Pushy alloc]init:[UIApplication sharedApplication]];
    }
    
    return pushy;
}

+ (Pushy *) getSharedPushyInstance
{
    // Pushy instance singleton
    if (!pushy) {
        pushy = [[Pushy alloc]init:[UIApplication sharedApplication]];
    }
    
    return pushy;
}

+ (void)didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    // Old method (leave for backward compatibiliy)
    [self storeColdStartFromLaunchOptions:launchOptions];
}

// Observer on UIApplicationDidFinishLaunchingNotification to catch a pre-scene cold start
+ (void)applicationDidFinishLaunching:(NSNotification *)notification {
    // Scene connection happens after this notification, so wrap the scene delegate first
    [self hookSceneDelegatesFromInfoPlist];
    // Save a launchOptions payload when the system still provides one
    [self storeColdStartFromLaunchOptions:notification.userInfo];
}

// Keep the first launch payload, and let a real tap replace a background launch payload
+ (void)storeColdStartUserInfo:(NSDictionary *)userInfo fromUserTap:(BOOL)fromUserTap {
    // Ignore empty payloads
    if (![userInfo isKindOfClass:[NSDictionary class]]) {
        // Nothing to replay
        return;
    }
    // listen() already delivered this launch
    if (coldStartClickEmitted) {
        // Drop late copies of the same launch
        return;
    }
    // Keep an existing tap if this payload is only a launchOptions fallback
    if (coldStartNotification != nil && !fromUserTap) {
        // Do not overwrite the tapped notification
        return;
    }
    // Copy so the system can release its dictionary
    coldStartNotification = [userInfo copy];
    // Leave a log for cold-start debugging
    NSLog(@"Stored cold-start notification: %@", coldStartNotification);
}

// Read UIApplicationLaunchOptionsRemoteNotificationKey when it is present
+ (void)storeColdStartFromLaunchOptions:(NSDictionary *)launchOptions {
    // No launch options
    if (launchOptions == nil) {
        // Nothing to read
        return;
    }
    // Remote payload used by pre-scene apps
    NSDictionary *remoteNotification = [launchOptions objectForKey:UIApplicationLaunchOptionsRemoteNotificationKey];
    // Store it without replacing a tap captured from the scene
    [self storeColdStartUserInfo:remoteNotification fromUserTap:NO];
}

// Read the notification response that opened a terminated app
+ (void)storeColdStartNotificationResponse:(UNNotificationResponse *)response {
    // No response on a normal launch
    if (response == nil) {
        // Nothing to store
        return;
    }
    // Dismissing the notification is not a click
    if ([response.actionIdentifier isEqualToString:UNNotificationDismissActionIdentifier]) {
        // Ignore the dismiss action
        return;
    }
    // userInfo is the APNs payload the click handler expects
    [self storeColdStartUserInfo:response.notification.request.content.userInfo fromUserTap:YES];
}

// Set a delegate only when the app has not set one, so the launch tap is not dropped
+ (void)installLaunchNotificationDelegateIfNeeded {
    // Notification center for this process
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    // App or Pushy SDK already owns the delegate
    if (center.delegate != nil) {
        // Leave the existing delegate in place
        return;
    }
    // Receive the launch tap until listen() installs the Pushy SDK delegate
    center.delegate = [PushyLaunchNotificationProxy sharedProxy];
}

// Scene-based apps name their scene delegate in Info.plist
+ (void)hookSceneDelegatesFromInfoPlist {
    // Scenes start on iOS 13
    if (@available(iOS 13.0, *)) {
        // Manifest written by the React Native scene template
        NSDictionary *manifest = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"UIApplicationSceneManifest"];
        // Role to configuration list
        NSDictionary *configurations = manifest[@"UISceneConfigurations"];
        // Each role has an array of scene configurations
        for (id roleConfigs in configurations.objectEnumerator) {
            // Skip unexpected plist values
            if (![roleConfigs isKindOfClass:[NSArray class]]) {
                // Continue to the next role
                continue;
            }
            // Each configuration can name a scene delegate class
            for (id config in (NSArray *)roleConfigs) {
                // Skip unexpected plist values
                if (![config isKindOfClass:[NSDictionary class]]) {
                    // Continue to the next configuration
                    continue;
                }
                // Class name after Xcode substitutes the product module
                NSString *className = ((NSDictionary *)config)[@"UISceneDelegateClassName"];
                // Resolve the Swift or Objective-C scene delegate
                Class sceneDelegateClass = NSClassFromString(className);
                // Swift names are Module.Class; also try the bare name
                if (sceneDelegateClass == nil && [className containsString:@"."]) {
                    // Try the class name without the module prefix
                    sceneDelegateClass = NSClassFromString([[className componentsSeparatedByString:@"."] lastObject]);
                }
                // Wrap willConnect when the class is loaded
                [self hookSceneDelegateClass:sceneDelegateClass];
            }
        }
    }
}

// Wrap the class that implements scene:willConnectToSession:options:
+ (void)hookSceneDelegateClass:(Class)sceneDelegateClass {
    // No scene delegate to wrap
    if (sceneDelegateClass == nil) {
        // Nothing to hook
        return;
    }
    // Scenes start on iOS 13
    if (@available(iOS 13.0, *)) {
        // Connection callback that carries notificationResponse
        SEL selector = @selector(scene:willConnectToSession:options:);
        // Skip classes that never receive this callback
        if (class_getInstanceMethod(sceneDelegateClass, selector) == NULL) {
            // UIKit will not call it
            return;
        }
        // Avoid wrapping the same class twice
        if (!PushyMarkHooked(sceneDelegateClass, NSStringFromSelector(selector))) {
            // Already wrapped
            return;
        }
        // Implementation UIKit would call before the wrap
        IMP original = method_getImplementation(class_getInstanceMethod(sceneDelegateClass, selector));
        // Capture the launch notification, then run the app's scene setup
        id block = ^void(id sceneDelegate, UIScene *scene, UISceneSession *session, UISceneConnectionOptions *options) {
            // The tapped notification is on the connection options for a killed app
            if (options != nil) {
                // Store it before React Native starts
                [PushyModule storeColdStartNotificationResponse:options.notificationResponse];
            }
            // Run the original scene connection
            ((void (*)(id, SEL, UIScene *, UISceneSession *, UISceneConnectionOptions *))original)(sceneDelegate, selector, scene, session, options);
        };
        // Install the wrapper on this class, not on a shared superclass
        PushyInstallMethodHook(sceneDelegateClass, selector, block);
        // Log the class that will see the launch tap
        NSLog(@"Pushy: observing %@ for cold-start notification taps", NSStringFromClass(sceneDelegateClass));
    }
}

// Wrap launch callbacks before UIKit invokes them
+ (void)hookAppDelegateClass:(Class)appDelegateClass {
    // No app delegate
    if (appDelegateClass == nil) {
        // Nothing to hook
        return;
    }
    // Scene delegate classes are already registered by the time UIKit sets the app delegate
    [self hookSceneDelegatesFromInfoPlist];
    // Launch callback used by pre-scene apps
    SEL launchSelector = @selector(application:didFinishLaunchingWithOptions:);
    // Wrap launch once when the delegate implements it
    if (class_getInstanceMethod(appDelegateClass, launchSelector) != NULL && PushyMarkHooked(appDelegateClass, NSStringFromSelector(launchSelector))) {
        // Implementation UIKit would call before the wrap
        IMP originalLaunch = method_getImplementation(class_getInstanceMethod(appDelegateClass, launchSelector));
        // Install the notification delegate before launch returns, or iOS drops the tap
        id launchBlock = ^BOOL(id appDelegate, UIApplication *application, NSDictionary *launchOptions) {
            // Be ready for the launch tap before the app's launch code runs
            [PushyModule installLaunchNotificationDelegateIfNeeded];
            // Run the app's launch implementation
            BOOL result = ((BOOL (*)(id, SEL, UIApplication *, NSDictionary *))originalLaunch)(appDelegate, launchSelector, application, launchOptions);
            // Keep a pre-scene remote-notification payload
            [PushyModule storeColdStartFromLaunchOptions:launchOptions];
            // Install the proxy if the app did not set its own delegate
            [PushyModule installLaunchNotificationDelegateIfNeeded];
            // Wrap the scene delegate again in case it was not loaded at setDelegate time
            [PushyModule hookSceneDelegatesFromInfoPlist];
            // Preserve the app's launch result
            return result;
        };
        // Install the launch wrapper on this app delegate
        PushyInstallMethodHook(appDelegateClass, launchSelector, launchBlock);
    }
    // Scene configuration callback that also carries the launch notification
    if (@available(iOS 13.0, *)) {
        // Called before scene:willConnectToSession:options:
        SEL configSelector = @selector(application:configurationForConnectingSceneSession:options:);
        // Wrap it once when the delegate implements scene configuration
        if (class_getInstanceMethod(appDelegateClass, configSelector) != NULL && PushyMarkHooked(appDelegateClass, NSStringFromSelector(configSelector))) {
            // Implementation UIKit would call before the wrap
            IMP originalConfig = method_getImplementation(class_getInstanceMethod(appDelegateClass, configSelector));
            // Store the tap and wrap the scene delegate class the app returns
            id configBlock = ^UISceneConfiguration *(id appDelegate, UIApplication *application, UISceneSession *session, UISceneConnectionOptions *options) {
                // Store the tap when the system creates the scene for a notification
                if (options != nil) {
                    // notificationResponse is set for a killed-app tap
                    [PushyModule storeColdStartNotificationResponse:options.notificationResponse];
                }
                // Let the app build its scene configuration
                UISceneConfiguration *config = ((UISceneConfiguration *(*)(id, SEL, UIApplication *, UISceneSession *, UISceneConnectionOptions *))originalConfig)(appDelegate, configSelector, application, session, options);
                // The scene delegate may differ from Info.plist
                if (config.delegateClass != nil) {
                    // Wrap willConnect before UIKit calls it
                    [PushyModule hookSceneDelegateClass:config.delegateClass];
                }
                // Return the app's configuration unchanged
                return config;
            };
            // Install the configuration wrapper on this app delegate
            PushyInstallMethodHook(appDelegateClass, configSelector, configBlock);
        }
    }
}

// YES when this payload is the stored cold-start tap
- (BOOL)isColdStartPayload:(NSDictionary *)data {
    // No stored launch tap
    if (coldStartNotification == nil || data == nil) {
        // Not the cold-start payload
        return NO;
    }
    // Same APNs userInfo
    return [coldStartNotification isEqualToDictionary:data];
}

// Emit a receive event, dropping one immediate echo of the cold-start payload
- (void)emitNotification:(NSDictionary *)data {
    // Same payload already delivered in the last second
    if ([self isColdStartPayload:data] && coldStartReceiveEmitted && (CFAbsoluteTimeGetCurrent() - coldStartDeliveredAt) < 1.0) {
        // Ignore the native echo of the launch tap
        return;
    }
    // Remember that the cold-start receive event was sent
    if ([self isColdStartPayload:data]) {
        // Record the delivery time
        coldStartDeliveredAt = CFAbsoluteTimeGetCurrent();
        // Mark the receive event sent
        coldStartReceiveEmitted = YES;
    }
    // Emit the notification payload to JS
    [self sendEventWithName:@"Notification" body:data];
}

// Emit a click event, dropping one immediate echo of the cold-start payload
- (void)emitNotificationClick:(NSDictionary *)data {
    // Same payload already delivered in the last second
    if ([self isColdStartPayload:data] && coldStartClickEmitted && (CFAbsoluteTimeGetCurrent() - coldStartDeliveredAt) < 1.0) {
        // Ignore the native echo of the launch tap
        return;
    }
    // Remember that the cold-start click was sent
    if ([self isColdStartPayload:data]) {
        // Record the delivery time
        coldStartDeliveredAt = CFAbsoluteTimeGetCurrent();
        // Mark the click sent
        coldStartClickEmitted = YES;
    }
    // Emit the click payload to JS
    [self sendEventWithName:@"NotificationClick" body:data];
}

// Replay a tap that launched the terminated app
- (void)deliverColdStartNotification {
    // Nothing was captured
    if (coldStartNotification == nil) {
        // Wait for a later tap
        return;
    }
    // Send the receive event once
    if (!coldStartReceiveEmitted) {
        // Cold-start taps are also a received notification
        [self emitNotification:coldStartNotification];
    }
    // Send the click event once
    if (!coldStartClickEmitted) {
        // Log the replay
        NSLog(@"Delivering cold-start notification click: %@", coldStartNotification);
        // JS click handler is registered before listen()
        [self emitNotificationClick:coldStartNotification];
    }
}

// Check if PushyMQTT class is available (depends on CocoaMQTT)
#if __has_include("MGCDAsyncSocket.h")

RCT_EXPORT_METHOD(setLocalPushConnectivityConfig:(nonnull NSString *)endpoint port:(nonnull NSNumber *)port keepAlive:(nonnull NSNumber *)keepAlive ssids:(nonnull NSArray<NSString *> *)ssids) {
    // iOS 14 and newer
    if (@available(iOS 14.0, *)) {
        // Configure Local Push Connectivity
        [PushyMQTT setLocalPushConnectivityConfigWithEndpoint: endpoint port: port keepAlive: keepAlive ssids: ssids];
    }
}

#endif

RCT_EXPORT_METHOD(listen)
{
    // Run on main thread
    dispatch_sync(dispatch_get_main_queue(), ^{
        // Handle push notifications
        [[self getPushyInstance] setNotificationHandler:^(NSDictionary *data, void (^completionHandler)(UIBackgroundFetchResult)) {
            // Print notification payload data
            NSLog(@"Received notification: %@", data);
        
            // Emit RCT event with notification payload dictionary
            [self emitNotification:data];
        
            // Check if app was inactive (this means notification was clicked)
            if ([[UIApplication sharedApplication] applicationState] == UIApplicationStateInactive) {
                // Emit RCT notification click event with notification payload dictionary
                [self emitNotificationClick:data];
            }
        
            // Call the completion handler immediately on behalf of the app
            completionHandler(UIBackgroundFetchResultNewData);
        }];
        
        // Handle iOS in-app banner notification tap event (iOS 10+)
        [[self getPushyInstance] setNotificationClickListener:^(NSDictionary *data) {
            // Print event info & notification payload data
            NSLog(@"Notification click: %@", data);
            
            // Emit RTC notification click event with payload dictionary
            [self emitNotificationClick:data];
        }];
    
        // Replay a tap that launched the terminated app, including scene-based launches
        [self deliverColdStartNotification];
    });
}

RCT_EXPORT_METHOD(setCriticalAlertOption)
{
    // Define critical alert notification options
    UNAuthorizationOptions options = UNAuthorizationOptionBadge | UNAuthorizationOptionSound | UNAuthorizationOptionAlert | UNAuthorizationOptionCriticalAlert;
    
    // Set custom options
    [[self getPushyInstance] setCustomNotificationOptions: options];
}

RCT_EXPORT_METHOD(register:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject)
{
    // Keep track of promise resolve/reject invocation
    __block BOOL resolved = NO;
    
    // Run on main thread
    dispatch_sync(dispatch_get_main_queue(), ^{
        // Register the device for push notifications
        [[self getPushyInstance] register:^(NSError *error, NSString* deviceToken) {
            // Handle registration errors
            if (error != nil) {
                // Avoid resolving if did so in the past
                if (!resolved){
                    resolved = YES;
                
                    // Reject promise with error
                    reject(@"Error", [NSString stringWithFormat:@"Registration failed: %@", error], error);
                }
            
                return;
            }
        
            // Print device token to console
            NSLog(@"Pushy device token: %@", deviceToken);
        
            // Avoid resolving if did so in the past
            if (!resolved){
                resolved = YES;
            
                // Resolve promise with device token
                resolve(deviceToken);
            }
        }];
    });
}

RCT_EXPORT_METHOD(toggleIgnorePushPermissionDenial:(BOOL)toggle)
{
    // Enable/disable ignoring push permission denial
    [[self getPushyInstance] toggleIgnorePushPermissionDenial:toggle];
}

RCT_EXPORT_METHOD(unregister)
{
    // Unregister the device from receiving notifications
    [[self getPushyInstance] unregister];
}

RCT_EXPORT_METHOD(toggleAPNs:(BOOL)value)
{
    // Toggle APNs for Local Push Connectivity support
    [[self getPushyInstance] toggleAPNs:value];
}

RCT_EXPORT_METHOD(toggleInAppBanner:(BOOL)toggle)
{
    // Run on main thread
    dispatch_sync(dispatch_get_main_queue(), ^{
        // Enable/disable in-app notification banners (iOS 10+)
        [[self getPushyInstance] toggleInAppBanner:toggle];
        
        // Toggled off? (after previously being toggled on)
        if (!toggle) {
            // Reset UNUserNotificationCenterDelegate to nil to avoid displaying banner
            [UNUserNotificationCenter currentNotificationCenter].delegate = nil;
        }
    });
}


RCT_EXPORT_METHOD(toggleMethodSwizzling:(BOOL)toggle)
{
    // Enable/disable AppDelegate method swizzling
    [[self getPushyInstance] toggleMethodSwizzling:toggle];
}

RCT_EXPORT_METHOD(subscribe:(NSString *)topic resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject)
{
    // Subscribe the device to topic
    [[self getPushyInstance] subscribeWithTopic:topic handler:^(NSError *error) {
        // Handle errors
        if (error != nil) {
            // Reject promise
            reject(@"Error", [NSString stringWithFormat:@"Subscribe failed: %@", error], error);
            return;
        }
        
        // Resolve promise
        resolve(@YES);
    }];
}

RCT_EXPORT_METHOD(unsubscribe:(NSString *)topic resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject)
{
    // Unsubscribe the device from topic
    [[self getPushyInstance] unsubscribeWithTopic:topic handler:^(NSError *error) {
        // Handle errors
        if (error != nil) {
            // Reject promise
            reject(@"Error", [NSString stringWithFormat:@"Unsubscribe failed: %@", error], error);
            return;
        }
        
        // Resolve promise
        resolve(@YES);
    }];
}

RCT_EXPORT_METHOD(isRegistered:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject)
{
    // Check if registered for push notifications
    BOOL isRegistered = [[self getPushyInstance] isRegistered];
    
    // Send result back to app
    resolve([NSNumber numberWithBool:isRegistered]);
}

RCT_EXPORT_METHOD(setProxyEndpoint:(NSString *)proxyEndpoint)
{
    // Empty endpoint?
    if ([proxyEndpoint length] == 0) {
        proxyEndpoint = nil;
    }
    
    // Set proxy endpoint
    [[self getPushyInstance] setProxyEndpointWithProxyEndpoint:proxyEndpoint];
}

RCT_EXPORT_METHOD(setEnterpriseConfig:(NSString *)apiEndpoint mqttEndpoint:(NSString *)mqttEndpoint)
{
    // Empty endpoint?
    if ([apiEndpoint length] == 0) {
        apiEndpoint = nil;
    }
    
    // Set Pushy Enterprise API endpoint
    [[self getPushyInstance] setEnterpriseConfigWithApiEndpoint:apiEndpoint];
}

RCT_EXPORT_METHOD(setAppId:(NSString *)appId)
{
    // Empty App ID?
    if ([appId length] == 0) {
        appId = nil;
    }
    
    // Set Pushy App ID
    [[self getPushyInstance] setAppId:appId];
}

// View controller that should present an in-app alert
- (UIViewController *)foregroundViewController
{
    // Window that currently owns the visible interface
    UIWindow *keyWindow = nil;

    // Scene-based apps keep the window on the window scene, not the app delegate
    if (@available(iOS 13.0, *)) {
        // Search connected scenes for the active key window
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            // Skip scenes that do not host windows
            if (![scene isKindOfClass:[UIWindowScene class]]) {
                // Continue to the next scene
                continue;
            }

            // Cast to the window scene type
            UIWindowScene *windowScene = (UIWindowScene *)scene;

            // Walk this scene's windows
            for (UIWindow *window in windowScene.windows) {
                // Prefer the key window
                if (window.isKeyWindow) {
                    // Keep this window
                    keyWindow = window;
                    // Stop scanning windows
                    break;
                }
            }

            // Stop once a key window is found
            if (keyWindow != nil) {
                // Leave the scene loop
                break;
            }

            // Fall back to the first window of the foreground scene
            if (windowScene.activationState == UISceneActivationStateForegroundActive && windowScene.windows.count > 0) {
                // Use the foreground scene window
                keyWindow = windowScene.windows.firstObject;
            }
        }
    }

    // Classic app delegates still publish a window property
    if (keyWindow == nil) {
        // Read the delegate without assuming it implements window
        id delegate = [UIApplication sharedApplication].delegate;

        // Swift scene AppDelegates do not respond to window
        if ([delegate respondsToSelector:@selector(window)]) {
            // Use the delegate window when it exists
            keyWindow = [delegate window];
        }
    }

    // Pre-scene fallback for the application key window
    if (keyWindow == nil) {
        // keyWindow is deprecated on newer SDKs but required below iOS 13
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Wdeprecated-declarations"
        // Read the legacy key window
        keyWindow = [UIApplication sharedApplication].keyWindow;
        #pragma clang diagnostic pop
    }

    // Start at the window root
    UIViewController *viewController = keyWindow.rootViewController;

    // Present above any controller that is already on screen
    while (viewController.presentedViewController != nil) {
        // Move to the top-most presented controller
        viewController = viewController.presentedViewController;
    }

    // Return the controller that can present the alert
    return viewController;
}

RCT_EXPORT_METHOD(notify:(NSString *)title message:(NSString *)message payload:(NSObject *)payload)
{
    // Run on main thread
    dispatch_sync(dispatch_get_main_queue(), ^{
        // Display the notification as an alert
        UIAlertController * alert = [UIAlertController
                                     alertControllerWithTitle:title
                                     message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
        
        // Add an action button
        [alert addAction:[UIAlertAction
                          actionWithTitle:@"OK"
                          style:UIAlertActionStyleDefault
                          handler:nil]];
        
        // Resolve a presenter that does not depend on AppDelegate.window
        UIViewController *viewController = [self foregroundViewController];

        // Skip presentation when no interface is available yet
        if (viewController != nil) {
            // Show the alert dialog
            [viewController presentViewController:alert animated:YES completion:nil];
        }
    });
}

RCT_EXPORT_METHOD(setBadge:(nonnull NSNumber *)badge)
{
    // Run on main thread
    dispatch_sync(dispatch_get_main_queue(), ^{
        // Set app badge number
        [[UIApplication sharedApplication] setApplicationIconBadgeNumber:[badge intValue]];
    });
}

- (NSArray<NSString *> *)supportedEvents
{
    // Emit Notification RTC Events
    return @[@"Notification", @"NotificationClick"];
}

@end

