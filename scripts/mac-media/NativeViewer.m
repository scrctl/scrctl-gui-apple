// Development only. Never link ScreenSharing into the shipping application.
#import <Cocoa/Cocoa.h>
#import <arpa/inet.h>
#import <dlfcn.h>

@protocol HPDisplay <NSObject>
- (instancetype)initWithDisplayType:(NSInteger)type;
@end

@protocol HPOptions <NSObject>
+ (instancetype)defaultOptions;
- (void)setDisplayConfiguration:(id<HPDisplay>)configuration;
- (void)setNumVirtualDisplays:(NSInteger)count;
- (void)setVirtualDisplay1HDREnabled:(BOOL)enabled;
- (void)setShouldScaleScreen:(BOOL)enabled;
- (void)setShouldSharePasteboard:(BOOL)enabled;
- (void)setShouldReturnToAddressBox:(BOOL)enabled;
- (void)setSkipAddressPresentation:(BOOL)enabled;
@end

@protocol HPStream <NSObject>
- (int)receivedFirstMediaStreamFrameCount;
@end

@protocol HPView <NSObject>
- (void)setDelegate:(id)delegate;
- (void)connectToURL:(NSString *)url withOptions:(id<HPOptions>)options;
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
@property(nonatomic) NSTimeInterval firstFrameDeadline;
@property(nonatomic) BOOL receivedVideo;
@end

@implementation NativeWindow
- (BOOL)appWantsProModeInterface { return YES; }

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    Class displayClass = NSClassFromString(@"SSDisplayConfiguration");
    if (![displayClass instancesRespondToSelector:@selector(initWithDisplayType:)]) exit(3);
    Class viewClass = NSClassFromString(@"SSSessionView");
    Class<HPOptions> optionsClass = NSClassFromString(@"SSConnectionOptions");
    if (![viewClass isSubclassOfClass:NSView.class] ||
        ![optionsClass respondsToSelector:@selector(defaultOptions)]) exit(3);
    // Fail closed on an OS without the required private surface.
    for (NSString *name in @[@"setDelegate:", @"connectToURL:withOptions:", @"closeSession",
                             @"isConnected", @"isDisconnected", @"isUsingAVCMediaStream",
                             @"isUsingVirtualDisplay", @"session"]) {
        if (![viewClass instancesRespondToSelector:NSSelectorFromString(name)]) exit(3);
    }
    id<HPOptions> options = [optionsClass defaultOptions];
    if (!options) exit(4);
    for (NSString *name in @[@"setDisplayConfiguration:", @"setNumVirtualDisplays:", @"setVirtualDisplay1HDREnabled:",
                             @"setShouldScaleScreen:", @"setShouldSharePasteboard:",
                             @"setShouldReturnToAddressBox:", @"setSkipAddressPresentation:"]) {
        if (![options respondsToSelector:NSSelectorFromString(name)]) exit(3);
    }
    // ScreenSharingUI display type 1 selects a single virtual display.
    id<HPDisplay> display = [(id<HPDisplay>)[displayClass alloc] initWithDisplayType:1];
    if (!display) exit(4);
    [options setDisplayConfiguration:display];
    [options setNumVirtualDisplays:1];
    [options setVirtualDisplay1HDREnabled:NO];
    [options setShouldScaleScreen:YES];
    [options setShouldSharePasteboard:NO];
    // Only the address is known. Leave sign-in and account selection to macOS.
    [options setSkipAddressPresentation:YES];
    [options setShouldReturnToAddressBox:NO];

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
    [self.viewer connectToURL:self.host withOptions:options];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self
                                               selector:@selector(sample:) userInfo:nil repeats:YES];
}
- (void)sample:(NSTimer *)timer {
    if (self.closing) return;
    id<HPStream> session = self.viewer.session;
    int first = [session respondsToSelector:@selector(receivedFirstMediaStreamFrameCount)]
        ? session.receivedFirstMediaStreamFrameCount : -1;
    // Configure can succeed while the system media service refuses playback.
    // Start only after negotiation, never while the user is signing in.
    // A reconnect must not keep the physical display dark indefinitely.
    BOOL media = self.viewer.isUsingAVCMediaStream && self.viewer.isUsingVirtualDisplay;
    if (media && first > 0) self.receivedVideo = YES;
    if (media && self.firstFrameDeadline == 0) {
        self.firstFrameDeadline = NSProcessInfo.processInfo.systemUptime + 12;
    }
    if (!self.receivedVideo && self.firstFrameDeadline > 0 &&
        NSProcessInfo.processInfo.systemUptime >= self.firstFrameDeadline) {
        puts("native video startup timeout");
        [self stop];
        self.window.contentView = nil;
        self.window.title = @"Scrctl Native";
        NSAlert *alert = [NSAlert new];
        BOOL zh = [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
        alert.messageText = zh ? @"未收到高性能视频首帧" : @"No high-performance video received";
        alert.informativeText = zh ? @"已结束直连测试。请返回快速连接，选择通过 SSH 的高性能模式。"
            : @"The direct test has ended. Use High Performance over SSH in Quick Connect.";
        [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
            [self.window close];
        }];
        return;
    }
    NSString *state = [NSString stringWithFormat:@"connected=%d disconnected=%d virtual=%d avc=%d first=%d sheet=%d",
        self.viewer.isConnected, self.viewer.isDisconnected, self.viewer.isUsingVirtualDisplay,
        self.viewer.isUsingAVCMediaStream, first, self.window.attachedSheet != nil];
    if (![self.previous isEqual:state]) {
        puts(state.UTF8String);
        self.previous = state;
        NSString *mode = self.viewer.isConnected ?
            (media && first > 0
             ? @"High Performance" : @"Waiting for Video") : (self.viewer.isDisconnected ? @"Disconnected" : @"Connecting");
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
