// Key presses as text such as `cmd+shift+a`, the form of keybindings.json: for the keys of the
// native text editor, for recording shortcuts and for the global one.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import "poscar_keys.h"

typedef struct { uint16_t code; const char *plain, *shifted; } Key;

static const struct { uint16_t code; const char *name; } NAMED[] = {
    {36, "enter"}, {76, "enter"}, {53, "esc"}, {48, "tab"}, {49, "space"}, {51, "backspace"}, {117, "delete"}, {126, "up"},
    {125, "down"}, {123, "left"}, {124, "right"}, {115, "home"}, {119, "end"}, {116, "pageup"}, {121, "pagedown"},
};

// The US layout, for keyboards that type no Latin letters.
static const Key US[] = {
    {0, "a", "A"}, {1, "s", "S"}, {2, "d", "D"}, {3, "f", "F"}, {4, "h", "H"}, {5, "g", "G"}, {6, "z", "Z"}, {7, "x", "X"}, {8, "c", "C"}, {9, "v", "V"},
    {11, "b", "B"}, {12, "q", "Q"}, {13, "w", "W"}, {14, "e", "E"}, {15, "r", "R"}, {16, "y", "Y"}, {17, "t", "T"}, {18, "1", "!"}, {19, "2", "@"},
    {20, "3", "#"}, {21, "4", "$"}, {22, "6", "^"}, {23, "5", "%"}, {24, "=", "+"}, {25, "9", "("}, {26, "7", "&"}, {27, "-", "_"}, {28, "8", "*"},
    {29, "0", ")"}, {30, "]", "}"}, {31, "o", "O"}, {32, "u", "U"}, {33, "[", "{"}, {34, "i", "I"}, {35, "p", "P"}, {37, "l", "L"}, {38, "j", "J"},
    {39, "'", "\""}, {40, "k", "K"}, {41, ";", ":"}, {42, "\\", "|"}, {43, ",", "<"}, {44, "/", "?"}, {45, "n", "N"}, {46, "m", "M"}, {47, ".", ">"}, {50, "`", "~"},
};
enum { NAMED_COUNT = sizeof NAMED / sizeof *NAMED, US_COUNT = sizeof US / sizeof *US };

static BOOL is_latin(NSString *text) { return text.length == 1 && [text characterAtIndex:0] >= 32 && [text characterAtIndex:0] < 127; }

static NSString *us_key(NSEvent *event) {
    for (size_t i = 0; i < US_COUNT; i++) {
        if (US[i].code == event.keyCode) return @(event.modifierFlags & NSEventModifierFlagShift ? US[i].shifted : US[i].plain);
    }
    return nil;
}

NSString *poscar_chord(NSEvent *event) {
    NSEventModifierFlags flags = event.modifierFlags;
    BOOL cmd = (flags & NSEventModifierFlagCommand) != 0, shift = (flags & NSEventModifierFlagShift) != 0;
    BOOL opt = (flags & NSEventModifierFlagOption) != 0, ctrl = (flags & NSEventModifierFlagControl) != 0;
    NSString *key = nil;
    for (size_t i = 0; i < NAMED_COUNT; i++) {
        if (NAMED[i].code == event.keyCode) key = @(NAMED[i].name);
    }
    if (!key) {
        NSString *typed = event.charactersIgnoringModifiers;
        key = is_latin(typed) ? typed : us_key(event);
        if (!key) return nil;
        if (cmd || opt || ctrl) key = key.lowercaseString;
        else shift = NO;
    }
    return [NSString stringWithFormat:@"%@%@%@%@%@", ctrl ? @"ctrl+" : @"", opt ? @"opt+" : @"", shift ? @"shift+" : @"", cmd ? @"cmd+" : @"", key];
}

NSEvent *poscar_latin_event(NSEvent *event) {
    NSString *typed = event.charactersIgnoringModifiers;
    if (typed.length != 1 || [typed characterAtIndex:0] < 128 || [typed characterAtIndex:0] >= 0xF700) return event;
    NSString *key = us_key(event);
    if (!key) return event;
    return [NSEvent keyEventWithType:event.type location:event.locationInWindow modifierFlags:event.modifierFlags timestamp:event.timestamp windowNumber:event.windowNumber
        context:nil characters:key charactersIgnoringModifiers:key isARepeat:event.isARepeat keyCode:event.keyCode] ?: event;
}

BOOL poscar_hot_key_code(NSString *chord, uint32_t *code, uint32_t *modifiers) {
    NSMutableArray<NSString *> *parts = [[chord componentsSeparatedByString:@"+"] mutableCopy];
    if ([chord hasSuffix:@"++"]) {
        [parts removeLastObject];
        parts[parts.count - 1] = @"+";
    }
    NSString *key = parts.lastObject;
    [parts removeLastObject];
    *modifiers = ([parts containsObject:@"cmd"] ? cmdKey : 0) | ([parts containsObject:@"opt"] ? optionKey : 0)
        | ([parts containsObject:@"ctrl"] ? controlKey : 0);
    // Without one of these, a letter could never be typed again in any app.
    if (!*modifiers) return NO;
    if ([parts containsObject:@"shift"]) *modifiers |= shiftKey;
    for (size_t i = 0; i < NAMED_COUNT; i++) {
        if ([key isEqualToString:@(NAMED[i].name)]) {
            *code = NAMED[i].code;
            return YES;
        }
    }
    for (size_t i = 0; i < US_COUNT; i++) {
        BOOL is_shifted = [key isEqualToString:@(US[i].shifted)];
        if (!is_shifted && ![key isEqualToString:@(US[i].plain)]) continue;
        *code = US[i].code;
        if (is_shifted) *modifiers |= shiftKey;
        return YES;
    }
    return NO;
}
