#include "nfss_tiger.h"
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <vector>

static uint64_t f64_bits(double x) {
    uint64_t u = 0;
    std::memcpy(&u, &x, sizeof(u));
    return u;
}

template <typename T>
static void fuzz_int(const uint8_t *payload, size_t bytes, size_t misalign) {
    const size_t n = bytes / sizeof(T);
    const T guard = static_cast<T>(0xA5A55A5AA5A55A5AULL);

    // Exact-end ASan redzone allocation + optional 1-element start misalignment.
    std::unique_ptr<T[]> raw(new T[n + misalign]);
    for (size_t i = 0; i < misalign; ++i) raw[i] = guard;
    if (n > 0) std::memcpy(raw.get() + misalign, payload, n * sizeof(T));

    std::vector<T> expected(n);
    if (n > 0) {
        std::memcpy(expected.data(), payload, n * sizeof(T));
        std::sort(expected.begin(), expected.end());
    }

    nfs_tiger::sort(raw.get() + misalign, raw.get() + misalign + n);

    for (size_t i = 0; i < misalign; ++i) {
        if (raw[i] != guard) __builtin_trap();
    }
    if (n > 0 && std::memcmp(raw.get() + misalign, expected.data(), n * sizeof(T)) != 0) {
        __builtin_trap();
    }
}

static void fuzz_f64(const uint8_t *payload, size_t bytes, size_t misalign) {
    const size_t n = bytes / sizeof(double);
    const uint64_t guard_u = 0x7FF0DEADBEEFCAFEULL;
    double guard = 0.0;
    std::memcpy(&guard, &guard_u, sizeof(guard));

    std::unique_ptr<double[]> raw(new double[n + misalign]);
    for (size_t i = 0; i < misalign; ++i) raw[i] = guard;
    if (n > 0) std::memcpy(raw.get() + misalign, payload, n * sizeof(double));

    std::vector<uint64_t> orig_bits(n);
    size_t nans = 0;
    for (size_t i = 0; i < n; ++i) {
        orig_bits[i] = f64_bits(raw[misalign + i]);
        if (std::isnan(raw[misalign + i])) ++nans;
    }
    std::sort(orig_bits.begin(), orig_bits.end());

    double *out = raw.get() + misalign;
    nfs_tiger::sort(out, out + n);

    for (size_t i = 0; i < misalign; ++i) {
        if (f64_bits(raw[i]) != guard_u) __builtin_trap();
    }
    const size_t valid = n - nans;
    for (size_t i = 0; i < valid; ++i) {
        if (std::isnan(out[i])) __builtin_trap();
        if (i > 0 && out[i] < out[i - 1]) __builtin_trap();
    }
    for (size_t i = valid; i < n; ++i) {
        if (!std::isnan(out[i])) __builtin_trap();
    }
    std::vector<uint64_t> out_bits(n);
    for (size_t i = 0; i < n; ++i) out_bits[i] = f64_bits(out[i]);
    std::sort(out_bits.begin(), out_bits.end());
    if (orig_bits != out_bits) __builtin_trap();
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 2) {
        nfss_tiger_sort_u64(nullptr, 0);
        return 0;
    }
    const uint8_t type_sel = data[0] & 3;
    const size_t misalign = data[1] & 1;
    const uint8_t *payload = data + 2;
    const size_t payload_bytes = size - 2;

    switch (type_sel) {
        case 0: fuzz_int<uint64_t>(payload, payload_bytes, misalign); break;
        case 1: fuzz_int<int64_t>(payload, payload_bytes, misalign); break;
        case 2: fuzz_int<uint32_t>(payload, payload_bytes, misalign); break;
        default: fuzz_f64(payload, payload_bytes, misalign); break;
    }
    return 0;
}
