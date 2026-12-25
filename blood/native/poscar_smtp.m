// Blocking streams for SMTP. CFStream instead of Network.framework, which cannot turn TLS on in an
// open connection, as port 587 needs. Only the sending thread calls these.
#import <Foundation/Foundation.h>

enum { STREAM_OK = 0, STREAM_FAILED = -1, STREAM_TIMEOUT = -2 };

@interface PoscarStream : NSObject
@property(nonatomic) NSInputStream *input;
@property(nonatomic) NSOutputStream *output;
@end
@implementation PoscarStream
@end

static PoscarStream *unbox_stream(uint64_t handle) { return (__bridge PoscarStream *)(void *)(uintptr_t)handle; }

static void enable_tls(PoscarStream *stream) {
    [stream.input setProperty:NSStreamSocketSecurityLevelNegotiatedSSL forKey:NSStreamSocketSecurityLevelKey];
    [stream.output setProperty:NSStreamSocketSecurityLevelNegotiatedSSL forKey:NSStreamSocketSecurityLevelKey];
}

uint64_t poscar_stream_open(const uint8_t *host, size_t host_len, uint16_t port, int32_t tls) {
    @autoreleasepool {
        NSString *name = [[NSString alloc] initWithBytes:host length:host_len encoding:NSUTF8StringEncoding] ?: @"";
        NSInputStream *input = nil;
        NSOutputStream *output = nil;
        [NSStream getStreamsToHostWithName:name port:port inputStream:&input outputStream:&output];
        PoscarStream *stream = [PoscarStream new];
        stream.input = input;
        stream.output = output;
        if (tls) enable_tls(stream);
        [input open];
        [output open];
        return (uint64_t)(uintptr_t)CFBridgingRetain(stream);
    }
}

void poscar_stream_start_tls(uint64_t handle) { enable_tls(unbox_stream(handle)); }

// Returns how much was read, or a negative status.
int64_t poscar_stream_read(uint64_t handle, uint8_t *out, size_t cap, uint32_t timeout_ms) {
    @autoreleasepool {
        PoscarStream *stream = unbox_stream(handle);
        for (uint32_t waited = 0; waited <= timeout_ms; waited += 5) {
            if (stream.input.streamStatus == NSStreamStatusError) return STREAM_FAILED;
            if (stream.input.hasBytesAvailable) {
                NSInteger count = [stream.input read:out maxLength:cap];
                return count > 0 ? count : STREAM_FAILED;
            }
            if (stream.input.streamStatus == NSStreamStatusAtEnd) return STREAM_FAILED;
            usleep(5000);
        }
        return STREAM_TIMEOUT;
    }
}

int32_t poscar_stream_write(uint64_t handle, const uint8_t *data, size_t len, uint32_t timeout_ms) {
    @autoreleasepool {
        PoscarStream *stream = unbox_stream(handle);
        size_t sent = 0;
        uint32_t waited = 0;
        while (sent < len) {
            if (stream.output.streamStatus == NSStreamStatusError) return STREAM_FAILED;
            if (!stream.output.hasSpaceAvailable) {
                if (waited > timeout_ms) return STREAM_TIMEOUT;
                usleep(5000);
                waited += 5;
                continue;
            }
            NSInteger count = [stream.output write:data + sent maxLength:MIN(len - sent, 65536)];
            if (count <= 0) return STREAM_FAILED;
            sent += (size_t)count;
            // The limit is for a server that takes nothing, not for a big message.
            waited = 0;
        }
        return STREAM_OK;
    }
}

uint64_t poscar_stream_failure(uint64_t handle, uint8_t *out, size_t cap) {
    @autoreleasepool {
        PoscarStream *stream = unbox_stream(handle);
        NSError *error = stream.input.streamError ?: stream.output.streamError;
        NSData *text = [(error.localizedDescription ?: @"the server closed the connection") dataUsingEncoding:NSUTF8StringEncoding];
        size_t len = MIN(cap, text.length);
        memcpy(out, text.bytes, len);
        return len;
    }
}

void poscar_stream_close(uint64_t handle) {
    PoscarStream *stream = CFBridgingRelease((void *)(uintptr_t)handle);
    [stream.input close];
    [stream.output close];
}
