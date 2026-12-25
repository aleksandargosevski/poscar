#import <AppKit/AppKit.h>

// The pressed key as text, nil for keys that type nothing Poscar knows.
NSString *poscar_chord(NSEvent *event);
// The event as a US keyboard would send it, when its own keyboard types other letters.
NSEvent *poscar_latin_event(NSEvent *event);
// The Carbon key code and modifiers of a chord; NO when it cannot be a global shortcut.
BOOL poscar_hot_key_code(NSString *chord, uint32_t *code, uint32_t *modifiers);
