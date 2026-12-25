// The native parts of a compose window: the text editor with macOS spelling, undo and input
// methods, the preview, and the panels that ask something. Main thread only.
#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <WebKit/WebKit.h>

// In poscar_web.m; wakes the app with an event.
void poscar_post_event(NSString *event);
NSWindow *poscar_main_window(void);

@interface PoscarTextView : NSTextView
@property(nonatomic) uint32_t draft;
@end

@interface PoscarDraft : NSObject <WKNavigationDelegate>
@property(nonatomic) uint32_t number;
@property(nonatomic, weak) NSWindow *window;
@property(nonatomic) NSScrollView *scroll;
@property(nonatomic) PoscarTextView *text;
@property(nonatomic) WKWebView *preview;
@property(nonatomic) NSArray<NSString *> *chosen;
@end

static NSMutableDictionary<NSNumber *, PoscarDraft *> *drafts;

static void post(uint32_t draft, NSString *what) {
    poscar_post_event([NSString stringWithFormat:@"poscar://compose/%u/%@", draft, what]);
}

@implementation PoscarTextView

- (void)cancelOperation:(id)sender { post(self.draft, @"close"); }

- (void)insertBacktab:(id)sender { post(self.draft, @"back"); }

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSArray<NSURL *> *files = [sender.draggingPasteboard readObjectsForClasses:@[ NSURL.class ] options:@{NSPasteboardURLReadingFileURLsOnlyKey : @YES}];
    if (files.count == 0) return [super performDragOperation:sender];
    drafts[@(self.draft)].chosen = [files valueForKey:@"path"];
    post(self.draft, @"chosen");
    return YES;
}

@end

@implementation PoscarDraft

- (void)webView:(WKWebView *)view
    decidePolicyForNavigationAction:(WKNavigationAction *)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
    if (action.navigationType == WKNavigationTypeLinkActivated) {
        [NSWorkspace.sharedWorkspace openURL:action.request.URL];
        decide(WKNavigationActionPolicyCancel);
    } else {
        decide(WKNavigationActionPolicyAllow);
    }
}

@end

// The ⌘ keys of a compose window while the caret is in its text. Returns whether the key was one.
BOOL poscar_compose_key(NSEvent *event) {
    NSResponder *first = event.window.firstResponder;
    if (![first isKindOfClass:PoscarTextView.class]) return NO;
    NSEventModifierFlags held = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagShift | NSEventModifierFlagOption | NSEventModifierFlagControl);
    BOOL shifted = held == (NSEventModifierFlagCommand | NSEventModifierFlagShift);
    if (held != NSEventModifierFlagCommand && !shifted) return NO;
    // Letters by position, so they work on every keyboard layout.
    NSString *what = nil;
    if (event.keyCode == 36) what = shifted ? @"later" : @"send";
    else if (shifted && event.keyCode == 51) what = @"discard";
    else if (shifted && event.keyCode == 0) what = @"attach";
    else if (shifted && event.keyCode == 8) what = @"copies";
    else if (shifted && event.keyCode == 35) what = @"preview";
    else if (!shifted && event.keyCode == 13) what = @"close";
    if (!what) return NO;
    post(((PoscarTextView *)first).draft, what);
    return YES;
}

static void focus_window_canvas(NSWindow *window) {
    for (NSView *view in window.contentView.subviews) {
        if ([NSStringFromClass(view.class) isEqualToString:@"UiMetalView"]) [window makeFirstResponder:view];
    }
}

// Finds the draft's window by the title it opens with and puts an editor into it. Returns 0 while
// the window is not there yet.
int32_t poscar_compose_attach(uint32_t number, const uint8_t *title, size_t title_len, const uint8_t *body, size_t body_len) {
    NSString *wanted = [[NSString alloc] initWithBytes:title length:title_len encoding:NSUTF8StringEncoding];
    NSWindow *window = nil;
    for (NSWindow *candidate in NSApp.windows) {
        if ([candidate.title isEqualToString:wanted]) window = candidate;
    }
    if (!window) return 0;
    if (!drafts) drafts = [NSMutableDictionary new];
    PoscarDraft *draft = [PoscarDraft new];
    draft.number = number;
    draft.window = window;
    draft.scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
    draft.scroll.hasVerticalScroller = YES;
    draft.scroll.drawsBackground = NO;
    draft.scroll.hidden = YES;
    PoscarTextView *text = [[PoscarTextView alloc] initWithFrame:draft.scroll.bounds];
    text.draft = number;
    text.minSize = NSZeroSize;
    text.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    text.verticallyResizable = YES;
    text.autoresizingMask = NSViewWidthSizable;
    text.textContainer.widthTracksTextView = YES;
    text.richText = NO;
    text.importsGraphics = NO;
    text.allowsUndo = YES;
    text.drawsBackground = NO;
    text.font = [NSFont systemFontOfSize:14];
    text.textColor = NSColor.textColor;
    text.textContainerInset = NSMakeSize(14, 12);
    // Markdown has to stay as typed.
    text.automaticQuoteSubstitutionEnabled = NO;
    text.automaticDashSubstitutionEnabled = NO;
    text.automaticTextReplacementEnabled = NO;
    text.continuousSpellCheckingEnabled = YES;
    text.string = [[NSString alloc] initWithBytes:body length:body_len encoding:NSUTF8StringEncoding] ?: @"";
    text.selectedRange = NSMakeRange(0, 0);
    draft.text = text;
    draft.scroll.documentView = text;
    [window.contentView addSubview:draft.scroll];
    drafts[@(number)] = draft;
    return 1;
}

void poscar_compose_detach(uint32_t number) {
    PoscarDraft *draft = drafts[@(number)];
    // The shell closes the window without choosing another one for the keyboard.
    NSWindow *mail = poscar_main_window();
    if (mail.isVisible && (draft.window.isKeyWindow || !NSApp.keyWindow)) {
        [mail makeKeyAndOrderFront:nil];
        focus_window_canvas(mail);
    }
    [draft.scroll removeFromSuperview];
    [draft.preview removeFromSuperview];
    [drafts removeObjectForKey:@(number)];
}

void poscar_compose_set_text(uint32_t number, const uint8_t *text, size_t len) {
    drafts[@(number)].text.string = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding] ?: @"";
}

// Window points from the top left, as the UI lays them out.
void poscar_compose_place(uint32_t number, float x, float y, float w, float h, int32_t shows_preview) {
    PoscarDraft *draft = drafts[@(number)];
    NSView *root = draft.window.contentView;
    if (!root) return;
    NSRect frame = NSMakeRect(x, root.isFlipped ? y : root.bounds.size.height - y - h, w, h);
    for (NSView *view in draft.preview ? @[ draft.scroll, draft.preview ] : @[ draft.scroll ]) {
        if (!NSEqualRects(view.frame, frame)) view.frame = frame;
    }
    draft.scroll.hidden = shows_preview != 0;
    draft.preview.hidden = shows_preview == 0;
}

// Something else is shown where the editor was.
void poscar_compose_hide(uint32_t number) {
    drafts[@(number)].scroll.hidden = YES;
    drafts[@(number)].preview.hidden = YES;
}

void poscar_compose_focus(uint32_t number, int32_t in_text) {
    PoscarDraft *draft = drafts[@(number)];
    if (in_text) [draft.window makeFirstResponder:draft.text];
    else focus_window_canvas(draft.window);
}

uint64_t poscar_compose_size(uint32_t number) {
    return [drafts[@(number)].text.string lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
}

uint64_t poscar_compose_copy(uint32_t number, uint8_t *out, size_t cap) {
    NSData *data = [drafts[@(number)].text.string dataUsingEncoding:NSUTF8StringEncoding];
    size_t len = MIN(cap, data.length);
    memcpy(out, data.bytes, len);
    return len;
}

void poscar_compose_preview(uint32_t number, const uint8_t *html, size_t len) {
    PoscarDraft *draft = drafts[@(number)];
    if (!draft) return;
    if (!draft.preview) {
        WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
        configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
        configuration.defaultWebpagePreferences.allowsContentJavaScript = NO;
        draft.preview = [[WKWebView alloc] initWithFrame:draft.scroll.frame configuration:configuration];
        draft.preview.navigationDelegate = draft;
        [draft.window.contentView addSubview:draft.preview];
    }
    [draft.preview loadHTMLString:[[NSString alloc] initWithBytes:html length:len encoding:NSUTF8StringEncoding] ?: @"" baseURL:nil];
}

void poscar_compose_choose_files(uint32_t number) {
    PoscarDraft *draft = drafts[@(number)];
    if (!draft.window) return;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.allowsMultipleSelection = YES;
    panel.canChooseDirectories = NO;
    [panel beginSheetModalForWindow:draft.window completionHandler:^(NSModalResponse response) {
        if (response != NSModalResponseOK) return;
        draft.chosen = [panel.URLs valueForKey:@"path"];
        post(number, @"chosen");
    }];
}

// The chosen paths, each ended by a zero byte.
uint64_t poscar_compose_chosen(uint32_t number, uint8_t *out, size_t cap) {
    NSMutableData *all = [NSMutableData new];
    for (NSString *path in drafts[@(number)].chosen) {
        [all appendData:[path dataUsingEncoding:NSUTF8StringEncoding]];
        [all appendBytes:"" length:1];
    }
    size_t len = MIN(cap, all.length);
    memcpy(out, all.bytes, len);
    return len;
}

// Asks before doing something that cannot be undone, and posts `answer` when the user agrees.
void poscar_compose_ask(uint32_t number, const uint8_t *question, size_t question_len, const uint8_t *button, size_t button_len, const uint8_t *answer, size_t answer_len) {
    PoscarDraft *draft = drafts[@(number)];
    if (!draft.window || draft.window.attachedSheet) return;
    NSString *event = [[NSString alloc] initWithBytes:answer length:answer_len encoding:NSUTF8StringEncoding];
    NSAlert *alert = [NSAlert new];
    alert.messageText = [[NSString alloc] initWithBytes:question length:question_len encoding:NSUTF8StringEncoding];
    [alert addButtonWithTitle:[[NSString alloc] initWithBytes:button length:button_len encoding:NSUTF8StringEncoding]];
    [alert addButtonWithTitle:@"Keep Editing"];
    [alert beginSheetModalForWindow:draft.window completionHandler:^(NSModalResponse response) {
        post(number, response == NSAlertFirstButtonReturn ? event : @"keep");
    }];
}

uint64_t poscar_mime_type(const uint8_t *extension, size_t extension_len, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSString *name = [[NSString alloc] initWithBytes:extension length:extension_len encoding:NSUTF8StringEncoding] ?: @"";
        NSString *type = [UTType typeWithFilenameExtension:name].preferredMIMEType ?: @"application/octet-stream";
        NSData *data = [type dataUsingEncoding:NSUTF8StringEncoding];
        size_t len = MIN(cap, data.length);
        memcpy(out, data.bytes, len);
        return len;
    }
}
