/*
 * The module's Zig, as the C that Zig writes out of it (host.c, made by the
 * build, never kept in git), compiled by the kernel's own build with the
 * kernel's compiler.
 *
 * Same pattern as virtax's worker/kernel/zig.c:
 * - Include <linux/types.h> first so the kernel's basic types are set up.
 * - The kernel defines `noinline` as a macro, while zig.h tests attributes by
 *   name (#ifdef noinline); undef it so zig.h's probes work as intended.
 * - zig.h's atomics are the compiler's builtins, not <stdatomic.h>, which a
 *   kernel build does not have: __STDC_NO_ATOMICS__ tells zig.h that.
 * - Deliberately do NOT include c/hello_zig.h here: host.c is its own C unit,
 *   and build.sh's check_externs.py compares its zig_extern declarations
 *   against c/hello_zig.h before Kbuild runs.
 */
#include <linux/types.h>
#undef noinline
#define __STDC_NO_ATOMICS__ 1
#include "host.c"
