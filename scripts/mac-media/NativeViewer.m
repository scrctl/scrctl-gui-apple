// Development only. Never link ScreenSharing into the shipping application.
#import <Cocoa/Cocoa.h>
#import <arpa/inet.h>
#import <dlfcn.h>

@protocol HPOptions <NSObject>
+ (instancetype)defaultOptions;
- (void)setNumVirtualDisplays:(NSInteger)count;
- (void)setVirtualDisplay1HDREnabled:(BOOL)enabled;
- (void)setShouldScaleScreen:(BOOL)enabled;
- (void)setShouldSharePasteboard:(BOOL)enabled;
- (void)setSkipUserPassDialogIfPossible:(BOOL)enabled;
@end

@protocol HPAddress <NSObject>
+ (instancetype)addressFromString:(NSString *)address;
@end

@protocol HPStream <NSObject>
- (int)receivedFirstMediaStreamFrameCount;
@end

@protocol HPView <NSObject>
- (void)setDelegate:(id)delegate;
- (void)connectToAddress:(id)address withOptions:(id<HPOptions>)options;
- (void)closeSession;
- (BOOL)isConnected;
- (BOOL)isDisconnected;
- (BOOL)isUsingAVCMediaStream;
- (BOOL)isUsingVirtualDisplay;
- (id<HPStream>)session;
@end

@interface NativeWindow : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSView<HPView> *viewer;
@property(nonatomic, copy) NSString *host;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, copy) NSString *previous;
@property(nonatomic) BOOL closing;
@end

@implementation NativeWindow
- (BOOL)appWantsProModeInterface { return YES; }

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    Class viewClass = NSClassFromString(@"SSSessionView");
    Class<HPAddress> addressClass = NSClassFromString(@"SSAddress");
    Class<HPOptions> optionsClass = NSClassFromString(@"SSConnectionOptions");
    if (![viewClass isSubclassOfClass:NSView.class] ||
        ![addressClass respondsToSelector:@selector(addressFromString:)] ||
        ![optionsClass respondsToSelector:@selector(defaultOptions)]) exit(3);
    // Fail closed on an OS without the required private surface.
    for (NSString *name in @[@"setDelegate:", @"connectToAddress:withOptions:", @"closeSession",
                             @"isConnected", @"isDisconnected", @"isUsingAVCMediaStream",
                             @"isUsingVirtualDisplay", @"session"]) {
        if (![viewClass instancesRespondToSelector:NSSelectorFromString(name)]) exit(3);
    }
    id<HPOptions> options = [optionsClass defaultOptions];
    id address = [addressClass addressFromString:self.host];
    if (!address || !options) exit(4);
    for (NSString *name in @[@"setNumVirtualDisplays:", @"setVirtualDisplay1HDREnabled:",
                             @"setShouldScaleScreen:", @"setShouldSharePasteboard:",
                             @"setSkipUserPassDialogIfPossible:"]) {
        if (![options respondsToSelector:NSSelectorFromString(name)]) exit(3);
    }
    [options setNumVirtualDisplays:1];
    [options setVirtualDisplay1HDREnabled:NO];
    [options setShouldScaleScreen:YES];
    [options setShouldSharePasteboard:NO];
    [options setSkipUserPassDialogIfPossible:NO];

    NSRect rect = NSMakeRect(0, 0, 1080, 660);
    self.window = [[NSWindow alloc] initWithContentRect:rect styleMask:
        NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable |
        NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
    self.window.releasedWhenClosed = NO;
    self.window.delegate = self;
    self.window.title = [@"Scrctl Native · " stringByAppendingString:self.host];
    self.viewer = [[viewClass alloc] initWithFrame:rect];
    self.viewer.delegate = self;
    self.window.contentView = self.viewer;
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activate];
    puts("viewer ready");
    [self.viewer connectToAddress:address withOptions:options];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self
                                               selector:@selector(sample:) userInfo:nil repeats:YES];
}
- (void)sample:(NSTimer *)timer {
    id<HPStream> session = self.viewer.session;
    int first = [session respondsToSelector:@selector(receivedFirstMediaStreamFrameCount)]
        ? session.receivedFirstMediaStreamFrameCount : -1;
    NSString *state = [NSString stringWithFormat:@"connected=%d disconnected=%d virtual=%d avc=%d first=%d sheet=%d",
        self.viewer.isConnected, self.viewer.isDisconnected, self.viewer.isUsingVirtualDisplay,
        self.viewer.isUsingAVCMediaStream, first, self.window.attachedSheet != nil];
    if (![self.previous isEqual:state]) {
        puts(state.UTF8String);
        self.previous = state;
        NSString *mode = self.viewer.isConnected ?
            (self.viewer.isUsingAVCMediaStream && self.viewer.isUsingVirtualDisplay && first > 0
             ? @"High Performance" : @"Connected") : (self.viewer.isDisconnected ? @"Disconnected" : @"Connecting");
        self.window.title = [NSString stringWithFormat:@"Scrctl Native · %@ · %@", self.host, mode];
    }
}
- (void)stop {
    if (self.closing) return;
    self.closing = YES;
    [self.timer invalidate];
    [self.viewer closeSession];
    self.viewer.delegate = nil;
}
- (void)windowWillClose:(NSNotification *)notification { [self stop]; }
- (void)applicationWillTerminate:(NSNotification *)notification { [self stop]; }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { return YES; }
@end

int main(int argc, const char **argv) {
    @autoreleasepool {
        struct in_addr address;
        if (argc != 2 || inet_pton(AF_INET, argv[1], &address) != 1) return 1;
        uint32_t ip = ntohl(address.s_addr);
        if (ip >> 24 != 10 && ip >> 20 != 0xac1 && ip >> 16 != 0xc0a8) return 1;
        if (!dlopen("/System/Library/PrivateFrameworks/ScreenSharing.framework/ScreenSharing",
                    RTLD_NOW | RTLD_LOCAL)) return 2;
        setbuf(stdout, NULL);
        NSApplication *app = [NSApplication sharedApplication];
        NativeWindow *controller = [NativeWindow new];
        controller.host = @(argv[1]);
        app.delegate = controller;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        [app run];
    }
    return 0;
}
