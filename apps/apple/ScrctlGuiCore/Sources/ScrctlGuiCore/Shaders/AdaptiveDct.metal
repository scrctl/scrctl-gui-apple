#include <metal_stdlib>
using namespace metal;

struct DctJob {
    uint tile;
    short coeff[66];
};

// Fixed-point one-dimensional inverse transform. Two passes produce the
// same samples as Core's software inverse transform for eligible tiles.
inline void inverseTransform(thread const int *samples, thread int *output, int bias, int shift) {
    int p2 = samples[2];
    int p3 = samples[6];
    int p1 = (p2 + p3) * 2217;
    int t2 = p1 - p3 * 7567;
    int t3 = p1 + p2 * 3135;
    int t0 = (samples[0] + samples[4]) * 4096;
    int t1 = (samples[0] - samples[4]) * 4096;
    int x0 = t0 + t3 + bias;
    int x3 = t0 - t3 + bias;
    int x1 = t1 + t2 + bias;
    int x2 = t1 - t2 + bias;

    t0 = samples[7];
    t1 = samples[5];
    t2 = samples[3];
    t3 = samples[1];
    p3 = t0 + t2;
    int p4 = t1 + t3;
    p1 = t0 + t3;
    p2 = t1 + t2;
    int p5 = (p3 + p4) * 4816;
    t0 *= 1223;
    t1 *= 8410;
    t2 *= 12586;
    t3 *= 6149;
    p1 = p5 - p1 * 3685;
    p2 = p5 - p2 * 10497;
    p3 *= -8034;
    p4 *= -1597;
    t0 += p1 + p3;
    t1 += p2 + p4;
    t2 += p2 + p3;
    t3 += p1 + p4;

    output[0] = (x0 + t3) >> shift;
    output[7] = (x0 - t3) >> shift;
    output[1] = (x1 + t2) >> shift;
    output[6] = (x1 - t2) >> shift;
    output[2] = (x2 + t1) >> shift;
    output[5] = (x2 - t1) >> shift;
    output[3] = (x3 + t0) >> shift;
    output[4] = (x3 - t0) >> shift;
}

kernel void decodeAdaptiveDct(
    device const DctJob *jobs [[buffer(0)]],
    device uchar4 *pixels [[buffer(1)]],
    constant uint &count [[buffer(2)]],
    constant uint2 &size [[buffer(3)]],
    uint gridThread [[thread_position_in_grid]],
    uint groupThread [[thread_position_in_threadgroup]]
) {
    const uint jobIndex = gridThread / 8;
    const uint lane = gridThread % 8;
    threadgroup int intermediate[8 * 64];
    threadgroup int *tileSamples = intermediate + (groupThread / 8) * 64;
    int samples[8], output[8];
    // All lanes reach the barrier in the final, partially filled group.
    device const short *coeff = jobs[min(jobIndex, count - 1)].coeff;
    for (uint i = 0; i < 8; i++) {
        samples[i] = int(coeff[8 * i + lane]);
    }
    inverseTransform(samples, output, 512, 10);
    for (uint i = 0; i < 8; i++) {
        tileSamples[8 * i + lane] = output[i];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (jobIndex >= count) {
        return;
    }
    for (uint i = 0; i < 8; i++) {
        samples[i] = tileSamples[8 * lane + i];
    }
    inverseTransform(samples, output, 65536 + (128 << 17), 17);

    int cb = clamp(128 + ((int(coeff[64]) + 4) >> 3), 0, 255) - 128;
    int cr = clamp(128 + ((int(coeff[65]) + 4) >> 3), 0, 255) - 128;
    int blue = (cb * (7258 << 8) + (1 << 19)) >> 20;
    int green = (cr * (-2925 * 256) + ((cb * (-1410 * 256)) & ~65535) + (1 << 19)) >> 20;
    int red = (cr * (5743 << 8) + (1 << 19)) >> 20;
    uint tile = jobs[jobIndex].tile;
    uint columns = (size.x + 7) / 8;
    uint startX = (tile % columns) * 8;
    uint y = (tile / columns) * 8 + lane;
    for (uint i = 0; i < 8; i++) {
        uint x = startX + i;
        if (x < size.x && y < size.y) {
            int luma = clamp(output[i], 0, 255);
            int3 bgr = clamp(luma + int3(blue, green, red), 0, 255);
            pixels[y * size.x + x] = uchar4(uchar3(bgr), 255);
        }
    }
}
