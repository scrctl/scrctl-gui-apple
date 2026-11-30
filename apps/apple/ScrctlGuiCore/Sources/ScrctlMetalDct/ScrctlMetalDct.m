#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <os/log.h>

#include "ScrctlDctSurfaceAbi.h"
#include "ScrctlMetalDct.h"

_Static_assert(sizeof(ScrctlDctJob) == 136, "Metal Adaptive DCT job layout");

enum {
    ThreadsPerGroup = 64,
    JobsPerGroup = 8,
    // Keep uploads bounded while overlapping CPU entropy decode and GPU work.
    MaxInFlight = 4,
};

// Xcode builds Swift packages with ARC. The standalone Clang package build
// can use manual reference counting.
#if __has_feature(objc_arc)
#define SCRCTL_RELEASE(object) (void)(object)
#define SCRCTL_RETAIN(object) (object)
#define SCRCTL_BRIDGE __bridge
#else
#define SCRCTL_RELEASE(object) [(object) release]
#define SCRCTL_RETAIN(object) [(object) retain]
#define SCRCTL_BRIDGE
#endif

@interface ScrctlMetalDct : NSObject {
@public
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLComputePipelineState> pipeline;
    id<MTLBuffer> surface;
    id<MTLBuffer> uploadBuffers[MaxInFlight];
    id<MTLCommandBuffer> commands[MaxInFlight];
    NSUInteger nextSlot;
    uint32_t width;
    uint32_t height;
    bool failed;
}
- (instancetype)initWithShaderSource:(const char *)source;
@end

@implementation ScrctlMetalDct
- (instancetype)initWithShaderSource:(const char *)source {
    self = [super init];
    if (!self) {
        return nil;
    }
    device = MTLCreateSystemDefaultDevice();
    NSString *shader = [NSString stringWithUTF8String:source];
    id<MTLLibrary> library = [device newLibraryWithSource:shader options:nil error:NULL];
    id<MTLFunction> function = [library newFunctionWithName:@"decodeAdaptiveDct"];
    if (function) {
        pipeline = [device newComputePipelineStateWithFunction:function error:NULL];
    }
    SCRCTL_RELEASE(function);
    SCRCTL_RELEASE(library);
    queue = [device newCommandQueue];
    if (!queue || !pipeline || pipeline.maxTotalThreadsPerThreadgroup < ThreadsPerGroup) {
        SCRCTL_RELEASE(self);
        return nil;
    }
    return self;
}

#if !__has_feature(objc_arc)
- (void)dealloc {
    for (NSUInteger slot = 0; slot < MaxInFlight; slot++) {
        [uploadBuffers[slot] release];
    }
    [surface release];
    [pipeline release];
    [queue release];
    [device release];
    [super dealloc];
}
#endif
@end

static void disableBackend(ScrctlMetalDct *backend) {
    if (!backend->failed) {
        backend->failed = true;
        os_log_error(OS_LOG_DEFAULT, "Metal Adaptive DCT failed. This session will decode on the CPU.");
    }
}

static uint8_t *begin(void *context, uint32_t width, uint32_t height) {
    @autoreleasepool {
        ScrctlMetalDct *backend = (SCRCTL_BRIDGE ScrctlMetalDct *)context;
        if (backend->failed || !width || !height || width > backend->device.maxBufferLength / 4 / height) {
            return NULL;
        }
        NSUInteger bytes = (NSUInteger)width * height * 4;
        if (backend->surface.length != bytes) {
            SCRCTL_RELEASE(backend->surface);
            backend->surface = [backend->device newBufferWithLength:bytes
                                                             options:MTLResourceStorageModeShared];
        }
        if (!backend->surface) {
            disableBackend(backend);
            return NULL;
        }
        backend->width = width;
        backend->height = height;
        return backend->surface.contents;
    }
}

static bool waitForSlot(ScrctlMetalDct *backend, NSUInteger slot) {
    id<MTLCommandBuffer> command = backend->commands[slot];
    if (!command) {
        return true;
    }
    [command waitUntilCompleted];
    bool completed = command.status == MTLCommandBufferStatusCompleted;
    SCRCTL_RELEASE(command);
    backend->commands[slot] = nil;
    if (!completed) {
        disableBackend(backend);
    }
    return completed;
}

static uint8_t submit(void *context, const ScrctlDctJob *jobs, uint32_t count) {
    @autoreleasepool {
        if (!count) {
            return 1;
        }
        ScrctlMetalDct *backend = (SCRCTL_BRIDGE ScrctlMetalDct *)context;
        NSUInteger slot = backend->nextSlot;
        if (!waitForSlot(backend, slot)) {
            return 0;
        }
        NSUInteger bytes = (NSUInteger)count * sizeof(*jobs);
        if (backend->uploadBuffers[slot].length < bytes) {
            SCRCTL_RELEASE(backend->uploadBuffers[slot]);
            backend->uploadBuffers[slot] = [backend->device newBufferWithLength:bytes
                                                                       options:MTLResourceStorageModeShared];
        }
        id<MTLBuffer> upload = backend->uploadBuffers[slot];
        id<MTLCommandBuffer> command = [backend->queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = upload ? [command computeCommandEncoder] : nil;
        if (!encoder) {
            disableBackend(backend);
            return 0;
        }
        memcpy(upload.contents, jobs, bytes);
        const uint32_t size[] = {backend->width, backend->height};
        [encoder setComputePipelineState:backend->pipeline];
        [encoder setBuffer:upload offset:0 atIndex:0];
        [encoder setBuffer:backend->surface offset:0 atIndex:1];
        [encoder setBytes:&count length:sizeof(count) atIndex:2];
        [encoder setBytes:size length:sizeof(size) atIndex:3];
        NSUInteger groupCount = ((NSUInteger)count + JobsPerGroup - 1) / JobsPerGroup;
        [encoder dispatchThreadgroups:MTLSizeMake(groupCount, 1, 1)
                threadsPerThreadgroup:MTLSizeMake(ThreadsPerGroup, 1, 1)];
        [encoder endEncoding];
        backend->commands[slot] = SCRCTL_RETAIN(command);
        backend->nextSlot = (slot + 1) % MaxInFlight;
        [command commit];
        return 1;
    }
}

static uint8_t finish(void *context) {
    @autoreleasepool {
        ScrctlMetalDct *backend = (SCRCTL_BRIDGE ScrctlMetalDct *)context;
        bool completed = true;
        for (NSUInteger slot = 0; slot < MaxInFlight; slot++) {
            completed &= waitForSlot(backend, slot);
        }
        return completed;
    }
}

static void end(void *context, uint8_t valid) {
    // Core copies out of the mapped framebuffer before end. The allocation
    // stays available for future updates, including after software fallback.
    (void)context;
    (void)valid;
}

static void publish(void *context, uint64_t sequence) {
    // Apple keeps the standard Core framebuffer delivery and canvas.
    (void)context;
    (void)sequence;
}

static void destroy(void *context) {
    @autoreleasepool {
        finish(context);
#if __has_feature(objc_arc)
        CFRelease(context);
#else
        [(ScrctlMetalDct *)context release];
#endif
    }
}

uint8_t scrctl_metal_dct_available(const char *source) {
    @autoreleasepool {
        ScrctlMetalDct *backend = [[ScrctlMetalDct alloc] initWithShaderSource:source];
        uint8_t available = backend != nil;
        SCRCTL_RELEASE(backend);
        return available;
    }
}

uint64_t scrctl_metal_dct_register(const char *source) {
    @autoreleasepool {
        ScrctlMetalDct *backend = [[ScrctlMetalDct alloc] initWithShaderSource:source];
        if (!backend) {
            return 0;
        }
        ScrctlDctCallbacks callbacks = {
            .begin = begin,
            .submit = submit,
            .finish = finish,
            .end = end,
            .publish = publish,
            .destroy = destroy,
        };
#if __has_feature(objc_arc)
        void *context = (__bridge_retained void *)backend;
#else
        void *context = backend;
#endif
        uint64_t token = scrctl_dct_register(context, &callbacks);
        if (!token) {
            destroy(context);
        }
        return token;
    }
}

void scrctl_metal_dct_discard(uint64_t token) {
    scrctl_dct_discard(token);
}
