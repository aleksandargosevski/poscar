// The reading pane: web views laid over the slot the Blood UI reserves for it. Main thread only.
//
// A few views take turns. The conversations most likely to be opened next are rendered ahead in the
// ones behind the UI, so opening one only brings its view to the front.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <WebKit/WebKit.h>
#import <mach/mach_time.h>
#import <unistd.h>
#import "poscar_keys.h"

// The open conversation and its neighbours. Each view has a process of about 30 MB.
enum { VIEW_COUNT = 3 };

static NSString *const RESIZE_SCRIPT =
    @"(function(){document.querySelectorAll('iframe.body').forEach(function(f){try{var d=f.contentDocument;"
     "if(!d||!d.documentElement)return;var h=d.body?Math.ceil(d.body.getBoundingClientRect().height):d.documentElement.scrollHeight;"
     "if(h>0&&f.dataset.h!=String(h)){f.dataset.h=String(h);f.style.height=h+'px';}}catch(e){}});})();";

// What the app draws over the page shows through a hole cut into it.
@interface PoscarWebView : WKWebView
@property(nonatomic) NSRect hole;
@property(nonatomic) BOOL isBlocked;
@end
@implementation PoscarWebView
- (NSView *)hitTest:(NSPoint)point {
    if (self.isBlocked || NSPointInRect([self convertPoint:point fromView:self.superview], self.hole)) return nil;
    return [super hitTest:point];
}

- (void)cut:(NSRect)hole radius:(CGFloat)radius {
    self.hole = hole;
    CAShapeLayer *mask = nil;
    if (!NSIsEmptyRect(hole)) {
        CGMutablePathRef path = CGPathCreateMutable();
        CGPathAddRect(path, NULL, [self convertRectToLayer:self.bounds]);
        CGPathAddRoundedRect(path, NULL, [self convertRectToLayer:hole], radius, radius);
        mask = [CAShapeLayer layer];
        mask.path = path;
        mask.fillRule = kCAFillRuleEvenOdd;
        CGPathRelease(path);
    }
    self.layer.mask = mask;
}
@end

@interface PoscarPage : NSObject
@property(nonatomic) PoscarWebView *view;
@property(nonatomic) uint64_t key;
@property(nonatomic) uint64_t used;
@property(nonatomic) BOOL ready;
@end
@implementation PoscarPage
@end

@interface PoscarReader : NSObject <WKNavigationDelegate, WKUIDelegate>
@property(nonatomic) NSMutableArray<PoscarPage *> *pages;
@property(nonatomic) PoscarPage *shown;
@property(nonatomic) NSMutableArray<NSString *> *events;
@property(nonatomic) NSRect frame;
@property(nonatomic) NSRect cover;
@property(nonatomic) CGFloat coverRadius;
@property(nonatomic) BOOL isBlocked;
@property(nonatomic) uint64_t clock;
@property(nonatomic) uint64_t shownAt;
@property(nonatomic) BOOL logsTiming;
@end

static PoscarReader *reader;
static int event_pipe[2] = {-1, -1};

// The main window is the first one; compose windows come later.
NSWindow *poscar_main_window(void) {
    static __weak NSWindow *found;
    if (found) return found;
    for (NSWindow *window in NSApp.windows) {
        if ((window.styleMask & NSWindowStyleMaskTitled) && window.contentView) return found = window;
    }
    return nil;
}

static uint64_t microseconds(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000; }

@implementation PoscarReader

- (void)addPage {
    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    // srcdoc frames need this on; messages still cannot run scripts, the page CSP and frame sandbox block them.
    configuration.defaultWebpagePreferences.allowsContentJavaScript = YES;
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    PoscarPage *page = [PoscarPage new];
    page.view = [[PoscarWebView alloc] initWithFrame:self.frame configuration:configuration];
    page.view.navigationDelegate = self;
    page.view.UIDelegate = self;
    [page.view setValue:@NO forKey:@"drawsBackground"];
    [page.view loadHTMLString:@"" baseURL:nil];
    [self.pages addObject:page];
    [poscar_main_window().contentView addSubview:page.view positioned:NSWindowBelow relativeTo:nil];
}

- (PoscarPage *)pageFor:(uint64_t)key {
    for (PoscarPage *page in self.pages) {
        if (page.key == key) return page;
    }
    return nil;
}

- (PoscarPage *)load:(uint64_t)key html:(NSString *)html {
    PoscarPage *page = [self pageFor:key];
    if (!page) {
        for (PoscarPage *candidate in self.pages) {
            if (candidate != self.shown && (!page || candidate.used < page.used)) page = candidate;
        }
    }
    if (!page) {
        [self addPage];
        page = self.pages.lastObject;
    }
    page.key = key;
    page.used = ++self.clock;
    page.ready = NO;
    [page.view loadHTMLString:html baseURL:nil];
    return page;
}

- (void)show:(PoscarPage *)page {
    self.shownAt = microseconds();
    page.used = ++self.clock;
    if (self.shown != page) {
        [self putBack];
        self.shown = page;
        if (page.ready) [self bringForward];
    } else if (page.ready) {
        [self bringForward];
    }
}

- (void)bringForward {
    PoscarWebView *view = self.shown.view;
    NSView *root = poscar_main_window().contentView;
    view.frame = self.frame;
    [root addSubview:view positioned:NSWindowAbove relativeTo:nil];
    if (self.logsTiming && self.shownAt) {
        fprintf(stderr, "conversation on screen after %llu us\n", microseconds() - self.shownAt);
    }
    self.shownAt = 0;
    [self applyCover];
    [self resizeSoon:self.shown];
}

- (void)applyCover {
    PoscarWebView *view = self.shown.view;
    view.isBlocked = self.isBlocked;
    NSRect hole = NSIsEmptyRect(self.cover) ? NSZeroRect : NSIntersectionRect([view convertRect:self.cover fromView:view.superview], view.bounds);
    [view cut:hole radius:self.coverRadius];
}

- (void)putBack {
    if (!self.shown) return;
    [poscar_main_window().contentView addSubview:self.shown.view positioned:NSWindowBelow relativeTo:nil];
    self.shown = nil;
}

// Images and fonts settle after the page has loaded, so the frames are measured again.
- (void)resizeSoon:(PoscarPage *)page {
    for (NSNumber *delay in @[ @0.05, @0.3, @1.0, @2.5 ]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [page.view evaluateJavaScript:RESIZE_SCRIPT completionHandler:nil];
        });
    }
}

- (void)run:(NSString *)script {
    if (!self.shown) return;
    [self.shown.view evaluateJavaScript:script completionHandler:nil];
    [self resizeSoon:self.shown];
}

- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)navigation {
    for (PoscarPage *page in self.pages) {
        if (page.view != view || page.key == 0) continue;
        uint64_t key = page.key;
        [view evaluateJavaScript:RESIZE_SCRIPT completionHandler:^(id result, NSError *error) {
            if (page.key != key) return;
            page.ready = YES;
            if (page == self.shown) [self bringForward];
        }];
    }
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)view {
    for (PoscarPage *page in self.pages) {
        if (page.view != view) continue;
        page.key = 0;
        page.ready = NO;
        if (page == self.shown) [self send:@"poscar://crashed"];
    }
}

- (void)webView:(WKWebView *)view
    decidePolicyForNavigationAction:(WKNavigationAction *)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
    NSURL *url = action.request.URL;
    BOOL isOwnContent = [url.absoluteString isEqualToString:@"about:blank"] || [url.absoluteString isEqualToString:@"about:srcdoc"]
        || [url.scheme isEqualToString:@"data"];
    if (isOwnContent && action.navigationType == WKNavigationTypeOther) {
        decide(WKNavigationActionPolicyAllow);
        return;
    }
    // Only a click may leave the page; mail cannot send the reader anywhere by itself.
    if (action.navigationType == WKNavigationTypeLinkActivated) [self open:url];
    decide(WKNavigationActionPolicyCancel);
}

- (WKWebView *)webView:(WKWebView *)view
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)action
                    windowFeatures:(WKWindowFeatures *)features {
    if (action.navigationType == WKNavigationTypeLinkActivated) [self open:action.request.URL];
    return nil;
}

- (void)open:(NSURL *)url {
    NSString *scheme = url.scheme.lowercaseString;
    if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) {
        [NSWorkspace.sharedWorkspace openURL:url];
    } else if ([scheme isEqualToString:@"poscar"]) {
        long long number = url.lastPathComponent.longLongValue;
        if ([url.host isEqualToString:@"toggle"]) {
            [self run:[NSString stringWithFormat:@"document.getElementById('m%lld')?.classList.toggle('open')", number]];
        } else if ([url.host isEqualToString:@"quotes"]) {
            [self run:[NSString stringWithFormat:@"document.getElementById('f%lld')?.contentDocument?.documentElement.classList.toggle('show-quotes')", number]];
        } else {
            [self send:url.absoluteString];
        }
    }
}

// Hex, since a chord may hold any character. A second without a key ends the shortcut.
- (void)record:(NSString *)chord {
    NSData *text = [chord dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableString *hex = [NSMutableString new];
    for (NSUInteger i = 0; i < text.length; i++) [hex appendFormat:@"%02x", ((const uint8_t *)text.bytes)[i]];
    [self send:[@"poscar://keys/" stringByAppendingString:hex]];
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [self performSelector:@selector(send:) withObject:@"poscar://keys-done" afterDelay:1];
}

- (void)send:(NSString *)event {
    [self.events addObject:event];
    char byte = 1;
    if (write(event_pipe[1], &byte, 1) != 1) NSLog(@"Poscar: could not wake the app for %@", event);
}

@end

void poscar_post_event(NSString *event) { [reader send:event]; }

// In poscar_compose.m.
BOOL poscar_compose_key(NSEvent *event);

static BOOL is_recording, is_typing;

// Key presses go to `poscar://keys/…` events instead of the app, until this is turned off.
void poscar_record_keys(int32_t is_on) {
    is_recording = is_on != 0;
    [NSObject cancelPreviousPerformRequestsWithTarget:reader];
}

// Whether text is typed in the main window.
void poscar_set_typing(int32_t is_on) { is_typing = is_on != 0; }

// Keys always go to the app, whose shortcuts work the same with a conversation open. Only ⌘C and ⌘A
// stay with the page, so its text can be copied.
static void route_keys(void) {
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
        if (is_recording) {
            NSString *chord = poscar_chord(event);
            if (chord) [reader record:chord];
            return nil;
        }
        if (poscar_compose_key(event)) return nil;
        // Shortcuts are found by where the key is, whatever letters the keyboard types.
        if (event.window == poscar_main_window() && !is_typing) event = poscar_latin_event(event);
        NSResponder *first = event.window.firstResponder;
        BOOL isCopy = (event.modifierFlags & NSEventModifierFlagCommand) && (event.keyCode == 8 || event.keyCode == 0);
        if (isCopy || ![first isKindOfClass:NSView.class]) return event;
        for (NSView *view = (NSView *)first; view; view = view.superview) {
            if (![view isKindOfClass:WKWebView.class]) continue;
            for (NSView *sibling in event.window.contentView.subviews) {
                if ([NSStringFromClass(sibling.class) isEqualToString:@"UiMetalView"]) [event.window makeFirstResponder:sibling];
            }
            break;
        }
        return event;
    }];
}

enum { TITLE_BAR_HEIGHT = 52 };
static float title_button[2];

// Where the UI has its button in the title bar.
void poscar_title_button(float from, float to) { title_button[0] = from, title_button[1] = to; }

// macOS keeps clicks in the title bar for moving the window, so those on the button are handed over.
static void route_title_clicks(void) {
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^NSEvent *(NSEvent *event) {
        NSView *root = poscar_main_window().contentView;
        if (!root || event.window != root.window || event.window.attachedSheet) return event;
        NSPoint at = [root convertPoint:event.locationInWindow fromView:nil];
        CGFloat top = root.isFlipped ? at.y : root.bounds.size.height - at.y;
        BOOL is_button = at.x >= title_button[0] && at.x < title_button[1];
        // The outermost points resize the window.
        if (!is_button || top < 6 || top > TITLE_BAR_HEIGHT) return event;
        for (NSView *view in root.subviews) {
            if (![NSStringFromClass(view.class) isEqualToString:@"UiMetalView"]) continue;
            if (!event.window.isKeyWindow) [event.window makeKeyAndOrderFront:nil];
            [view mouseDown:event];
            return nil;
        }
        return event;
    }];
}

// Returns the descriptor that becomes readable when `poscar_web_event` has something.
int32_t poscar_web_start(int32_t logs_timing) {
    if (reader) return event_pipe[0];
    if (pipe(event_pipe) != 0) return -1;
    reader = [PoscarReader new];
    reader.pages = [NSMutableArray new];
    reader.events = [NSMutableArray new];
    reader.logsTiming = logs_timing != 0;
    route_keys();
    route_title_clicks();
    return event_pipe[0];
}

// Adds one web view and returns whether more are wanted. Each starts a WebKit process, which takes
// far longer than showing a conversation, so they are all made early, but after the window is up.
int32_t poscar_web_warm(void) {
    if (reader.pages.count < VIEW_COUNT) [reader addPage];
    return reader.pages.count < VIEW_COUNT;
}

// Removes the oldest event and returns its length, 0 when there is none.
uint64_t poscar_web_event(uint8_t *out, size_t cap) {
    if (reader.events.count == 0) return 0;
    char byte;
    if (read(event_pipe[0], &byte, 1) != 1) return 0;
    NSData *event = [reader.events.firstObject dataUsingEncoding:NSUTF8StringEncoding];
    [reader.events removeObjectAtIndex:0];
    size_t len = MIN(cap, event.length);
    memcpy(out, event.bytes, len);
    return len;
}

int32_t poscar_web_has(uint64_t key) { return [reader pageFor:key] != nil; }

// Renders a conversation behind the UI. The key changes with anything that changes the page.
void poscar_web_prepare(uint64_t key, const uint8_t *html, size_t len) {
    @autoreleasepool {
        NSString *page = [[NSString alloc] initWithBytes:html length:len encoding:NSUTF8StringEncoding];
        if (page) [reader load:key html:page];
    }
}

// Returns 0 when the conversation has to be prepared first.
int32_t poscar_web_show(uint64_t key) {
    PoscarPage *page = [reader pageFor:key];
    if (!page) return 0;
    [reader show:page];
    return 1;
}

void poscar_web_hide(void) { [reader putBack]; }

// `x` and `y` are window points from the top left; the content view counts from the bottom.
void poscar_web_place(float x, float y, float w, float h) {
    NSView *root = poscar_main_window().contentView;
    if (!root) return;
    CGFloat top = root.isFlipped ? y : root.bounds.size.height - y - h;
    NSRect frame = NSMakeRect(x, top, w, h);
    if (NSEqualRects(reader.frame, frame)) return;
    reader.frame = frame;
    for (PoscarPage *page in reader.pages) page.view.frame = frame;
    [reader applyCover];
}

// Lets the app's own drawing through where it covers the page; no size means it covers nothing.
// A modal cover keeps clicks away from the whole page.
void poscar_web_cover(float x, float y, float w, float h, float radius, int32_t is_modal) {
    NSView *root = poscar_main_window().contentView;
    if (!root) return;
    NSRect cover = w > 0 ? NSMakeRect(x, root.isFlipped ? y : root.bounds.size.height - y - h, w, h) : NSZeroRect;
    if (NSEqualRects(reader.cover, cover) && reader.isBlocked == (is_modal != 0)) return;
    reader.cover = cover;
    reader.coverRadius = radius;
    reader.isBlocked = is_modal != 0;
    [reader applyCover];
}

void poscar_web_scroll(float pages) {
    [reader run:[NSString stringWithFormat:@"window.scrollBy({top:window.innerHeight*%f*0.85,behavior:'smooth'})", pages]];
}

// Opens a message of the shown conversation and brings it into view.
void poscar_web_focus(uint32_t message) {
    [reader run:[NSString stringWithFormat:@"(function(){var m=document.getElementById('m%u');if(!m)return;m.classList.add('open');"
        "document.querySelectorAll('.msg.focused').forEach(function(e){e.classList.remove('focused')});"
        "m.classList.add('focused');m.scrollIntoView({behavior:'smooth',block:'start'});})()", message]];
}

int32_t poscar_is_dark(void) {
    NSAppearanceName name = [NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]];
    return [name isEqualToString:NSAppearanceNameDarkAqua];
}

// Opens a saved attachment with its default app, or shows it in Finder.
int32_t poscar_open_file(const uint8_t *path, size_t len, int32_t reveals) {
    NSString *name = [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding];
    if (!name) return 0;
    NSURL *url = [NSURL fileURLWithPath:name];
    if (reveals) {
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[ url ]];
        return 1;
    }
    return [NSWorkspace.sharedWorkspace openURL:url];
}
