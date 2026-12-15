// Development-only macOS interoperability tool. Never link into an app target.
// stdout in --pipe mode is binary: two length-prefixed offers, then (after
// the two answers on stdin) the video SSRC, payload type and local SSRC. Network order.
#import <Foundation/Foundation.h>
#import <arpa/inet.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <signal.h>
#import <unistd.h>

@interface AVCNegotiation: NSObject
- (id)initWithMode:(NSInteger)mode options:(NSDictionary *)options error:(NSError **)error;
- (id)initWithOffer:(NSData *)offer options:(NSDictionary *)options error:(NSError **)error;
- (id)generateMediaStreamConfigurationWithError:(NSError **)error;
- (NSData *)offer;
- (NSData *)answer;
- (BOOL)setAnswer:(NSData *)answer withError:(NSError **)error;
@end

static NSString *option(void *av, const char *name) {
    NSString *__unsafe_unretained *key = (NSString *__unsafe_unretained *)dlsym(av, name);
    return key ? *key : nil;
}

static BOOL writeBlob(NSData *blob) {
    if (!blob.length || blob.length > UINT16_MAX) return NO;
    uint16_t size = htons((uint16_t)blob.length);
    return fwrite(&size, sizeof(size), 1, stdout) == 1 &&
           fwrite(blob.bytes, blob.length, 1, stdout) == 1;
}

static NSData *readBlob(void) {
    uint16_t size;
    if (fread(&size, sizeof(size), 1, stdin) != 1 || !size) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:ntohs(size)];
    return fread(data.mutableBytes, data.length, 1, stdin) == 1 ? data : nil;
}

static int negotiate(BOOL local, BOOL tiled) {
    void *av = dlopen("/System/Library/PrivateFrameworks/AVConference.framework/AVConference",
                      RTLD_LOCAL | RTLD_NOW);
    if (!av) return 2;
    Class cls = NSClassFromString(@"AVCMediaStreamNegotiator");
    NSString *network = option(av, "AVCMediaStreamNegotiatorAccessNetworkType");
    NSString *transport = option(av, "AVCMediaStreamNegotiatorTransportProtocolType");
    NSString *hdr = option(av, "AVCMediaStreamNegotiatorHDRMode");
    if (!network || !transport || !hdr || !cls) return 2;
    for (NSString *selector in @[@"initWithMode:options:error:", @"offer",
                                 @"initWithOffer:options:error:", @"answer",
                                 @"setAnswer:withError:", @"generateMediaStreamConfigurationWithError:"]) {
        if (![cls instancesRespondToSelector:NSSelectorFromString(selector)]) return 2;
    }

    NSArray *options = @[@{network:@1, transport:@1}, @{network:@1, transport:@1, hdr:@0}];
    AVCNegotiation *clients[2] = {nil, nil};
    NSData *offers[2] = {nil, nil};
    for (int i = 0; i < 2; i++) {
        NSError *error = nil;
        clients[i] = [[cls alloc] initWithMode:(i ? (tiled ? 7 : 5) : 8) options:options[i] error:&error];
        offers[i] = clients[i].offer;
        if (![offers[i] isKindOfClass:NSData.class] || !offers[i].length) return 3;
        if (!local && !writeBlob(offers[i])) return 4;
    }
    if (!local && fflush(stdout)) return 4;
    for (int i = 0; i < 2; i++) {
        NSError *error = nil;
        AVCNegotiation *peer = local ? [[cls alloc] initWithOffer:offers[i] options:options[i] error:&error] : nil;
        NSData *answer = local ? peer.answer : readBlob();
        if (![answer isKindOfClass:NSData.class] || !answer.length ||
            ![clients[i] setAnswer:answer withError:&error]) return 5;
        id config = [clients[i] generateMediaStreamConfigurationWithError:&error];
        NSNumber *pt = [config valueForKey:@"rxPayloadType"];
        NSNumber *ssrc = [config valueForKey:@"remoteSSRC"];
        if (!config || !pt || pt.unsignedIntegerValue > 127 || !ssrc.unsignedIntValue) return 6;
        fprintf(stderr, "%s %s offer=%lu answer=%lu accepted pt=%u ssrc=present suites=%d/%d\n",
                local ? "offline" : "peer", i ? "video" : "audio",
                (unsigned long)offers[i].length, (unsigned long)answer.length,
                pt.unsignedIntValue, [[config valueForKey:@"SRTPCipherSuite"] intValue],
                [[config valueForKey:@"SRTCPCipherSuite"] intValue]);
        if (i) {
            id video = [config valueForKey:@"video"];
            NSNumber *tiles = [video valueForKey:@"tilesPerFrame"];
            fprintf(stderr, "video tiles=%lu fps=%ld\n", tiles.unsignedLongValue,
                    (long)[[video valueForKey:@"framerate"] integerValue]);
            if (tiles.unsignedIntegerValue != (tiled ? 4 : 1)) return 8;
        }
        if (!local && i) {
            uint32_t sender = htonl([[config valueForKey:@"localSSRC"] unsignedIntValue]);
            if (!sender) return 6;
            uint32_t source = htonl(ssrc.unsignedIntValue);
            if (fwrite(&source, sizeof(source), 1, stdout) != 1 ||
                fputc(pt.intValue | (tiled ? 128 : 0), stdout) == EOF ||
                fwrite(&sender, sizeof(sender), 1, stdout) != 1 || fflush(stdout)) return 4;
        }
    }
    return 0;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2 || (strcmp(argv[1], "--self-test") && strcmp(argv[1], "--pipe") && strcmp(argv[1], "--tiles"))) return 1;
        signal(SIGPIPE, SIG_IGN);
        alarm(45);
        @try {
            return negotiate(!strcmp(argv[1], "--self-test"), !strcmp(argv[1], "--tiles"));
        } @catch (NSException *exception) {
            fprintf(stderr, "incompatible AVConference API\n");
            return 7;
        }
    }
}
