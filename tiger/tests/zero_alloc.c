/*
 * Real allocator-interception zero-allocation proof on macOS for libnfss_tiger.a.
 * Uses macOS libsystem_malloc's official `malloc_logger` callback so EVERY SINGLE
 * malloc/calloc/realloc/free call (including balanced short-lived alloc+free pairs
 * below historical peak!) is intercepted and counted.
 *
 * Includes:
 * 1. Positive control: verifies a balanced `malloc(64); free(p)` IS caught.
 * 2. Cold first-call TLS allocation measurement (reported transparently).
 * 3. Warmed sorting across u64, i64, u32, f64 AND mixed-type transitions on the
 *    same thread (u64 -> u32 -> i64 -> f64 -> u32 -> u64) with EXACTLY 0 alloc calls.
 */
#include <malloc/malloc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include "nfss_tiger.h"

typedef void(malloc_logger_t)(uint32_t type, uintptr_t arg1, uintptr_t arg2,
                              uintptr_t arg3, uintptr_t result, uint32_t num_hot_frames_to_skip);
extern malloc_logger_t *malloc_logger;

#define MALLOC_LOG_TYPE_ALLOCATE 2
#define MALLOC_LOG_TYPE_DEALLOCATE 4

static volatile int g_tracking = 0;
static volatile size_t g_alloc_calls = 0;
static volatile size_t g_free_calls = 0;
static volatile size_t g_alloc_bytes = 0;

static void tiger_malloc_logger(uint32_t type, uintptr_t arg1, uintptr_t arg2,
                                uintptr_t arg3, uintptr_t result, uint32_t skip) {
    (void)arg1;
    (void)arg3;
    (void)result;
    (void)skip;
    if (!g_tracking) return;
    if (type & MALLOC_LOG_TYPE_ALLOCATE) {
        g_alloc_calls++;
        g_alloc_bytes += (size_t)arg2;
    }
    if (type & MALLOC_LOG_TYPE_DEALLOCATE) {
        g_free_calls++;
    }
}

static uint64_t next_u64(uint64_t *s) {
    *s += 0x9e3779b97f4a7c15ULL;
    uint64_t z = *s;
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
    return z ^ (z >> 31);
}

int main(void) {
    const size_t n = 2000000;
    uint64_t *u64_buf = (uint64_t *)malloc(n * sizeof(uint64_t));
    int64_t *i64_buf = (int64_t *)malloc(n * sizeof(int64_t));
    uint32_t *u32_buf = (uint32_t *)malloc(n * sizeof(uint32_t));
    double *f64_buf = (double *)malloc(n * sizeof(double));
    if (!u64_buf || !i64_buf || !u32_buf || !f64_buf) return 2;

    uint64_t seed = 42;
    for (size_t i = 0; i < n; ++i) {
        uint64_t r = next_u64(&seed);
        u64_buf[i] = r;
        i64_buf[i] = (int64_t)r;
        u32_buf[i] = (uint32_t)r;
        f64_buf[i] = ((double)(int64_t)r) / 1e15;
    }

    malloc_logger = tiger_malloc_logger;

    /* 1. Positive control: balanced malloc+free MUST be caught! */
    g_alloc_calls = 0;
    g_free_calls = 0;
    g_alloc_bytes = 0;
    g_tracking = 1;
    void *volatile probe = malloc(64);
    free(probe);
    g_tracking = 0;
    if (g_alloc_calls == 0 || g_free_calls == 0) {
        fprintf(stderr, "POSITIVE_CONTROL_FAIL: malloc_logger did not intercept malloc/free!\n");
        return 3;
    }
    printf("positive_control    = PASS (caught %zu alloc / %zu free, %zu bytes)\n",
           g_alloc_calls, g_free_calls, g_alloc_bytes);

    /* 2. Cold first-call TLS initialization (dyld TLV allocation happens once per thread). */
    g_alloc_calls = 0;
    g_free_calls = 0;
    g_alloc_bytes = 0;
    g_tracking = 1;
    nfss_tiger_init_thread();
    g_tracking = 0;
    printf("cold_tls_init       = %zu alloc calls (%zu bytes via dyld TLV)\n",
           g_alloc_calls, g_alloc_bytes);

    /* 3. Warmed sorting across all 4 types + mixed-type switches on same thread: MUST be 0! */
    malloc_statistics_t before_stats = {0}, after_stats = {0};
    malloc_zone_statistics(NULL, &before_stats);
    g_alloc_calls = 0;
    g_free_calls = 0;
    g_alloc_bytes = 0;
    g_tracking = 1;

    nfss_tiger_sort_u64(u64_buf, n);
    nfss_tiger_sort_u32(u32_buf, n);
    nfss_tiger_sort_i64(i64_buf, n);
    nfss_tiger_sort_f64(f64_buf, n);
    /* Re-verify mixed-type reverse transitions with tiny arrays */
    uint32_t tiny32[2] = {2, 1};
    uint64_t tiny64[2] = {2, 1};
    nfss_tiger_sort_u32(tiny32, 2);
    nfss_tiger_sort_u64(tiny64, 2);
    nfss_tiger_sort_u32(NULL, 0);
    nfss_tiger_sort_u64(NULL, 1);

    g_tracking = 0;
    malloc_zone_statistics(NULL, &after_stats);

    const size_t ws_bytes = nfss_tiger_workspace_bytes_u64();
    printf("workspace_bytes_u64 = %zu (%.2f MiB)\n", ws_bytes, (double)ws_bytes / (1024.0 * 1024.0));
    printf("warm_alloc_calls    = %zu\n", g_alloc_calls);
    printf("warm_free_calls     = %zu\n", g_free_calls);
    printf("warm_alloc_bytes    = %zu\n", g_alloc_bytes);
    printf("heap_blocks_delta   = %zd\n", (ssize_t)after_stats.blocks_in_use - (ssize_t)before_stats.blocks_in_use);
    printf("max_size_delta      = %zd\n", (ssize_t)after_stats.max_size_in_use - (ssize_t)before_stats.max_size_in_use);

    int ok = (g_alloc_calls == 0 && g_free_calls == 0 && g_alloc_bytes == 0 &&
              after_stats.blocks_in_use == before_stats.blocks_in_use &&
              after_stats.max_size_in_use == before_stats.max_size_in_use &&
              tiny32[0] == 1 && tiny32[1] == 2 && tiny64[0] == 1 && tiny64[1] == 2);

    malloc_logger = NULL;
    free(u64_buf);
    free(i64_buf);
    free(u32_buf);
    free(f64_buf);

    if (!ok) {
        fprintf(stderr, "ZERO_ALLOC_PROOF: FAIL\n");
        return 1;
    }
    printf("ZERO_ALLOC_PROOF: PASS (sorted 4 x 2M + mixed-type switches with 0 malloc/free calls)\n");
    return 0;
}
