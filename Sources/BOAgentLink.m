/* BOAgentLink.m - see BOAgentLink.h.
 *
 * Two sockets and one process, all of them local:
 *   the OS dials 0.0.0.0:7717   (the protocol the OS already speaks)
 *   agents dial 127.0.0.1:7719  (the same line protocol)
 *   the app talks to the listener on a unix socket it alone can reach
 *
 * The listener is tools/see_broker.py, shipped inside the bundle. It is spawned
 * with a control-socket path, asked `status` once a second, and ended with
 * `stop`. Nothing here guesses at a state the listener did not report.
 */
#import "BOAgentLink.h"
#import "BOUpdater.h"
#import "BOVM.h"

#import <sys/socket.h>
#import <sys/un.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <string.h>

@implementation BOAgentLink {
    NSTask *_task;
    BOAgentState _state;
    NSString *_agentName;
    NSString *_socketPath;
    NSString *_lastError;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _socketPath = [[BOUpdater supportDirectory] stringByAppendingPathComponent:@"connect.sock"];
        _state = BOAgentStateOff;
    }
    return self;
}

- (BOOL)running { return _task != nil && _task.isRunning; }
- (NSString *)socketPath { return _socketPath; }
- (BOAgentState)state { return _state; }
- (NSString *)agentName { return _agentName; }

- (NSString *)brokerPath {
    NSString *inBundle = [[[NSBundle mainBundle] resourcePath]
                          stringByAppendingPathComponent:@"see/see_broker.py"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:inBundle]) return inBundle;
    return nil;
}

- (BOOL)startWithError:(NSString **)lastError {
    if (self.running) return YES;
    NSString *broker = [self brokerPath];
    if (broker == nil) {
        _lastError = @"This build has no connection listener inside it.";
        if (lastError) *lastError = _lastError;
        return NO;
    }
    NSString *python = @"/usr/bin/python3";
    if (![[NSFileManager defaultManager] fileExistsAtPath:python]) {
        _lastError = @"This Mac has no python3, so the listener cannot start.";
        if (lastError) *lastError = _lastError;
        return NO;
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:[_socketPath stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:NULL];

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:python];
    task.arguments = @[broker, @"--guest-port", @"7717", @"--agent-port", @"7719",
                       @"--control-socket", _socketPath, @"--quiet"];
    NSString *logPath = [BOHostLogPath() stringByDeletingLastPathComponent];
    (void)logPath;
    NSFileHandle *devnull = [NSFileHandle fileHandleForWritingAtPath:@"/dev/null"];
    if (devnull != nil) {
        task.standardOutput = devnull;
        task.standardError = devnull;
    }
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        _lastError = [NSString stringWithFormat:@"The listener did not start: %@",
                      error.localizedDescription ?: @"unknown error"];
        if (lastError) *lastError = _lastError;
        return NO;
    }
    _task = task;
    BOLog(@"agent link: listener started (pid %d) on %@", (int)task.processIdentifier, _socketPath);
    _state = BOAgentStateWaiting;
    return YES;
}

/* One line in, one JSON line out, over a unix socket. No timeouts longer than
 * a status read deserves: a listener that cannot answer in a second is a
 * listener that is going away. */
- (NSDictionary *)controlLine:(NSString *)line {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    struct timeval tv = { .tv_sec = 1, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, _socketPath.fileSystemRepresentation, sizeof(addr.sun_path) - 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return nil;
    }
    NSData *out = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    if (write(fd, out.bytes, out.length) != (ssize_t)out.length) { close(fd); return nil; }

    NSMutableData *buffer = [NSMutableData data];
    char chunk[512];
    while (buffer.length < 8192) {
        ssize_t n = read(fd, chunk, sizeof(chunk));
        if (n <= 0) break;
        [buffer appendBytes:chunk length:(NSUInteger)n];
        if (memchr(chunk, '\n', (size_t)n) != NULL) break;
    }
    close(fd);
    if (buffer.length == 0) return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:buffer options:0 error:NULL];
    return [parsed isKindOfClass:[NSDictionary class]] ? (NSDictionary *)parsed : nil;
}

- (void)poll {
    if (!self.running) {
        _state = BOAgentStateOff;
        _agentName = nil;
        return;
    }
    NSDictionary *status = [self controlLine:@"status"];
    if (status == nil) {
        /* The process is there but will not answer: it is on its way out, or it
         * died between the check and the read. Say not attached, not "off". */
        _state = BOAgentStateOff;
        _agentName = nil;
        return;
    }
    NSString *s = status[@"state"];
    _agentName = nil;
    if ([s isEqualToString:@"attached"]) {
        _state = BOAgentStateAttached;
        NSDictionary *agent = status[@"agent"];
        if ([agent isKindOfClass:[NSDictionary class]]) {
            NSString *name = agent[@"name"];
            if ([name isKindOfClass:[NSString class]] && name.length > 0) _agentName = name;
        }
        /* AN AGENT ON NOTHING. The listener reports an agent before it reports a
         * guest, so "attached" with no guest at all means no OS has ever dialled:
         * the person must not be told an agent is driving an OS that is not
         * there. A guest entry that says the link is down is the same fact one
         * step later - the OS was there and has gone. Both are read from the
         * listener's answer, never inferred here. */
        /* AN AGENT ON NOTHING. The listener reports the guest link as it measures
         * it on this call: guest_ever says whether an OS has ever dialled, and
         * guest.link says whether that link is up or down right now. An agent
         * with no OS ever is one fact and an agent whose OS has gone is another,
         * so the person is told which. Nothing here is inferred: a listener too
         * old to send the fields leaves the state at attached, which is what it
         * used to say. What the field cannot see is a peer that vanished without
         * closing, so neither sentence claims more than a closed link. */
        NSDictionary *guest = status[@"guest"];
        NSString *link = ([guest isKindOfClass:[NSDictionary class]] &&
                          [guest[@"link"] isKindOfClass:[NSString class]]) ? guest[@"link"] : nil;
        id ever = status[@"guest_ever"];
        if ([ever respondsToSelector:@selector(boolValue)]) {
            if (![ever boolValue]) {
                /* Nothing has ever dialled. With an agent on, that is an OS that has
                 * never run; without one it is still waiting for it. */
                if (_state == BOAgentStateAttached) _state = BOAgentStateAttachedWithoutOS;
            } else if ([link isEqualToString:@"down"]) {
                /* It dialled, and the link it had is gone. True whether or not an agent
                 * is on, so the waiting sentence keeps exactly one meaning: no OS has
                 * ever dialled. */
                _state = BOAgentStateOSGone;
            }
        } else if (_state == BOAgentStateAttached &&
                   ![guest isKindOfClass:[NSDictionary class]]) {
            _state = BOAgentStateAttachedWithoutOS;   /* an older listener, and no guest entry */
        }
    } else if ([s isEqualToString:@"ready"]) {
        _state = BOAgentStateReady;
    } else if ([s isEqualToString:@"dialling"]) {
        _state = BOAgentStateDialling;
    } else {
        _state = BOAgentStateWaiting;
    }
}

- (void)endConnection {
    if (self.running) [self controlLine:@"stop"];
    /* The listener closes both sockets and exits on `stop`. Give it a moment,
     * then make sure: a process left behind would hold port 7717 and the next
     * start would fail on a bind. */
    for (int i = 0; i < 20 && self.running; i++) usleep(50000);
    if (self.running) [_task terminate];
    _task = nil;
    _state = BOAgentStateOff;
    _agentName = nil;
    BOLog(@"agent link: connection ended; the OS keeps dialling and will be refused");
}

- (NSString *)stateSentence {
    switch (_state) {
        case BOAgentStateAttached:
            return [NSString stringWithFormat:@"%@ is attached.", _agentName ?: @"An agent"];
        case BOAgentStateAttachedWithoutOS:
            /* An agent is on the listener and no OS has dialled. Both halves are
             * true and the person needs both: the agent is not the thing that
             * is missing. */
            return [NSString stringWithFormat:@"%@ is attached, but the OS is not running.",
                    _agentName ?: @"An agent"];
        case BOAgentStateOSGone:
            /* Not "off": nothing was turned off here. The OS stopped, and that is
             * a different fact from a listener that ended while the OS dialled on. */
            return @"Not attached. The OS has stopped.";
        case BOAgentStateReady:
            return @"Ready for an agent. Nothing is attached.";
        case BOAgentStateDialling:
            return @"Connecting to the OS…";
        case BOAgentStateWaiting:
            return @"Waiting for the OS to connect.";
        case BOAgentStateOff:
        default:
            /* Never "off" and never "disconnected": the OS is still running and
             * still trying. What ended is the Mac listening. */
            return @"Not attached. The OS keeps trying; nothing is listening.";
    }
}

@end
