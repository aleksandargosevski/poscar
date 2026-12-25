// Signing in with Google: consent in the browser with PKCE and a redirect to this Mac, then tokens
// for IMAP and SMTP. See developers.google.com/identity/protocols/oauth2/native-app.
// These calls block; only background threads make them.
#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <arpa/inet.h>
#import <poll.h>
#import <stdatomic.h>
#import <sys/socket.h>

enum { SIGN_IN_WAIT_S = 300, POLL_MS = 200 };

static atomic_bool is_cancelled;

static uint64_t copy_text(NSString *text, uint8_t *out, size_t cap) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    size_t len = MIN(cap, data.length);
    memcpy(out, data.bytes, len);
    return len;
}

static NSString *client_value(NSString *plist_key, const char *variable) {
    NSString *value = [NSBundle.mainBundle objectForInfoDictionaryKey:plist_key];
    if (value.length > 0) return value;
    const char *from_environment = getenv(variable);
    return from_environment ? @(from_environment) : @"";
}

static NSString *client_id(void) { return client_value(@"PoscarGoogleClientID", "POSCAR_GOOGLE_CLIENT_ID"); }
static NSString *client_secret(void) { return client_value(@"PoscarGoogleClientSecret", "POSCAR_GOOGLE_CLIENT_SECRET"); }

int32_t poscar_google_is_configured(void) { return client_id().length > 0 && client_secret().length > 0; }

static NSString *form(NSDictionary<NSString *, NSString *> *fields) {
    NSCharacterSet *plain = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"];
    NSMutableArray *parts = [NSMutableArray new];
    [fields enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        [parts addObject:[NSString stringWithFormat:@"%@=%@", key, [value stringByAddingPercentEncodingWithAllowedCharacters:plain]]];
    }];
    return [parts componentsJoinedByString:@"&"];
}

// Returns Google's answer; `code` is 0 with a reason in `failure` when it could not be reached.
static NSDictionary *ask_for_tokens(NSDictionary *fields, NSInteger *code, NSString **failure) {
    NSMutableDictionary *all = [fields mutableCopy];
    all[@"client_id"] = client_id();
    all[@"client_secret"] = client_secret();
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://oauth2.googleapis.com/token"]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 25;
    [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [form(all) dataUsingEncoding:NSUTF8StringEncoding];

    __block NSDictionary *reply = nil;
    __block NSInteger status = 0;
    __block NSString *problem = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSession *session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        problem = error.localizedDescription;
        status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if ([parsed isKindOfClass:NSDictionary.class]) reply = parsed;
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    [session finishTasksAndInvalidate];
    *code = status;
    *failure = problem;
    return reply;
}

static NSString *text_in(NSDictionary *reply, NSString *key) {
    id value = reply[key];
    return [value isKindOfClass:NSString.class] ? value : nil;
}

// Trades a refresh token for an access token. Returns 1 with the token in `out`, 0 when Google
// could not be reached, or -1 when it refused, with the reason.
int32_t poscar_google_token(const uint8_t *refresh, size_t refresh_len, uint8_t *out, size_t cap, uint64_t *out_len, int64_t *lifetime_s) {
    @autoreleasepool {
        *lifetime_s = 0;
        if (!poscar_google_is_configured()) {
            *out_len = copy_text(@"Google sign-in is not configured in this build", out, cap);
            return -1;
        }
        NSString *token = [[NSString alloc] initWithBytes:refresh length:refresh_len encoding:NSUTF8StringEncoding] ?: @"";
        NSInteger code = 0;
        NSString *failure = nil;
        NSDictionary *reply = ask_for_tokens(@{ @"grant_type" : @"refresh_token", @"refresh_token" : token }, &code, &failure);
        NSString *access = text_in(reply, @"access_token");
        if (code == 200 && access) {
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

static NSString *url_safe(NSData *data) {
    NSString *text = [data base64EncodedStringWithOptions:0];
    text = [[text stringByReplacingOccurrencesOfString:@"+" withString:@"-"] stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [text stringByReplacingOccurrencesOfString:@"=" withString:@""];
}

static NSString *random_text(size_t len) {
    NSMutableData *data = [NSMutableData dataWithLength:len];
    arc4random_buf(data.mutableBytes, len);
    return url_safe(data);
}

// The claims in the middle of an ID token. It comes over TLS straight from Google, so its
// signature is not checked.
static NSDictionary *identity(NSString *token) {
    NSArray<NSString *> *parts = [token componentsSeparatedByString:@"."];
    if (parts.count < 2) return nil;
    NSString *body = [[parts[1] stringByReplacingOccurrencesOfString:@"-" withString:@"+"] stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while (body.length % 4) body = [body stringByAppendingString:@"="];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:body options:0];
    id claims = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    return [claims isKindOfClass:NSDictionary.class] ? claims : nil;
}

// Listens on a free port of this Mac only.
static int listen_here(uint16_t *port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = { .sin_len = sizeof address, .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    socklen_t len = sizeof address;
    if (fd < 0 || bind(fd, (struct sockaddr *)&address, len) || listen(fd, 4) || getsockname(fd, (struct sockaddr *)&address, &len)) {
        if (fd >= 0) close(fd);
        return -1;
    }
    *port = ntohs(address.sin_port);
    return fd;
}

static BOOL wait_for(int fd, NSDate *until) {
    while (!atomic_load(&is_cancelled) && until.timeIntervalSinceNow > 0) {
        struct pollfd item = { .fd = fd, .events = POLLIN };
        if (poll(&item, 1, POLL_MS) > 0) return YES;
    }
    return NO;
}

static NSString *page(BOOL succeeded) {
    NSString *message = succeeded ? @"You're signed in. You can close this tab and return to Pošćar." : @"Sign-in was cancelled. You can close this tab.";
    return [NSString stringWithFormat:@"<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Pošćar</title></head>"
        "<body style=\"font:16px -apple-system,sans-serif;display:flex;height:90vh;align-items:center;justify-content:center;color:#2a2622;background:#f9f7f4\"><p>%@</p></body></html>", message];
}

// Answers the browser until it comes back with what Google decided. Other requests, such as the
// one for an icon, get a 404. Returns nil when the time is up or it was cancelled.
static NSDictionary<NSString *, NSString *> *receive_redirect(int listener) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:SIGN_IN_WAIT_S];
    while (wait_for(listener, until)) {
        int fd = accept(listener, NULL, NULL);
        if (fd < 0) continue;
        int on = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
        char buffer[16384];
        ssize_t len = wait_for(fd, [NSDate dateWithTimeIntervalSinceNow:5]) ? read(fd, buffer, sizeof buffer) : 0;
        NSString *request = [[NSString alloc] initWithBytes:buffer length:MAX(len, 0) encoding:NSUTF8StringEncoding] ?: @"";
        NSArray<NSString *> *words = [[request componentsSeparatedByString:@"\r\n"].firstObject componentsSeparatedByString:@" "];
        NSMutableDictionary *query = [NSMutableDictionary new];
        if (words.count > 1) {
            for (NSURLQueryItem *item in [NSURLComponents componentsWithString:[@"http://127.0.0.1" stringByAppendingString:words[1]]].queryItems) query[item.name] = item.value ?: @"";
        }
        BOOL is_answer = query[@"state"] != nil;
        NSString *body = is_answer ? page(query[@"code"] != nil) : @"";
        NSData *response = [[NSString stringWithFormat:@"HTTP/1.1 %@\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n%@",
            is_answer ? @"200 OK" : @"404 Not Found", (unsigned long)[body lengthOfBytesUsingEncoding:NSUTF8StringEncoding], body] dataUsingEncoding:NSUTF8StringEncoding];
        (void)!write(fd, response.bytes, response.length);
        close(fd);
        if (is_answer) return query;
    }
    return nil;
}

// Returns the reason for a failure, or nil with the account and its tokens in `result`.
static NSString *sign_in(NSString *hint, NSDictionary **result) {
    if (!poscar_google_is_configured()) return @"Google sign-in is not configured in this build";
    atomic_store(&is_cancelled, false);
    uint16_t port = 0;
    int listener = listen_here(&port);
    if (listener < 0) return @"Could not wait for the browser";

    NSString *verifier = random_text(32), *state = random_text(16);
    NSData *plain = [verifier dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *hash = [NSMutableData dataWithLength:CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(plain.bytes, (CC_LONG)plain.length, hash.mutableBytes);
    NSString *redirect = [NSString stringWithFormat:@"http://127.0.0.1:%u", port];
    NSMutableDictionary *question = [@{
        @"client_id" : client_id(), @"redirect_uri" : redirect, @"response_type" : @"code",
        @"scope" : @"https://mail.google.com/ openid email profile",
        @"code_challenge" : url_safe(hash), @"code_challenge_method" : @"S256", @"state" : state,
        // Asking for consent again brings a refresh token even when Poscar was approved before.
        @"access_type" : @"offline", @"prompt" : @"consent select_account",
    } mutableCopy];
    if (hint.length) question[@"login_hint"] = hint;
    NSURL *url = [NSURL URLWithString:[@"https://accounts.google.com/o/oauth2/v2/auth?" stringByAppendingString:form(question)]];
    dispatch_async(dispatch_get_main_queue(), ^{ [NSWorkspace.sharedWorkspace openURL:url]; });

    NSDictionary *answer = receive_redirect(listener);
    close(listener);
    if (atomic_load(&is_cancelled)) return @"Sign-in was cancelled";
    if (!answer) return @"Google sign-in was not completed";
    if (![answer[@"state"] isEqual:state]) return @"The answer did not match the request";
    if (answer[@"error"]) return [answer[@"error"] isEqual:@"access_denied"] ? @"Access was not granted" : answer[@"error"];
    if (!answer[@"code"]) return @"Google sent no authorization code";

    NSInteger code = 0;
    NSString *failure = nil;
    NSDictionary *reply = ask_for_tokens(@{ @"grant_type" : @"authorization_code", @"code" : answer[@"code"], @"redirect_uri" : redirect, @"code_verifier" : verifier }, &code, &failure);
    NSString *access = text_in(reply, @"access_token"), *refresh = text_in(reply, @"refresh_token");
    if (code != 200 || !access) return failure ?: text_in(reply, @"error_description") ?: @"Google refused the sign-in";
    if (!refresh) return @"Google returned no refresh token; remove Poscar's access in your Google account and try again";
    NSDictionary *who = identity(text_in(reply, @"id_token") ?: @"");
    NSString *email = text_in(who, @"email");
    if (!email) return @"Google did not share the email address";
    *result = @{ @"email" : email, @"name" : text_in(who, @"name") ?: @"", @"refresh" : refresh, @"access" : access };
    return nil;
}

// Returns 1 with the account as JSON in `out`, or 0 with the reason.
int32_t poscar_google_sign_in(const uint8_t *hint, size_t hint_len, uint8_t *out, size_t cap, uint64_t *out_len) {
    @autoreleasepool {
        NSDictionary *result = nil;
        NSString *problem = sign_in([[NSString alloc] initWithBytes:hint length:hint_len encoding:NSUTF8StringEncoding], &result);
        NSData *json = result ? [NSJSONSerialization dataWithJSONObject:result options:0 error:NULL] : nil;
        *out_len = copy_text(json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : problem ?: @"Sign-in failed", out, cap);
        return json != nil;
    }
}

void poscar_google_cancel(void) { atomic_store(&is_cancelled, true); }
