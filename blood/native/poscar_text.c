// Legacy mail charsets (ISO-8859-2, Windows-1250, KOI8-R, Shift_JIS, …) to UTF-8, with the system's tables.
#include <CoreFoundation/CoreFoundation.h>
#include <stdint.h>

// Returns 0 when the charset is unknown or the bytes are not valid in it.
int32_t poscar_text_decode(const uint8_t *name, size_t name_len, const uint8_t *data, size_t len, uint8_t *out, size_t cap, uint64_t *out_len) {
    *out_len = 0;
    CFStringRef label = CFStringCreateWithBytes(NULL, name, (CFIndex)name_len, kCFStringEncodingASCII, false);
    if (!label) return 0;
    CFStringEncoding encoding = CFStringConvertIANACharSetNameToEncoding(label);
    CFRelease(label);
    if (encoding == kCFStringEncodingInvalidId) return 0;
    CFStringRef text = CFStringCreateWithBytes(NULL, data, (CFIndex)len, encoding, true);
    if (!text) return 0;
    CFIndex length = CFStringGetLength(text);
    CFIndex used = 0;
    CFIndex converted = CFStringGetBytes(text, CFRangeMake(0, length), kCFStringEncodingUTF8, '?', false, out, (CFIndex)cap, &used);
    CFRelease(text);
    *out_len = (uint64_t)used;
    return converted == length;
}
