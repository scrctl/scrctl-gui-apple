#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <os/log.h>
#import <os/lock.h>

#include "ScrctlDctSurfaceAbi.h"
#include "ScrctlMetalDct.h"

_Static_assert(sizeof(ScrctlDctJob) == 136, "Metal Adaptive DCT job layout");

enum {
    ThreadsPerGroup = 64,
    JobsPerGroup = 8,
    // Keep uploads bounded while overlapping CPU entropy decode and GPU work.
    MaxInFlight = 4,
    // Decode can continue while the latest published texture and one older
    // texture are leased by the renderer. At capacity, decode on the CPU.
    SurfaceCount = 3,
    NoSurface = -1,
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
    // Decoder callbacks are serialized. The lock arbitrates publication,
    // lookup, and slot reuse against render-thread lease release.
    os_unfair_lock surfaceLock;
    id<MTLBuffer> surfaces[SurfaceCount];
    id<MTLTexture> textures[SurfaceCount];
    uint32_t leases[SurfaceCount];
    int activeSurface;
    int completedSurface;
    int publishedSurface;
    uint64_t publishedSequence;
    bool tokenTaken;
    id<MTLBuffer> uploadBuffers[MaxInFlight];
    id<MTLCommandBuffer> commands[MaxInFlight];
    NSUInteger nextSlot;
    uint32_t width;
    uint32_t height;
    bool failed;
}
- (instancetype)initWithResourceBundle:(NSBundle *)bundle;
@end

@implementation ScrctlMetalDct
- (id<MTLComputePipelineState>)newDecodePipelineWithLibrary:(id<MTLLibrary>)library {
    id<MTLFunction> function = [library newFunctionWithName:@"decodeAdaptiveDct"];
    id<MTLComputePipelineState> result =
        function ? [device newComputePipelineStateWithFunction:function error:NULL] : nil;
    SCRCTL_RELEASE(function);
    if (result.maxTotalThreadsPerThreadgroup < ThreadsPerGroup) {
        SCRCTL_RELEASE(result);
        return nil;
    }
    return result;
}

- (instancetype)initWithResourceBundle:(NSBundle *)bundle {
    self = [super init];
    if (!self) {
        return nil;
    }
    surfaceLock = OS_UNFAIR_LOCK_INIT;
    activeSurface = NoSurface;
    completedSurface = NoSurface;
    publishedSurface = NoSurface;
    device = MTLCreateSystemDefaultDevice();
    // Xcode can compile the package resource into default.metallib.
    id<MTLLibrary> library = [device newDefaultLibraryWithBundle:bundle error:NULL];
    pipeline = [self newDecodePipelineWithLibrary:library];
    SCRCTL_RELEASE(library);

    if (device && !pipeline) {
        // SwiftPM and some Xcode builds copy the source into the resource bundle.
        NSURL *url = [bundle URLForResource:@"AdaptiveDct" withExtension:@"metal"];
        NSString *shader = url ? [NSString stringWithContentsOfURL:url
                                                         encoding:NSUTF8StringEncoding error:NULL] : nil;
        if (shader) {
            library = [device newLibraryWithSource:shader options:nil error:NULL];
            pipeline = [self newDecodePipelineWithLibrary:library];
            SCRCTL_RELEASE(library);
        }
    }

    queue = [device newCommandQueue];
    if (!queue || !pipeline) {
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
    for (NSUInteger slot = 0; slot < SurfaceCount; slot++) {
        [textures[slot] release];
        [surfaces[slot] release];
    }
    [pipeline release];
    [queue release];
    [device release];
    [super dealloc];
}
#endif
@end

struct ScrctlMetalDctLease {
    void *source;
    int slot;
};

static void *retainSource(ScrctlMetalDct *backend) {
#if __has_feature(objc_arc)
    return (__bridge_retained void *)backend;
#else
    return [backend retain];
#endif
}

void scrctl_metal_dct_release(void *source) {
#if __has_feature(objc_arc)
    CFRelease(source);
#else
    [(ScrctlMetalDct *)source release];
#endif
}

static void disableBackend(ScrctlMetalDct *backend) {
    if (!backend->failed) {
        backend->failed = true;
        os_log_error(OS_LOG_DEFAULT, "Metal Adaptive DCT failed. This session will decode on the CPU.");
    }
}

__attribute__((ns_returns_retained))
static id<MTLTexture> createTextureForSurface(
    ScrctlMetalDct *backend, id<MTLBuffer> surface, uint32_t width, uint32_t height
) {
    MTLPixelFormat format = MTLPixelFormatBGRA8Unorm;
    NSUInteger stride = (NSUInteger)width * 4;
    NSUInteger alignment = [backend->device minimumLinearTextureAlignmentForPixelFormat:format];
    if (!alignment || stride % alignment != 0 || width > 8192 || height > 8192) {
        // Keep tightly packed Core storage. An unaligned frame is still
        // decoded normally and presented through Core's pixel fallback.
        return nil;
    }
    MTLTextureDescriptor *descriptor =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width
                                                          height:height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    descriptor.usage = MTLTextureUsageShaderRead;
    return [surface newTextureWithDescriptor:descriptor offset:0 bytesPerRow:stride];
}

static uint8_t *begin(void *context, uint32_t width, uint32_t height) {
    @autoreleasepool {
        ScrctlMetalDct *backend = (SCRCTL_BRIDGE ScrctlMetalDct *)context;
        backend->completedSurface = NoSurface;
        if (backend->failed || !width || !height || width > backend->device.maxBufferLength / 4 / height) {
            return NULL;
        }

        os_unfair_lock_lock(&backend->surfaceLock);
        int slot = NoSurface;
        for (int candidate = 0; candidate < SurfaceCount; candidate++) {
            if (candidate != backend->publishedSurface && backend->leases[candidate] == 0) {
                slot = candidate;
                break;
            }
        }
        os_unfair_lock_unlock(&backend->surfaceLock);
        if (slot == NoSurface) {
            return NULL;
        }

        NSUInteger bytes = (NSUInteger)width * height * 4;
        if (backend->surfaces[slot].length != bytes) {
            SCRCTL_RELEASE(backend->textures[slot]);
            backend->textures[slot] = nil;
            SCRCTL_RELEASE(backend->surfaces[slot]);
            backend->surfaces[slot] = [backend->device newBufferWithLength:bytes
                                                                 options:MTLResourceStorageModeShared];
        }
        id<MTLBuffer> surface = backend->surfaces[slot];
        if (!surface) {
            disableBackend(backend);
            return NULL;
        }
        id<MTLTexture> texture = backend->textures[slot];
        if (texture.width != width || texture.height != height) {
            SCRCTL_RELEASE(texture);
            backend->textures[slot] = createTextureForSurface(backend, surface, width, height);
        }
        backend->activeSurface = slot;
        backend->width = width;
        backend->height = height;
        return surface.contents;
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
        [encoder setBuffer:backend->surfaces[backend->activeSurface] offset:0 atIndex:1];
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
    ScrctlMetalDct *backend = (SCRCTL_BRIDGE ScrctlMetalDct *)context;
    backend->completedSurface = valid ? backend->activeSurface : NoSurface;
    backend->activeSurface = NoSurface;
}

static void publish(void *context, uint64_t sequence) {
    ScrctlMetalDct *backend = (SCRCTL_BRIDGE ScrctlMetalDct *)context;
    int slot = backend->completedSurface;
    backend->completedSurface = NoSurface;
    os_unfair_lock_lock(&backend->surfaceLock);
    backend->publishedSurface = slot != NoSurface && backend->textures[slot] ? slot : NoSurface;
    backend->publishedSequence = sequence;
    os_unfair_lock_unlock(&backend->surfaceLock);
}

static void destroy(void *context) {
    @autoreleasepool {
        finish(context);
        ScrctlMetalDct *backend = (SCRCTL_BRIDGE ScrctlMetalDct *)context;
        os_unfair_lock_lock(&backend->surfaceLock);
        backend->publishedSurface = NoSurface;
        os_unfair_lock_unlock(&backend->surfaceLock);
        scrctl_metal_dct_release(context);
    }
}

uint8_t scrctl_metal_dct_available(NSBundle *bundle) {
    @autoreleasepool {
        ScrctlMetalDct *backend = [[ScrctlMetalDct alloc] initWithResourceBundle:bundle];
        uint8_t available = backend != nil;
        SCRCTL_RELEASE(backend);
        return available;
    }
}

void *scrctl_metal_dct_create(NSBundle *bundle) {
    @autoreleasepool {
        ScrctlMetalDct *backend = [[ScrctlMetalDct alloc] initWithResourceBundle:bundle];
        if (!backend) {
            return NULL;
        }
        void *context = retainSource(backend);
        SCRCTL_RELEASE(backend);
        return context;
    }
}

uint64_t scrctl_metal_dct_take_token(void *source) {
    ScrctlMetalDct *backend = (SCRCTL_BRIDGE ScrctlMetalDct *)source;
    os_unfair_lock_lock(&backend->surfaceLock);
    bool alreadyTaken = backend->tokenTaken;
    backend->tokenTaken = true;
    os_unfair_lock_unlock(&backend->surfaceLock);
    if (alreadyTaken) {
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
    void *context = retainSource(backend);
    uint64_t token = scrctl_dct_register(context, &callbacks);
    if (!token) {
        destroy(context);
    }
    return token;
}

uint64_t scrctl_metal_dct_register(NSBundle *bundle) {
    void *backend = scrctl_metal_dct_create(bundle);
    if (!backend) {
        return 0;
    }
    uint64_t token = scrctl_metal_dct_take_token(backend);
    scrctl_metal_dct_release(backend);
    return token;
}

void scrctl_metal_dct_discard(uint64_t token) {
    scrctl_dct_discard(token);
}

ScrctlMetalDctLease *scrctl_metal_dct_acquire(void *source, uint64_t sequence) {
    ScrctlMetalDct *backend = (SCRCTL_BRIDGE ScrctlMetalDct *)source;
    os_unfair_lock_lock(&backend->surfaceLock);
    int slot = backend->publishedSurface;
    ScrctlMetalDctLease *lease = NULL;
    if (slot != NoSurface && backend->publishedSequence == sequence) {
        lease = malloc(sizeof(*lease));
        if (lease) {
            backend->leases[slot]++;
            lease->source = retainSource(backend);
            lease->slot = slot;
        }
    }
    os_unfair_lock_unlock(&backend->surfaceLock);
    return lease;
}

id<MTLTexture> scrctl_metal_dct_lease_texture(const ScrctlMetalDctLease *lease) {
    ScrctlMetalDct *backend = (SCRCTL_BRIDGE ScrctlMetalDct *)lease->source;
    return backend->textures[lease->slot];
}

void scrctl_metal_dct_lease_release(ScrctlMetalDctLease *lease) {
    ScrctlMetalDct *backend = (SCRCTL_BRIDGE ScrctlMetalDct *)lease->source;
    os_unfair_lock_lock(&backend->surfaceLock);
    backend->leases[lease->slot]--;
    os_unfair_lock_unlock(&backend->surfaceLock);
    scrctl_metal_dct_release(lease->source);
    free(lease);
}
