// What the app shows outside its windows: notifications, the menu bar item, the Dock badge and a
// global shortcut. Everything the user does there comes back as a `poscar://app/…` event.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <UserNotifications/UserNotifications.h>

void poscar_post_event(NSString *event);
NSWindow *poscar_main_window(void);

static NSString *const SWIFT_VERSION = @"io.github.aleksandargosevski.poscar";
enum { HOT_KEY_SIGNATURE = 'PSCB' };

@interface PoscarSystem : NSObject <UNUserNotificationCenterDelegate>
@property(nonatomic) NSStatusItem *item;
@end

static PoscarSystem *shared;

static NSString *text(const uint8_t *bytes, size_t len) {
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"";
}

static void post(NSString *what) { poscar_post_event([@"poscar://app/" stringByAppendingString:what]); }

// Notifications need an app bundle; without one, as in tests, asking for the center crashes.
static UNUserNotificationCenter *center(void) {
    return NSBundle.mainBundle.bundleIdentifier ? UNUserNotificationCenter.currentNotificationCenter : nil;
}

// Symbol and count drawn into one template image, so both share one vertical centre.
static NSImage *status_image(uint32_t unread) {
    NSImageSymbolConfiguration *size = [NSImageSymbolConfiguration configurationWithPointSize:14 weight:NSFontWeightRegular];
    NSImage *symbol = [[NSImage imageWithSystemSymbolName:unread ? @"envelope.badge" : @"envelope" accessibilityDescription:nil] imageWithSymbolConfiguration:size];
    NSImage *image = symbol;
    if (unread) {
        NSAttributedString *count = [[NSAttributedString alloc] initWithString:@(unread).stringValue
            attributes:@{ NSFontAttributeName : [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium] }];
        CGFloat height = 18, left = symbol.size.width + 4;
        image = [NSImage imageWithSize:NSMakeSize(ceil(left + count.size.width), height) flipped:NO drawingHandler:^BOOL(NSRect rect) {
            [symbol drawInRect:NSMakeRect(0, (height - symbol.size.height) / 2, symbol.size.width, symbol.size.height)];
            [count drawAtPoint:NSMakePoint(left, (height - count.size.height) / 2)];
            return YES;
        }];
    }
    image.template = YES;
    return image;
}

static OSStatus on_hot_key(EventHandlerCallRef next, EventRef event, void *context) {
    EventHotKeyID key;
    GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof key, NULL, &key);
    if (key.signature != HOT_KEY_SIGNATURE) return eventNotHandledErr;
    // The Swift version has the same shortcut; while it runs, the shortcut is its own.
    if ([NSRunningApplication runningApplicationsWithBundleIdentifier:SWIFT_VERSION].count) return noErr;
    if (NSApp.isActive && poscar_main_window().isKeyWindow) [NSApp hide:nil];
    else post(@"show");
    return noErr;
}

@implementation PoscarSystem

- (void)start {
    [self addStatusItem];
    // The shell cannot tell quitting from closing a window, so quitting is taken over here.
    for (NSMenuItem *item in NSApp.mainMenu.itemArray.firstObject.submenu.itemArray) {
        if ([item.keyEquivalent isEqualToString:@"q"]) {
            item.target = self;
            item.action = @selector(quit:);
        }
    }
    NSAppleEventManager *events = NSAppleEventManager.sharedAppleEventManager;
    [events setEventHandler:self andSelector:@selector(quit:) forEventClass:kCoreEventClass andEventID:kAEQuitApplication];
    [events setEventHandler:self andSelector:@selector(show:) forEventClass:kCoreEventClass andEventID:kAEReopenApplication];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) { post(@"wake"); }];

    EventTypeSpec pressed = { kEventClassKeyboard, kEventHotKeyPressed };
    EventHotKeyRef key;
    InstallApplicationEventHandler(on_hot_key, 1, &pressed, NULL, NULL);
    OSStatus status = RegisterEventHotKey(kVK_ANSI_M, controlKey | optionKey, (EventHotKeyID){ HOT_KEY_SIGNATURE, 1 }, GetApplicationEventTarget(), 0, &key);
    if (status != noErr) NSLog(@"Poscar: ⌃⌥M is taken by another app (%d)", (int)status);

    center().delegate = self;
    [center() requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge
        completionHandler:^(BOOL granted, NSError *error) {
            if (error) NSLog(@"Poscar: notifications are not allowed: %@", error.localizedDescription);
        }];
}

- (void)addStatusItem {
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSMenu *menu = [NSMenu new];
    [menu addItemWithTitle:@"Open Pošćar" action:@selector(show:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"New Message" action:@selector(compose:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Check for Mail" action:@selector(check:) keyEquivalent:@""].target = self;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Quit Pošćar" action:@selector(quit:) keyEquivalent:@"q"].target = self;
    self.item.menu = menu;
    [self showUnread:0];
}

- (void)showUnread:(uint32_t)unread {
    self.item.button.image = status_image(unread);
    self.item.button.accessibilityLabel = unread ? [NSString stringWithFormat:@"Pošćar, %u unread", unread] : @"Pošćar";
    NSApp.dockTile.badgeLabel = unread ? @(unread).stringValue : nil;
}

- (void)show:(id)sender { post(@"show"); }
- (void)compose:(id)sender { post(@"compose"); }
- (void)check:(id)sender { post(@"check"); }
- (void)quit:(id)sender { post(@"quit"); }

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
    didReceiveNotificationResponse:(UNNotificationResponse *)response
             withCompletionHandler:(void (^)(void))done {
    NSNumber *message = response.notification.request.content.userInfo[@"message"];
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([message isKindOfClass:NSNumber.class]) post([NSString stringWithFormat:@"open/%lld", message.longLongValue]);
        done();
    });
}

// Shown even while Poscar is in front, so new mail is never silent.
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))done {
    done(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionSound | UNNotificationPresentationOptionList);
}

@end

// Returns 0 while the app has no menu yet: what is taken over before that would be set back.
int32_t poscar_system_start(void) {
    if (shared) return 1;
    if (!NSApp.mainMenu) return 0;
    shared = [PoscarSystem new];
    [shared start];
    return 1;
}

void poscar_system_unread(uint32_t count) { [shared showUnread:count]; }

void poscar_system_front(void) {
    [NSApp unhide:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [poscar_main_window() makeKeyAndOrderFront:nil];
}

void poscar_system_notify(int64_t message, const uint8_t *title, size_t title_len, const uint8_t *subtitle, size_t subtitle_len, const uint8_t *body, size_t body_len) {
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = text(title, title_len);
    content.subtitle = text(subtitle, subtitle_len);
    content.body = text(body, body_len);
    content.sound = UNNotificationSound.defaultSound;
    content.userInfo = @{ @"message" : @(message) };
    NSString *name = [NSString stringWithFormat:@"message-%lld", message];
    [center() addNotificationRequest:[UNNotificationRequest requestWithIdentifier:name content:content trigger:nil]
               withCompletionHandler:^(NSError *error) {
        if (error) NSLog(@"Poscar: a notification failed: %@", error.localizedDescription);
    }];
}
