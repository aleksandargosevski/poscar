// Saved passwords and Google sign-in. These calls block; only background threads make them.
#import <Foundation/Foundation.h>
#import <Security/Security.h>

static NSString *const SERVICE = @"io.github.aleksandargosevski.poscar";
// All secrets share one item, so macOS asks for access once instead of once per account.
static NSString *const VAULT = @"poscar.secrets";

static uint64_t copy_text(NSString *text, uint8_t *out, size_t cap) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    size_t len = MIN(cap, data.length);
    memcpy(out, data.bytes, len);
    return len;
}

static NSData *read_item(NSString *account, OSStatus *status) {
    NSDictionary *query = @{
        (id)kSecClass : (id)kSecClassGenericPassword,
        (id)kSecAttrService : SERVICE,
        (id)kSecAttrAccount : account,
        (id)kSecReturnData : @YES,
    };
    CFTypeRef found = NULL;
    *status = SecItemCopyMatching((CFDictionaryRef)query, &found);
    return *status == errSecSuccess ? CFBridgingRelease(found) : nil;
}

// Returns 1 with the secret in `out`, or 0 with the reason.
int32_t poscar_secret(const uint8_t *account, size_t account_len, uint8_t *out, size_t cap, uint64_t *out_len) {
    @autoreleasepool {
        static NSDictionary *vault;
        static NSLock *lock;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ lock = [NSLock new]; });
        NSString *name = [[NSString alloc] initWithBytes:account length:account_len encoding:NSUTF8StringEncoding] ?: @"";

        OSStatus status = errSecSuccess;
        [lock lock];
        if (!vault) {
            NSData *data = read_item(VAULT, &status);
            id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            if ([parsed isKindOfClass:NSDictionary.class]) vault = parsed;
        }
        id secret = vault[name];
        [lock unlock];
        if (![secret isKindOfClass:NSString.class]) {
            // Accounts from before the shared item had an item each.
            NSData *own = status == errSecSuccess || status == errSecItemNotFound ? read_item(name, &status) : nil;
            secret = own ? [[NSString alloc] initWithData:own encoding:NSUTF8StringEncoding] : nil;
        }
        if (secret) {
            *out_len = copy_text(secret, out, cap);
            return 1;
        }
        NSString *reason = CFBridgingRelease(SecCopyErrorMessageString(status, NULL)) ?: @"unknown error";
        *out_len = copy_text(reason, out, cap);
        return 0;
    }
}

static NSString *client_value(NSString *plist_key, const char *variable) {
    NSString *value = [NSBundle.mainBundle objectForInfoDictionaryKey:plist_key];
    if (value.length > 0) return value;
    const char *from_environment = getenv(variable);
    return from_environment ? @(from_environment) : @"";
}

static NSString *form_encoded(NSString *value) {
    NSCharacterSet *plain = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"];
    return [value stringByAddingPercentEncodingWithAllowedCharacters:plain];
}

// Trades a refresh token for an access token. Returns 1 with the token in `out`, 0 when Google
// could not be reached, or -1 when it refused, with the reason.
int32_t poscar_google_token(const uint8_t *refresh, size_t refresh_len, uint8_t *out, size_t cap, uint64_t *out_len, int64_t *lifetime_s) {
    @autoreleasepool {
        *lifetime_s = 0;
        NSString *client = client_value(@"PoscarGoogleClientID", "POSCAR_GOOGLE_CLIENT_ID");
        NSString *secret = client_value(@"PoscarGoogleClientSecret", "POSCAR_GOOGLE_CLIENT_SECRET");
        if (client.length == 0 || secret.length == 0) {
            *out_len = copy_text(@"Google sign-in is not configured in this build", out, cap);
            return -1;
        }
        NSString *token = [[NSString alloc] initWithBytes:refresh length:refresh_len encoding:NSUTF8StringEncoding] ?: @"";
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://oauth2.googleapis.com/token"]];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 25;
        [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
        request.HTTPBody = [[NSString stringWithFormat:@"grant_type=refresh_token&refresh_token=%@&client_id=%@&client_secret=%@",
            form_encoded(token), form_encoded(client), form_encoded(secret)] dataUsingEncoding:NSUTF8StringEncoding];

        __block NSDictionary *reply = nil;
        __block NSInteger code = 0;
        __block NSString *failure = nil;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        NSURLSession *session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
        [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            failure = error.localizedDescription;
            code = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            if ([parsed isKindOfClass:NSDictionary.class]) reply = parsed;
            dispatch_semaphore_signal(done);
        }] resume];
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        [session finishTasksAndInvalidate];

        id access = reply[@"access_token"];
        if (code == 200 && [access isKindOfClass:NSString.class]) {
            id lifetime = reply[@"expires_in"];
            *lifetime_s = [lifetime isKindOfClass:NSNumber.class] ? [lifetime longLongValue] : 3600;
            *out_len = copy_text(access, out, cap);
            return 1;
        }
        if ([reply[@"error"] isEqual:@"invalid_grant"]) {
            *out_len = copy_text(@"Google sign-in expired or was revoked; sign in again in Settings", out, cap);
            return -1;
        }
        *out_len = copy_text(failure ?: [NSString stringWithFormat:@"Google answered %ld", (long)code], out, cap);
        return code >= 400 && code < 500 ? -1 : 0;
    }
}

// Leaves at once: a thread may be waiting for a server, and every change is already on disk.
void poscar_quit(int32_t code) { _exit(code); }
