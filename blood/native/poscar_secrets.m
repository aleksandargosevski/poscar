// Saved passwords and Google refresh tokens. These calls block; only background threads make them.
#import <Foundation/Foundation.h>
#import <Security/Security.h>

static NSString *const SERVICE = @"io.github.aleksandargosevski.poscar";
// All secrets of an app share one item, so macOS asks for access once instead of once per account.
// The released app shares it with the Swift versions, so either can follow the other. Development
// builds only read that one and write their own.
static NSString *const RELEASE_VAULT = @"poscar.secrets";
static NSString *own_vault;

// In poscar_system.m.
int32_t poscar_system_is_release(void);

static NSString *text_of(const uint8_t *bytes, size_t len) {
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"";
}

static uint64_t copy_text(NSString *text, uint8_t *out, size_t cap) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    size_t len = MIN(cap, data.length);
    memcpy(out, data.bytes, len);
    return len;
}

static NSString *reason(OSStatus status) { return CFBridgingRelease(SecCopyErrorMessageString(status, NULL)) ?: @"unknown error"; }

static NSDictionary *item_named(NSString *account) {
    return @{ (id)kSecClass : (id)kSecClassGenericPassword, (id)kSecAttrService : SERVICE, (id)kSecAttrAccount : account };
}

static NSData *read_item(NSString *account, OSStatus *status) {
    NSMutableDictionary *query = [item_named(account) mutableCopy];
    query[(id)kSecReturnData] = @YES;
    CFTypeRef found = NULL;
    *status = SecItemCopyMatching((CFDictionaryRef)query, &found);
    return *status == errSecSuccess ? CFBridgingRelease(found) : nil;
}

static NSMutableDictionary<NSString *, NSDictionary *> *vaults;
static NSLock *lock;

__attribute__((constructor)) static void prepare(void) {
    vaults = [NSMutableDictionary new];
    lock = [NSLock new];
    own_vault = poscar_system_is_release() ? RELEASE_VAULT : @"poscar.blood.secrets";
}

// Call with the lock held. A failed read is not remembered, so a later call can ask again.
static NSDictionary *vault(NSString *name, OSStatus *status) {
    *status = errSecSuccess;
    if (vaults[name]) return vaults[name];
    NSData *data = read_item(name, status);
    id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    if (*status == errSecSuccess && ![parsed isKindOfClass:NSDictionary.class]) *status = errSecDecode;
    if (*status == errSecItemNotFound) {
        *status = errSecSuccess;
        parsed = @{};
    }
    if (*status == errSecSuccess) vaults[name] = parsed;
    return vaults[name];
}

// Changes one entry of the app's own vault, or deletes it for nil. A vault that cannot be read is
// left alone, since writing would lose what is in it.
static OSStatus change_own(NSString *account, NSString *secret) {
    OSStatus status;
    NSMutableDictionary *secrets = [vault(own_vault, &status) mutableCopy];
    if (status != errSecSuccess) return status;
    if (!secret && !secrets[account]) return errSecSuccess;
    secrets[account] = secret;
    NSData *data = [NSJSONSerialization dataWithJSONObject:secrets options:0 error:NULL];
    NSDictionary *item = item_named(own_vault);
    status = SecItemUpdate((CFDictionaryRef)item, (CFDictionaryRef) @{ (id)kSecValueData : data });
    if (status == errSecItemNotFound) {
        NSMutableDictionary *added = [item mutableCopy];
        added[(id)kSecValueData] = data;
        added[(id)kSecAttrAccessible] = (id)kSecAttrAccessibleAfterFirstUnlock;
        added[(id)kSecAttrLabel] = @"Poscar mail accounts";
        status = SecItemAdd((CFDictionaryRef)added, NULL);
    }
    if (status == errSecSuccess) vaults[own_vault] = secrets;
    return status;
}

// Returns 1 with the secret in `out`, or 0 with the reason.
int32_t poscar_secret(const uint8_t *account, size_t account_len, uint8_t *out, size_t cap, uint64_t *out_len) {
    @autoreleasepool {
        NSString *name = text_of(account, account_len);
        OSStatus status;
        [lock lock];
        id secret = vault(own_vault, &status)[name];
        if (!secret) secret = vault(RELEASE_VAULT, &status)[name];
        [lock unlock];
        if (![secret isKindOfClass:NSString.class]) {
            // Accounts from before the shared item had an item each.
            NSData *own = status == errSecSuccess ? read_item(name, &status) : nil;
            secret = own ? [[NSString alloc] initWithData:own encoding:NSUTF8StringEncoding] : nil;
        }
        *out_len = copy_text(secret ?: reason(status), out, cap);
        return secret != nil;
    }
}

// Returns 1, or 0 with the reason in `out`.
int32_t poscar_secret_save(const uint8_t *account, size_t account_len, const uint8_t *secret, size_t secret_len, uint8_t *out, size_t cap, uint64_t *out_len) {
    @autoreleasepool {
        [lock lock];
        OSStatus status = change_own(text_of(account, account_len), text_of(secret, secret_len));
        [lock unlock];
        *out_len = status == errSecSuccess ? 0 : copy_text(reason(status), out, cap);
        return status == errSecSuccess;
    }
}

void poscar_secret_forget(const uint8_t *account, size_t account_len) {
    @autoreleasepool {
        [lock lock];
        OSStatus status = change_own(text_of(account, account_len), nil);
        [lock unlock];
        if (status != errSecSuccess) NSLog(@"Poscar: a saved password was not deleted: %@", reason(status));
    }
}

// Leaves at once: a thread may be waiting for a server, and every change is already on disk.
void poscar_quit(int32_t code) { _exit(code); }
