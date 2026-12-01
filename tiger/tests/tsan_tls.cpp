#include "nfss_tiger.h"
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <random>
#include <thread>
#include <vector>

static uint64_t f64_bits(double x) {
    uint64_t u = 0;
    std::memcpy(&u, &x, sizeof(u));
    return u;
}

template <typename T>
static void verify_int(std::vector<T> &buf) {
    std::vector<T> exp = buf;
    std::sort(exp.begin(), exp.end());
    nfs_tiger::sort(buf.begin(), buf.end());
    if (buf != exp) {
        std::fprintf(stderr, "TSAN FAIL int mismatch (n=%zu)\n", buf.size());
        std::abort();
    }
}

static void verify_f64(std::vector<double> &buf) {
    std::vector<uint64_t> orig(buf.size());
    size_t nans = 0;
    for (size_t i = 0; i < buf.size(); ++i) {
        orig[i] = f64_bits(buf[i]);
        if (std::isnan(buf[i])) ++nans;
    }
    std::sort(orig.begin(), orig.end());
    nfs_tiger::sort(buf.begin(), buf.end());
    const size_t valid = buf.size() - nans;
    for (size_t i = 0; i < valid; ++i) {
        if (std::isnan(buf[i]) || (i > 0 && buf[i] < buf[i - 1])) {
            std::fprintf(stderr, "TSAN FAIL f64 order (n=%zu at %zu)\n", buf.size(), i);
            std::abort();
        }
    }
    for (size_t i = valid; i < buf.size(); ++i) {
        if (!std::isnan(buf[i])) {
            std::fprintf(stderr, "TSAN FAIL f64 nan tail (n=%zu at %zu)\n", buf.size(), i);
            std::abort();
        }
    }
    std::vector<uint64_t> out(buf.size());
    for (size_t i = 0; i < buf.size(); ++i) out[i] = f64_bits(buf[i]);
    std::sort(out.begin(), out.end());
    if (orig != out) {
        std::fprintf(stderr, "TSAN FAIL f64 exact bit multiset (n=%zu)\n", buf.size());
        std::abort();
    }
}

static void worker(int tid) {
    if ((tid & 1) == 0) nfss_tiger_init_thread();
    std::mt19937_64 rng(0x9E3779B97F4A7C15ULL * static_cast<uint64_t>(tid + 1));

    const size_t lens[] = {0, 1, 7, 16, 63, 64, 65, 129, 1025, 4097, 16385, 65537, 131073};
    for (int iter = 0; iter < 60; ++iter) {
        const size_t n = lens[(iter + tid) % (sizeof(lens) / sizeof(lens[0]))];
        const int kind = (iter + tid) & 3;
        if (kind == 0) {
            std::vector<uint64_t> v(n);
            for (size_t i = 0; i < n; ++i) v[i] = (iter % 3 == 0 && (i & 3) == 0) ? 42ULL : rng();
            verify_int(v);
        } else if (kind == 1) {
            std::vector<uint32_t> v(n);
            for (size_t i = 0; i < n; ++i) v[i] = static_cast<uint32_t>(rng());
            verify_int(v);
        } else if (kind == 2) {
            std::vector<int64_t> v(n);
            for (size_t i = 0; i < n; ++i) {
                v[i] = (iter % 5 == 0) ? static_cast<int64_t>(n - i) : static_cast<int64_t>(rng());
            }
            verify_int(v);
        } else {
            std::vector<double> v(n);
            for (size_t i = 0; i < n; ++i) {
                const uint64_t r = rng();
                if ((r & 31) == 0) v[i] = -0.0;
                else if ((r & 31) == 1) v[i] = 0.0;
                else if ((r & 63) == 2) v[i] = std::numeric_limits<double>::quiet_NaN();
                else if ((r & 63) == 3) v[i] = -std::numeric_limits<double>::infinity();
                else v[i] = static_cast<double>(static_cast<int64_t>(r)) * 1e-12;
            }
            verify_f64(v);
        }
    }
}

int main() {
    constexpr int kThreads = 8;
    std::vector<std::thread> threads;
    threads.reserve(kThreads);
    for (int t = 0; t < kThreads; ++t) threads.emplace_back(worker, t);
    for (auto &th : threads) th.join();
    std::printf("PASS: Multi-threaded TLS isolation test (%d threads x 60 mixed-type sorts, exact raw-bit oracle)\n", kThreads);
    return 0;
}
