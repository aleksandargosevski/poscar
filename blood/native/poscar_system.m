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
@property(nonatomic) uint32_t unread;
@property(nonatomic) NSString *password;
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
    InstallApplicationEventHandler(on_hot_key, 1, &pressed, NULL, NULL);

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
    [menu addItemWithTitle:@"Settings…" action:@selector(settings:) keyEquivalent:@","].target = self;
    [menu addItemWithTitle:@"Quit Pošćar" action:@selector(quit:) keyEquivalent:@"q"].target = self;
    self.item.menu = menu;
    [self showUnread:self.unread];
}

- (void)showUnread:(uint32_t)unread {
    self.unread = unread;
    self.item.button.image = status_image(unread);
    self.item.button.accessibilityLabel = unread ? [NSString stringWithFormat:@"Pošćar, %u unread", unread] : @"Pošćar";
    NSApp.dockTile.badgeLabel = unread ? @(unread).stringValue : nil;
}

- (void)show:(id)sender { post(@"show"); }
- (void)compose:(id)sender { post(@"compose"); }
- (void)check:(id)sender { post(@"check"); }
- (void)settings:(id)sender {
    [NSApp activateIgnoringOtherApps:YES];
    post(@"settings");
}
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

void poscar_system_menu_bar(int32_t is_on) {
    if (is_on && !shared.item) [shared addStatusItem];
    if (is_on || !shared.item) return;
    [NSStatusBar.systemStatusBar removeStatusItem:shared.item];
    shared.item = nil;
}

void poscar_system_hot_key(int32_t is_on) {
    static EventHotKeyRef key;
    if (key) UnregisterEventHotKey(key);
    key = NULL;
    if (!is_on) return;
    OSStatus status = RegisterEventHotKey(kVK_ANSI_M, controlKey | optionKey, (EventHotKeyID){ HOT_KEY_SIGNATURE, 1 }, GetApplicationEventTarget(), 0, &key);
    if (status != noErr) NSLog(@"Poscar: ⌃⌥M is taken by another app (%d)", (int)status);
}

void poscar_system_notification_settings(void) {
    NSString *url = [@"x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=" stringByAppendingString:NSBundle.mainBundle.bundleIdentifier ?: @""];
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:url]];
}

static NSWindow *settings_window(void) {
    for (NSWindow *window in NSApp.windows) {
        if (window.isVisible && [window.title isEqualToString:@"Settings"]) return window;
    }
    return nil;
}

// Asks in the settings window, and posts `answer` when the user agrees.
void poscar_system_ask(const uint8_t *question, size_t question_len, const uint8_t *detail, size_t detail_len, const uint8_t *button, size_t button_len, const uint8_t *answer, size_t answer_len) {
    NSWindow *window = settings_window();
    if (!window || window.attachedSheet) return;
    NSString *event = text(answer, answer_len);
    NSAlert *alert = [NSAlert new];
    alert.messageText = text(question, question_len);
    alert.informativeText = text(detail, detail_len);
    [alert addButtonWithTitle:text(button, button_len)].hasDestructiveAction = YES;
    [alert addButtonWithTitle:@"Cancel"];
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
        if (response == NSAlertFirstButtonReturn) post(event);
    }];
}

// A native field, so the password is typed under macOS's secure input and never drawn by the app.
void poscar_system_ask_password(const uint8_t *title, size_t title_len, const uint8_t *help, size_t help_len) {
    NSWindow *window = settings_window();
    if (!window || window.attachedSheet) return;
    NSAlert *alert = [NSAlert new];
    alert.messageText = text(title, title_len);
    alert.informativeText = text(help, help_len);
    NSSecureTextField *field = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
    alert.accessoryView = field;
    [alert addButtonWithTitle:@"Sign In"];
    [alert addButtonWithTitle:@"Cancel"];
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        shared.password = field.stringValue;
        post(@"password");
    }];
    [alert.window makeFirstResponder:field];
}

// Gives the typed password out once.
uint64_t poscar_system_take_password(uint8_t *out, size_t cap) {
    NSData *data = [shared.password dataUsingEncoding:NSUTF8StringEncoding];
    shared.password = nil;
    size_t len = MIN(cap, data.length);
    memcpy(out, data.bytes, len);
    return len;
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
