#include "nfss_tiger.h"
#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <limits>
#include <random>
#include <vector>

template <typename T>
static void check_int_case(std::vector<T> data, const char *label) {
    std::vector<T> expected = data;
    std::sort(expected.begin(), expected.end());
    nfs_tiger::sort(data.begin(), data.end());
    if (data != expected) {
        std::fprintf(stderr, "FAIL %s (n=%zu)\n", label, data.size());
        std::abort();
    }
}

static uint64_t f64_bits(double x) {
    uint64_t u = 0;
    std::memcpy(&u, &x, sizeof(u));
    return u;
}

static void check_f64_case(std::vector<double> data, const char *label) {
    std::vector<uint64_t> orig_bits(data.size());
    size_t nan_count = 0;
    for (size_t i = 0; i < data.size(); ++i) {
        orig_bits[i] = f64_bits(data[i]);
        if (std::isnan(data[i])) ++nan_count;
    }
    std::sort(orig_bits.begin(), orig_bits.end());

    nfs_tiger::sort(data.begin(), data.end());

    const size_t valid = data.size() - nan_count;
    for (size_t i = 0; i < valid; ++i) {
        if (std::isnan(data[i])) {
            std::fprintf(stderr, "FAIL %s: NaN in prefix at %zu\n", label, i);
            std::abort();
        }
        if (i > 0 && data[i] < data[i - 1]) {
            std::fprintf(stderr, "FAIL %s: unsorted at %zu\n", label, i);
            std::abort();
        }
    }
    for (size_t i = valid; i < data.size(); ++i) {
        if (!std::isnan(data[i])) {
            std::fprintf(stderr, "FAIL %s: non-NaN in NaN tail at %zu\n", label, i);
            std::abort();
        }
    }

    std::vector<uint64_t> out_bits(data.size());
    for (size_t i = 0; i < data.size(); ++i) out_bits[i] = f64_bits(data[i]);
    std::sort(out_bits.begin(), out_bits.end());
    if (orig_bits != out_bits) {
        std::fprintf(stderr, "FAIL %s: bit-pattern multiset mismatch!\n", label);
        std::abort();
    }
}

int main() {
    nfss_tiger_init_thread();

    // Mixed-type C ABI transitions (u32 <-> u64 <-> i64 <-> f64) + empty/singleton/null-len0
    nfss_tiger_sort_u64(nullptr, 0);
    nfss_tiger_sort_i64(nullptr, 0);
    nfss_tiger_sort_u32(nullptr, 0);
    nfss_tiger_sort_f64(nullptr, 0);

    std::mt19937_64 rng(0xC0FFEE123456789ULL);

    // u32 immediately after init_thread (catches v8 TLS layout mismatch under ASan/ReleaseSafe!)
    for (size_t n : {size_t{0}, size_t{1}, size_t{2}, size_t{65}, size_t{4096}, size_t{131071}, size_t{131072}, size_t{131073}, size_t{200000}}) {
        std::vector<uint32_t> v(n);
        for (auto &x : v) x = static_cast<uint32_t>(rng());
        check_int_case(v, "u32_uniform");
    }

    // u64 across leaf_keys_max +/- 1 and large multi-pass
    for (size_t n : {size_t{0}, size_t{1}, size_t{64}, size_t{4097}, size_t{131071}, size_t{131072}, size_t{131073}, size_t{300000}}) {
        std::vector<uint64_t> v(n);
        for (auto &x : v) x = rng();
        check_int_case(v, "u64_uniform");
    }

    // i64 extrema including INT64_MIN / INT64_MAX
    {
        std::vector<int64_t> v(150000);
        for (size_t i = 0; i < v.size(); ++i) {
            if (i % 997 == 0) v[i] = std::numeric_limits<int64_t>::min();
            else if (i % 991 == 0) v[i] = std::numeric_limits<int64_t>::max();
            else v[i] = static_cast<int64_t>(rng());
        }
        check_int_case(v, "i64_extrema");
    }

    // f64 with NaN payloads, -0.0, +0.0, -inf, +inf, subnormals, signednormal
    {
        std::normal_distribution<double> nd(0.0, 1e6);
        std::vector<double> v(160000);
        for (size_t i = 0; i < v.size(); ++i) {
            if (i % 1009 == 0) v[i] = std::numeric_limits<double>::quiet_NaN();
            else if (i % 1013 == 0) v[i] = -std::numeric_limits<double>::quiet_NaN();
            else if (i % 1019 == 0) v[i] = -0.0;
            else if (i % 1021 == 0) v[i] = 0.0;
            else if (i % 1031 == 0) v[i] = -std::numeric_limits<double>::infinity();
            else if (i % 1033 == 0) v[i] = std::numeric_limits<double>::infinity();
            else if (i % 1039 == 0) v[i] = std::numeric_limits<double>::denorm_min();
            else if (i % 1049 == 0) v[i] = -std::numeric_limits<double>::denorm_min();
            else v[i] = nd(rng);
        }
        check_f64_case(v, "f64_ieee754_kitchen_sink");
    }

    // Switch back to u32 at the end
    {
        std::vector<uint32_t> v(50000);
        for (auto &x : v) x = static_cast<uint32_t>(rng() % 10000);
        check_int_case(v, "u32_dup10000_switch_back");
    }

    std::printf("PASS: Clang ASan+UBSan C++ ABI suite (u32/u64/i64/f64 mixed-type + IEEE-754 + leaf boundaries)\n");
    return 0;
}
