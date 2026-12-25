// What the app shows outside its windows: notifications, the menu bar item, the Dock badge and a
// global shortcut. Everything the user does there comes back as a `poscar://app/…` event.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <UserNotifications/UserNotifications.h>
#import "poscar_keys.h"

void poscar_post_event(NSString *event);
NSWindow *poscar_main_window(void);

// The Swift versions before 0.3 had this name too, so their settings are found under it.
static NSString *const RELEASE_ID = @"io.github.aleksandargosevski.poscar";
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

// Development builds have a name, mail and passwords of their own.
int32_t poscar_system_is_release(void) { return [NSBundle.mainBundle.bundleIdentifier isEqualToString:RELEASE_ID]; }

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
    // While the released app runs next to a development build, the shortcut is its own.
    if (!poscar_system_is_release() && [NSRunningApplication runningApplicationsWithBundleIdentifier:RELEASE_ID].count) return noErr;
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
    [events setEventHandler:self andSelector:@selector(openURL:) forEventClass:kInternetEventClass andEventID:kAEGetURL];
    [NSApp addObserver:self forKeyPath:@"effectiveAppearance" options:0 context:NULL];
    [poscar_main_window() setFrameAutosaveName:@"PoscarMain"];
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

- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object change:(NSDictionary *)change context:(void *)context { post(@"redraw"); }

// A mailto: link from another app, in hex since it may hold any character.
- (void)openURL:(NSAppleEventDescriptor *)event {
    NSData *url = [[event paramDescriptorForKeyword:keyDirectObject].stringValue dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableString *hex = [NSMutableString new];
    for (NSUInteger i = 0; i < url.length; i++) [hex appendFormat:@"%02x", ((const uint8_t *)url.bytes)[i]];
    post([@"mail/" stringByAppendingString:hex]);
}

- (void)chooseColor:(NSColorPanel *)panel {
    NSColor *color = [panel.color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if (color) post([NSString stringWithFormat:@"color/%02x%02x%02x", (int)round(color.redComponent * 255), (int)round(color.greenComponent * 255), (int)round(color.blueComponent * 255)]);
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

// Takes a chord such as `ctrl+opt+m`, or nothing for none. Returns 0 when it cannot be had.
int32_t poscar_system_hot_key(const uint8_t *chord, size_t len) {
    static EventHotKeyRef key;
    if (key) UnregisterEventHotKey(key);
    key = NULL;
    if (len == 0) return 1;
    uint32_t code, modifiers;
    if (!poscar_hot_key_code(text(chord, len), &code, &modifiers)) return 0;
    return RegisterEventHotKey(code, modifiers, (EventHotKeyID){ HOT_KEY_SIGNATURE, 1 }, GetApplicationEventTarget(), 0, &key) == noErr;
}

// Without a Dock icon the app also has no menu bar and is not among those ⌘⇥ goes through.
void poscar_system_dock(int32_t is_on) {
    NSApplicationActivationPolicy policy = is_on ? NSApplicationActivationPolicyRegular : NSApplicationActivationPolicyAccessory;
    if (NSApp.activationPolicy == policy) return;
    NSWindow *front = NSApp.keyWindow;
    [NSApp setActivationPolicy:policy];
    // Changing it hides the windows.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!front) return;
        [NSApp activateIgnoringOtherApps:YES];
        [front makeKeyAndOrderFront:nil];
    });
}

// 1 when allowed, 0 when not and -1 while it is not known.
int32_t poscar_system_notifications_allowed(void) {
    static int32_t allowed = -1;
    [center() getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        dispatch_async(dispatch_get_main_queue(), ^{
            int32_t now = settings.authorizationStatus == UNAuthorizationStatusAuthorized || settings.authorizationStatus == UNAuthorizationStatusProvisional;
            if (now == allowed) return;
            allowed = now;
            post(@"redraw");
        });
    }];
    return allowed;
}

// A setting of the Swift versions as text, empty when it was never changed.
uint64_t poscar_system_swift_setting(const uint8_t *name, size_t name_len, uint8_t *out, size_t cap) {
    id value = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)text(name, name_len), (__bridge CFStringRef)RELEASE_ID));
    if (!value) return 0;
    NSData *data = [[value description] dataUsingEncoding:NSUTF8StringEncoding];
    size_t len = MIN(cap, data.length);
    memcpy(out, data.bytes, len);
    return len;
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

// Opens the macOS colour panel; every colour chosen in it is posted. Off closes it.
void poscar_system_colors(uint32_t rgb, int32_t is_on) {
    if (!is_on) {
        if (NSColorPanel.sharedColorPanelExists) [NSColorPanel.sharedColorPanel orderOut:nil];
        return;
    }
    NSColorPanel *panel = NSColorPanel.sharedColorPanel;
    panel.showsAlpha = NO;
    panel.target = nil;
    panel.color = [NSColor colorWithSRGBRed:(rgb >> 16 & 255) / 255.0 green:(rgb >> 8 & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:1];
    panel.target = shared;
    panel.action = @selector(chooseColor:);
    [panel orderFront:nil];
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
