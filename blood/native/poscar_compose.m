// The native parts of a compose window: the text editor with macOS spelling, undo and input
// methods, the preview, and the panels that ask something. Main thread only.
#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <WebKit/WebKit.h>
#import "poscar_keys.h"

// In poscar_web.m; wakes the app with an event.
void poscar_post_event(NSString *event);
NSWindow *poscar_main_window(void);

@interface PoscarTextView : NSTextView
@property(nonatomic) uint32_t draft;
@end

// The signature and the quoted message as they will be sent. They scroll, but the keyboard stays
// with the text above them.
@interface PoscarSnippet : WKWebView
@end
@implementation PoscarSnippet
- (BOOL)acceptsFirstResponder { return NO; }
@end

@interface PoscarDraft : NSObject <WKNavigationDelegate>
@property(nonatomic) uint32_t number;
@property(nonatomic, weak) NSWindow *window;
@property(nonatomic) NSScrollView *scroll;
@property(nonatomic) PoscarTextView *text;
@property(nonatomic) WKWebView *preview;
@property(nonatomic) NSArray<NSString *> *chosen;
@property(nonatomic) NSMutableDictionary<NSNumber *, PoscarSnippet *> *snippets;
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

- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)navigation { [self measure:view]; }

// Posts how tall the page is, so the window can make room for it.
- (void)measure:(WKWebView *)view {
    NSNumber *which = [self.snippets allKeysForObject:(PoscarSnippet *)view].firstObject;
    if (!which) return;
    [view evaluateJavaScript:@"Math.ceil(document.body.getBoundingClientRect().height)" completionHandler:^(id height, NSError *error) {
        if ([height isKindOfClass:NSNumber.class]) post(self.number, [NSString stringWithFormat:@"height-%@-%d", which, [height intValue]]);
    }];
}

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

// Chords and what they do in a compose window, as Blood last set them.
static NSDictionary<NSString *, NSString *> *composer_keys;

// `keys` has a line for each: the chord, a space and the name of the event.
void poscar_compose_set_keys(const uint8_t *keys, size_t len) {
    NSMutableDictionary *all = [NSMutableDictionary new];
    for (NSString *line in [[[NSString alloc] initWithBytes:keys length:len encoding:NSUTF8StringEncoding] componentsSeparatedByString:@"\n"]) {
        NSArray<NSString *> *parts = [line componentsSeparatedByString:@" "];
        if (parts.count == 2) all[parts[0]] = parts[1];
    }
    composer_keys = all;
}

// The shortcuts of a compose window while the caret is in its text. Returns whether this was one.
BOOL poscar_compose_key(NSEvent *event) {
    NSResponder *first = event.window.firstResponder;
    if (![first isKindOfClass:PoscarTextView.class] || ((PoscarTextView *)first).hasMarkedText) return NO;
    NSString *chord = poscar_chord(event), *what = chord ? composer_keys[chord] : nil;
    // Keys that type something stay with the text.
    BOOL types = !(event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) && ![chord isEqualToString:@"esc"];
    if (!what || types) return NO;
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
    // Number 0 is the signature editor in the settings.
    text.font = number ? [NSFont systemFontOfSize:14] : [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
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
    if (number != 0) {
        [window setFrameUsingName:@"PoscarComposer"];
        [window setFrameAutosaveName:@"PoscarComposer"];
    }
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
    for (PoscarSnippet *snippet in draft.snippets.allValues) [snippet removeFromSuperview];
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

static WKWebView *new_page(Class kind, NSRect frame, PoscarDraft *draft) {
    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    configuration.defaultWebpagePreferences.allowsContentJavaScript = NO;
    WKWebView *page = [[kind alloc] initWithFrame:frame configuration:configuration];
    page.navigationDelegate = draft;
    [draft.window.contentView addSubview:page];
    return page;
}

// Loads a part of the message that is shown rendered. It stays hidden until it is placed.
void poscar_compose_snippet(uint32_t number, uint32_t which, const uint8_t *html, size_t len) {
    PoscarDraft *draft = drafts[@(number)];
    if (!draft) return;
    if (!draft.snippets) draft.snippets = [NSMutableDictionary new];
    PoscarSnippet *snippet = draft.snippets[@(which)];
    if (!snippet) {
        snippet = (PoscarSnippet *)new_page(PoscarSnippet.class, NSMakeRect(0, 0, 400, 24), draft);
        snippet.hidden = YES;
        draft.snippets[@(which)] = snippet;
    }
    [snippet loadHTMLString:[[NSString alloc] initWithBytes:html length:len encoding:NSUTF8StringEncoding] ?: @"" baseURL:nil];
}

// No height hides it.
void poscar_compose_place_snippet(uint32_t number, uint32_t which, float x, float y, float w, float h) {
    PoscarDraft *draft = drafts[@(number)];
    PoscarSnippet *snippet = draft.snippets[@(which)];
    NSView *root = draft.window.contentView;
    if (!snippet || !root) return;
    snippet.hidden = h <= 0;
    if (h <= 0) return;
    NSRect frame = NSMakeRect(x, root.isFlipped ? y : root.bounds.size.height - y - h, w, h);
    if (NSEqualRects(snippet.frame, frame)) return;
    BOOL wraps_anew = snippet.frame.size.width != frame.size.width;
    snippet.frame = frame;
    if (wraps_anew) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 20), dispatch_get_main_queue(), ^{ [draft measure:snippet]; });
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
    if (!draft.preview) draft.preview = new_page(WKWebView.class, draft.scroll.frame, draft);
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

// Asks when to send, and posts the time in milliseconds since 1970.
void poscar_compose_ask_time(uint32_t number) {
    PoscarDraft *draft = drafts[@(number)];
    if (!draft.window || draft.window.attachedSheet) return;
    NSDatePicker *picker = [[NSDatePicker alloc] initWithFrame:NSMakeRect(0, 0, 230, 28)];
    picker.datePickerStyle = NSDatePickerStyleTextFieldAndStepper;
    picker.datePickerElements = NSDatePickerElementFlagYearMonthDay | NSDatePickerElementFlagHourMinute;
    picker.minDate = [NSDate date];
    picker.dateValue = [NSDate dateWithTimeIntervalSinceNow:3600];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"When should it be sent?";
    alert.accessoryView = picker;
    [alert addButtonWithTitle:@"Schedule"];
    [alert addButtonWithTitle:@"Cancel"];
    [alert beginSheetModalForWindow:draft.window completionHandler:^(NSModalResponse response) {
        if (response == NSAlertFirstButtonReturn) post(number, [NSString stringWithFormat:@"at-%lld", (long long)(picker.dateValue.timeIntervalSince1970 * 1000)]);
    }];
    [alert.window makeFirstResponder:picker];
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
