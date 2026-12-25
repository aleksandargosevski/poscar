// TCP/TLS connections over Network.framework, and the queues that wake Blood threads.
//
// Nothing here blocks. Each connection and queue has a pipe that is readable while there is
// something to take, so one Blood thread can wait for its server and its orders together.
#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <fcntl.h>
#import <pthread.h>
#import <unistd.h>

enum { NET_CONNECTING = 0, NET_READY = 1, NET_FAILED = -1, NET_CLOSED = -2 };

static void open_pipe(int fds[2]) {
    if (pipe(fds) != 0) {
        fds[0] = fds[1] = -1;
        return;
    }
    for (int i = 0; i < 2; i++) {
        fcntl(fds[i], F_SETFL, O_NONBLOCK);
        fcntl(fds[i], F_SETFD, FD_CLOEXEC);
    }
}

// A full pipe is already readable, so a write that does not fit changes nothing.
static void poke(int fd) {
    char byte = 1;
    (void)!write(fd, &byte, 1);
}

static void drain(int fd) {
    char bytes[64];
    while (read(fd, bytes, sizeof bytes) > 0) {}
}

@interface PoscarConnection : NSObject {
@public
    int fds[2];
}
@property(nonatomic) nw_connection_t connection;
@property(nonatomic) NSMutableData *received;
@property(nonatomic) int32_t state;
@property(nonatomic) NSString *failure;
@end

@implementation PoscarConnection

- (void)settle:(int32_t)state error:(nw_error_t)error {
    @synchronized(self) {
        if (self.state < 0) return;
        self.state = state;
        if (error) {
            NSError *cause = CFBridgingRelease(nw_error_copy_cf_error(error));
            self.failure = cause.localizedDescription;
        }
    }
    poke(fds[1]);
}

- (void)receive {
    nw_connection_receive(self.connection, 1, 1 << 20, ^(dispatch_data_t content, nw_content_context_t context, bool complete, nw_error_t error) {
        if (content) {
            @synchronized(self) {
                [self.received appendData:(NSData *)content];
            }
            poke(self->fds[1]);
        }
        if (error) {
            [self settle:NET_FAILED error:error];
        } else if (complete && !content) {
            [self settle:NET_CLOSED error:nil];
        } else {
            [self receive];
        }
    });
}

- (void)dealloc {
    close(fds[0]);
    close(fds[1]);
}

@end

static PoscarConnection *unbox(uint64_t handle) { return (__bridge PoscarConnection *)(void *)(uintptr_t)handle; }

// Starts connecting; `poscar_net_state` tells how it went.
uint64_t poscar_net_open(const uint8_t *host, size_t host_len, uint16_t port, int32_t tls) {
    @autoreleasepool {
        NSString *name = [[NSString alloc] initWithBytes:host length:host_len encoding:NSUTF8StringEncoding] ?: @"";
        nw_parameters_t parameters = nw_parameters_create_secure_tcp(
            tls ? NW_PARAMETERS_DEFAULT_CONFIGURATION : NW_PARAMETERS_DISABLE_PROTOCOL,
            ^(nw_protocol_options_t options) {
                nw_tcp_options_set_no_delay(options, true);
                nw_tcp_options_set_enable_keepalive(options, true);
                nw_tcp_options_set_keepalive_idle_time(options, 60);
                nw_tcp_options_set_connection_timeout(options, 20);
            });
        nw_endpoint_t endpoint = nw_endpoint_create_host(name.UTF8String, [NSString stringWithFormat:@"%u", port].UTF8String);
        PoscarConnection *box = [PoscarConnection new];
        open_pipe(box->fds);
        box.received = [NSMutableData new];
        box.connection = nw_connection_create(endpoint, parameters);
        nw_connection_set_queue(box.connection, dispatch_queue_create("poscar.connection", DISPATCH_QUEUE_SERIAL));
        nw_connection_set_state_changed_handler(box.connection, ^(nw_connection_state_t state, nw_error_t error) {
            if (state == nw_connection_state_ready) {
                [box settle:NET_READY error:nil];
                [box receive];
            } else if (state == nw_connection_state_failed || state == nw_connection_state_waiting) {
                [box settle:NET_FAILED error:error];
            } else if (state == nw_connection_state_cancelled) {
                [box settle:NET_CLOSED error:nil];
                // The handler keeps the box alive until here.
                nw_connection_set_state_changed_handler(box.connection, nil);
            }
        });
        nw_connection_start(box.connection);
        return (uint64_t)(uintptr_t)CFBridgingRetain(box);
    }
}

int32_t poscar_net_fd(uint64_t handle) { return unbox(handle)->fds[0]; }

int32_t poscar_net_state(uint64_t handle) {
    PoscarConnection *box = unbox(handle);
    @synchronized(box) { return box.state; }
}

uint64_t poscar_net_failure(uint64_t handle, uint8_t *out, size_t cap) {
    @autoreleasepool {
        PoscarConnection *box = unbox(handle);
        NSData *text;
        @synchronized(box) { text = [box.failure ?: @"the server closed the connection" dataUsingEncoding:NSUTF8StringEncoding]; }
        size_t len = MIN(cap, text.length);
        memcpy(out, text.bytes, len);
        return len;
    }
}

void poscar_net_send(uint64_t handle, const uint8_t *data, size_t len) {
    @autoreleasepool {
        PoscarConnection *box = unbox(handle);
        dispatch_data_t content = dispatch_data_create(data, len, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        nw_connection_send(box.connection, content, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, false, ^(nw_error_t error) {
            if (error) [box settle:NET_FAILED error:error];
        });
    }
}

// How much `poscar_net_take` would return now.
uint64_t poscar_net_available(uint64_t handle) {
    PoscarConnection *box = unbox(handle);
    // Cleared first: data that lands in between pokes the pipe again.
    drain(box->fds[0]);
    @synchronized(box) { return box.received.length; }
}

uint64_t poscar_net_take(uint64_t handle, uint8_t *out, size_t cap) {
    PoscarConnection *box = unbox(handle);
    @synchronized(box) {
        size_t len = MIN(cap, box.received.length);
        memcpy(out, box.received.bytes, len);
        if (len == box.received.length) box.received = [NSMutableData new];
        else [box.received replaceBytesInRange:NSMakeRange(0, len) withBytes:NULL length:0];
        return len;
    }
}

void poscar_net_close(uint64_t handle) {
    PoscarConnection *box = CFBridgingRelease((void *)(uintptr_t)handle);
    nw_connection_cancel(box.connection);
}

// Queues of plain numbers between Blood threads.

enum { QUEUE_COUNT = 64 };

static struct {
    pthread_mutex_t lock;
    int fds[2];
    int64_t *items;
    size_t count, capacity;
} queues[QUEUE_COUNT];

// Must run before other threads use the queues. Returns 0 when there are no descriptors left.
int32_t poscar_queues_start(void) {
    for (int i = 0; i < QUEUE_COUNT; i++) {
        pthread_mutex_init(&queues[i].lock, NULL);
        open_pipe(queues[i].fds);
        if (queues[i].fds[0] < 0) return 0;
    }
    return 1;
}

int32_t poscar_queue_fd(uint32_t queue) { return queues[queue % QUEUE_COUNT].fds[0]; }

// An item that is already waiting is not added twice.
void poscar_queue_push(uint32_t queue, int64_t item) {
    typeof(&queues[0]) q = &queues[queue % QUEUE_COUNT];
    pthread_mutex_lock(&q->lock);
    bool waiting = false;
    for (size_t i = 0; i < q->count; i++) waiting = waiting || q->items[i] == item;
    if (!waiting) {
        if (q->count == q->capacity) {
            q->capacity = q->capacity ? q->capacity * 2 : 16;
            q->items = realloc(q->items, q->capacity * sizeof *q->items);
            if (!q->items) abort();
        }
        q->items[q->count++] = item;
    }
    pthread_mutex_unlock(&q->lock);
    poke(q->fds[1]);
}

int32_t poscar_queue_pop(uint32_t queue, int64_t *item) {
    typeof(&queues[0]) q = &queues[queue % QUEUE_COUNT];
    pthread_mutex_lock(&q->lock);
    bool found = q->count > 0;
    if (found) {
        *item = q->items[0];
        memmove(q->items, q->items + 1, --q->count * sizeof *q->items);
    }
    if (q->count == 0) drain(q->fds[0]);
    pthread_mutex_unlock(&q->lock);
    return found;
}
