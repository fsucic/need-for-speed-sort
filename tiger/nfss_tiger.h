#pragma once

/*
 * TigerStyle Metal NFS Sort (Zig 0.16 -> C ABI static library).
 *
 * ABI & Memory Contract:
 * - Zero recursion, zero dynamic allocation inside sort after per-thread TLS init
 *   (calling `nfss_tiger_init_thread()` warms the ~2.15 MiB thread-local workspace up front;
 *   each OS thread has its own independent workspace, and same-thread re-entrancy is invalid).
 * - `len < 2` returns immediately without dereferencing `data` (safe for `nullptr`).
 * - For `len >= 2`, `data` must point to naturally aligned, writable storage of `len` elements.
 * - Floating-point (`double`): ascending order placing all NaN values last (NaN payload order
 *   unspecified); `-0.0` and `+0.0` compare equal under IEEE-754 while preserving exact bit counts.
 * - Mixed-type calls (`u64`, `i64`, `u32`, `f64`) on the same thread are fully supported and
 *   canary-verified across layout transitions in `ReleaseSafe`.
 */

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void nfss_tiger_init_thread(void);
void nfss_tiger_sort_u64(uint64_t *data, size_t len);
void nfss_tiger_sort_i64(int64_t *data, size_t len);
void nfss_tiger_sort_u32(uint32_t *data, size_t len);
void nfss_tiger_sort_f64(double *data, size_t len);
size_t nfss_tiger_workspace_bytes_u64(void);

#ifdef __cplusplus
}

#include <iterator>
#include <memory>
#include <type_traits>

namespace nfs_tiger {

template <typename It>
inline void sort(It begin, It end) {
    using T = typename std::iterator_traits<It>::value_type;
    static_assert(std::contiguous_iterator<It>);
    const std::size_t n = static_cast<std::size_t>(end - begin);
    if (n < 2) return;
    T *ptr = std::to_address(begin);
    if constexpr (std::is_same_v<T, uint64_t>) {
        nfss_tiger_sort_u64(ptr, n);
    } else if constexpr (std::is_same_v<T, int64_t>) {
        nfss_tiger_sort_i64(ptr, n);
    } else if constexpr (std::is_same_v<T, uint32_t>) {
        nfss_tiger_sort_u32(ptr, n);
    } else if constexpr (std::is_same_v<T, double>) {
        nfss_tiger_sort_f64(ptr, n);
    } else {
        static_assert(!sizeof(T *), "nfs_tiger::sort supports uint64_t, int64_t, uint32_t, double");
    }
}

} // namespace nfs_tiger
#endif
