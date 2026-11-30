#pragma once

#include <stdint.h>

// Compiling the actual Adaptive DCT pipeline verifies more than GPU presence.
uint8_t scrctl_metal_dct_available(const char *shader_source);
uint64_t scrctl_metal_dct_register(const char *shader_source);
void scrctl_metal_dct_discard(uint64_t token);
