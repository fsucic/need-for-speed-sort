#include "nfss_tiger.h"
#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <limits>
#include <memory>
#include <random>
#include <vector>

static uint64_t f64_bits(double x) {
    uint64_t u = 0;
    std::memcpy(&u, &x, sizeof(u));
    return u;
}

template <typename T>
static void check_exact_redzone_int(const std::vector<T> &src, size_t misalign, const char *label) {
    const size_t n = src.size();
    std::vector<T> expected = src;
    std::sort(expected.begin(), expected.end());

    // Exact-size heap allocation: ASan poisons the byte immediately after `raw[misalign + n - 1]`.
    // When `misalign == 1`, the slice start is ALSO misaligned by sizeof(T) while the end sits flush
    // against ASan's right redzone, catching any 1-byte SIMD overread or overwrite.
    const T guard = static_cast<T>(0xA5A55A5AA5A55A5AULL);
    std::unique_ptr<T[]> raw(new T[n + misalign]);
    for (size_t i = 0; i < misalign; ++i) raw[i] = guard;
    if (n > 0) std::memcpy(raw.get() + misalign, src.data(), n * sizeof(T));

    nfs_tiger::sort(raw.get() + misalign, raw.get() + misalign + n);

    for (size_t i = 0; i < misalign; ++i) {
        if (raw[i] != guard) {
            std::fprintf(stderr, "FAIL %s: pre-buffer guard clobbered (n=%zu)\n", label, n);
            std::abort();
        }
    }
    if (n > 0 && std::memcmp(raw.get() + misalign, expected.data(), n * sizeof(T)) != 0) {
        std::fprintf(stderr, "FAIL %s (n=%zu, misalign=%zu)\n", label, n, misalign);
        std::abort();
    }
}

static void check_exact_redzone_f64(const std::vector<double> &src, size_t misalign, const char *label) {
    const size_t n = src.size();
    std::vector<uint64_t> orig_bits(n);
    size_t nan_count = 0;
    for (size_t i = 0; i < n; ++i) {
        orig_bits[i] = f64_bits(src[i]);
        if (std::isnan(src[i])) ++nan_count;
    }
    std::sort(orig_bits.begin(), orig_bits.end());

    const uint64_t guard_u = 0x7FF0DEADBEEFCAFEULL;
    double guard = 0.0;
    std::memcpy(&guard, &guard_u, sizeof(guard));

    std::unique_ptr<double[]> raw(new double[n + misalign]);
    for (size_t i = 0; i < misalign; ++i) raw[i] = guard;
    if (n > 0) std::memcpy(raw.get() + misalign, src.data(), n * sizeof(double));

    double *out = raw.get() + misalign;
    nfs_tiger::sort(out, out + n);

    for (size_t i = 0; i < misalign; ++i) {
        if (f64_bits(raw[i]) != guard_u) {
            std::fprintf(stderr, "FAIL %s: pre-buffer guard clobbered (n=%zu)\n", label, n);
            std::abort();
        }
    }
    const size_t valid = n - nan_count;
    for (size_t i = 0; i < valid; ++i) {
        if (std::isnan(out[i])) {
            std::fprintf(stderr, "FAIL %s: NaN in prefix at %zu (n=%zu)\n", label, i, n);
            std::abort();
        }
        if (i > 0 && out[i] < out[i - 1]) {
            std::fprintf(stderr, "FAIL %s: unsorted at %zu (n=%zu)\n", label, i, n);
            std::abort();
        }
    }
    for (size_t i = valid; i < n; ++i) {
        if (!std::isnan(out[i])) {
            std::fprintf(stderr, "FAIL %s: non-NaN in NaN tail at %zu (n=%zu)\n", label, i, n);
            std::abort();
        }
    }
    std::vector<uint64_t> out_bits(n);
    for (size_t i = 0; i < n; ++i) out_bits[i] = f64_bits(out[i]);
    std::sort(out_bits.begin(), out_bits.end());
    if (orig_bits != out_bits) {
        std::fprintf(stderr, "FAIL %s: bit-pattern multiset mismatch (n=%zu)\n", label, n);
        std::abort();
    }
}

int main() {
    nfss_tiger_init_thread();

    // Mixed-type C ABI transitions + empty/null len=0/1
    nfss_tiger_sort_u64(nullptr, 0);
    nfss_tiger_sort_i64(nullptr, 0);
    nfss_tiger_sort_u32(nullptr, 0);
    nfss_tiger_sort_f64(nullptr, 0);

    std::mt19937_64 rng(0xC0FFEE123456789ULL);

    // Exhaustive small-size exact-end ASan redzone sweep (0..135: covers sort2..16, sort32/64/128,
    // AVX-512 vpcompress overlapping tail `data[n - V ..]`, and misaligned starts!)
    for (size_t n = 0; n <= 135; ++n) {
        const size_t mis = n & 1;
        {
            std::vector<uint32_t> v(n);
            for (auto &x : v) x = static_cast<uint32_t>(rng());
            check_exact_redzone_int(v, mis, "u32_small_redzone");
        }
        {
            std::vector<uint64_t> v(n);
            for (auto &x : v) x = rng();
            check_exact_redzone_int(v, mis, "u64_small_redzone");
        }
        {
            std::vector<int64_t> v(n);
            for (auto &x : v) x = static_cast<int64_t>(rng());
            check_exact_redzone_int(v, mis, "i64_small_redzone");
        }
        {
            std::vector<double> v(n);
            for (size_t i = 0; i < n; ++i) {
                const uint64_t r = rng();
                if ((r & 15) == 0) v[i] = -0.0;
                else if ((r & 15) == 1) v[i] = 0.0;
                else if ((r & 31) == 2) v[i] = std::numeric_limits<double>::quiet_NaN();
                else v[i] = static_cast<double>(static_cast<int64_t>(r)) * 1e-12;
            }
            check_exact_redzone_f64(v, mis, "f64_small_redzone");
        }
    }

    // Critical leaf, SIMD, L2, and >256K DRAM-peel boundaries with exact-end misaligned ASan redzones
    const size_t big_lens[] = {
        255, 256, 257, 511, 512, 513, 1023, 1024, 1025,
        4095, 4096, 4097, 16383, 16384, 16385, 32767, 32768, 32769,
        65534, 65535, 65536, 65537, 131071, 131072, 131073, 300001, 524289,
    };
    for (size_t n : big_lens) {
        std::vector<uint32_t> v32(n);
        for (auto &x : v32) x = static_cast<uint32_t>(rng());
        check_exact_redzone_int(v32, 1, "u32_boundary_redzone");

        std::vector<uint64_t> v64(n);
        for (auto &x : v64) x = rng();
        check_exact_redzone_int(v64, 1, "u64_boundary_redzone");
    }

    // i64 extrema including INT64_MIN / INT64_MAX + Zipfian heavy-hitter at 300,001 (> 256K DRAM peel)
    {
        std::vector<int64_t> v(300001);
        for (size_t i = 0; i < v.size(); ++i) {
            if (i % 3 == 0) v[i] = -7777777;
            else if (i % 997 == 0) v[i] = std::numeric_limits<int64_t>::min();
            else if (i % 991 == 0) v[i] = std::numeric_limits<int64_t>::max();
            else v[i] = static_cast<int64_t>(rng());
        }
        check_exact_redzone_int(v, 1, "i64_extrema_zipf_300k");
    }

    // f64 high-cardinality kitchen sink (wide normal + dense -0.0/+0.0 + subnormals + +/-inf + NaN payloads)
    {
        std::normal_distribution<double> nd(0.0, 1e6);
        std::vector<double> v(300001);
        for (size_t i = 0; i < v.size(); ++i) {
            if (i % 53 == 0) v[i] = -0.0;
            else if (i % 59 == 0) v[i] = 0.0;
            else if (i % 1009 == 0) v[i] = std::numeric_limits<double>::quiet_NaN();
            else if (i % 1013 == 0) v[i] = -std::numeric_limits<double>::quiet_NaN();
            else if (i % 1031 == 0) v[i] = -std::numeric_limits<double>::infinity();
            else if (i % 1033 == 0) v[i] = std::numeric_limits<double>::infinity();
            else if (i % 1039 == 0) v[i] = std::numeric_limits<double>::denorm_min();
            else if (i % 1049 == 0) v[i] = -std::numeric_limits<double>::denorm_min();
            else v[i] = nd(rng);
        }
        check_exact_redzone_f64(v, 1, "f64_ieee754_kitchen_sink_300k");
    }

    // Switch back to u32 at the end
    {
        std::vector<uint32_t> v(50001);
        for (auto &x : v) x = static_cast<uint32_t>(rng() % 10000);
        check_exact_redzone_int(v, 1, "u32_dup10000_switch_back");
    }

    std::printf("PASS: Clang ASan+UBSan exact-redzone C++ ABI suite (0..135 exhaustive + 27 boundaries up to 524K + misaligned)\n");
    return 0;
}
