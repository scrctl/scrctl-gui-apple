#pragma once

#include <stdint.h>

#ifdef __OBJC__
#import <Metal/Metal.h>
@class NSBundle;
#endif

typedef struct ScrctlMetalDctLease ScrctlMetalDctLease;

#ifdef __OBJC__
// Compiling the actual Adaptive DCT pipeline verifies more than GPU presence.
uint8_t scrctl_metal_dct_available(NSBundle * _Nonnull resource_bundle);
void * _Nullable scrctl_metal_dct_create(NSBundle * _Nonnull resource_bundle);
// Register a decoder without retaining a source for frame lookup.
uint64_t scrctl_metal_dct_register(NSBundle * _Nonnull resource_bundle);
#endif
void scrctl_metal_dct_release(void * _Nonnull source);
uint64_t scrctl_metal_dct_take_token(void * _Nonnull source);
void scrctl_metal_dct_discard(uint64_t token);

ScrctlMetalDctLease * _Nullable scrctl_metal_dct_acquire(
    void * _Nonnull source, uint64_t sequence
);
#ifdef __OBJC__
// The caller must hold the lease until all commands sampling the texture complete.
id<MTLTexture> _Nonnull scrctl_metal_dct_lease_texture(
    const ScrctlMetalDctLease * _Nonnull lease
);
#endif
void scrctl_metal_dct_lease_release(ScrctlMetalDctLease * _Nonnull lease);
