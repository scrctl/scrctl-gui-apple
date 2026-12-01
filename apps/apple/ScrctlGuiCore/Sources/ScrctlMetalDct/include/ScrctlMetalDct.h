#pragma once

#include <stdint.h>

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

typedef struct ScrctlMetalDctLease ScrctlMetalDctLease;

// Compiling the actual Adaptive DCT pipeline verifies more than GPU presence.
uint8_t scrctl_metal_dct_available(const char * _Nonnull shader_source);
void * _Nullable scrctl_metal_dct_create(const char * _Nonnull shader_source);
void scrctl_metal_dct_release(void * _Nonnull source);
uint64_t scrctl_metal_dct_take_token(void * _Nonnull source);
// Register a decoder without retaining a source for frame lookup.
uint64_t scrctl_metal_dct_register(const char * _Nonnull shader_source);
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
