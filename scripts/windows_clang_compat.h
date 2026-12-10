#ifndef POLLY_WINDOWS_CLANG_COMPAT_H
#define POLLY_WINDOWS_CLANG_COMPAT_H

#if defined(__clang__) && defined(_MSC_VER) && defined(_M_X64)
// V's amd64 math.bits can select the MSVC intrinsic with clang-cl.
// The caller already checks for zero divisors and quotient overflow.
#include <intrin.h>

static inline unsigned __int64 polly_udiv128(unsigned __int64 high,
                                             unsigned __int64 low,
                                             unsigned __int64 divisor,
                                             unsigned __int64 *remainder) {
    unsigned __int64 quotient, rest;
    __asm__("divq %4"
            : "=a"(quotient), "=d"(rest)
            : "a"(low), "d"(high), "r"(divisor)
            : "cc");
    *remainder = rest;
    return quotient;
}

#define _udiv128 polly_udiv128
#endif

#endif
