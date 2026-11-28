/*
 * src/hello_qnx.c -- QNX Neutrino RTOS 8.0 smoke test.
 *
 * Purpose: prove the QNX SDP 8.0 cross-toolchain produces a binary that really
 * runs on QNX, before any project feature is written.
 *
 * It reports:
 *   - the kernel/OS identity from uname(2) (QNX 8.0 release + architecture),
 *   - QNX-specific build facts from <sys/neutrino.h>,
 *   - the resolution of the POSIX clocks exposed by the QNX kernel.
 *
 * Build (QNX cross-compile -- a host glibc build is rejected on purpose):
 *   source scripts/verify-env.sh
 *   make                    # -> build/hello_qnx
 *   # or
 *   cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=cmake/qnx-x86_64.cmake
 *   cmake --build build
 *
 * Verify:
 *   file build/hello_qnx            # ELF 64-bit ... for QNX Neutrino
 *   ntox86_64-objdump -p build/hello_qnx | head
 *
 * Run:
 *   scp -P 2222 build/hello_qnx root@localhost:/tmp/ && ssh -p 2222 root@localhost /tmp/hello_qnx
 */

#ifndef _QNX_SOURCE
#define _QNX_SOURCE 1 /* QNX POSIX extensions, before any system header */
#endif

#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <sys/utsname.h>

/* Fail fast if this is ever compiled by a host toolchain: a Linux binary is
 * not evidence of a QNX build. */
#ifndef __QNX__
#error "hello_qnx must be cross-compiled for QNX Neutrino 8.0 (qcc -Vgcc_ntox86_64)."
#endif

#include <sys/neutrino.h>

static int report_clock(const char *name, clockid_t id)
{
    struct timespec res;
    long long ns;

    if (clock_getres(id, &res) != 0) {
        perror(name);
        return -1;
    }

    ns = (long long)res.tv_sec * 1000000000LL + (long long)res.tv_nsec;
    printf("  %-16s %lld ns\n", name, ns);
    return 0;
}

int main(void)
{
    struct utsname u;
    int failures = 0;

    printf("hello_qnx -- QNX SDP 8.0 smoke test\n");
    printf("---------------------------------\n");

    /* --- OS identity ---------------------------------------------------- */
    if (uname(&u) != 0) {
        perror("uname");
        return EXIT_FAILURE;
    }

    printf("QNX RTOS report (uname)\n");
    printf("  sysname         %s\n", u.sysname);
    printf("  nodename        %s\n", u.nodename);
    printf("  release         %s\n", u.release);
    printf("  version         %s\n", u.version);
    printf("  machine         %s\n", u.machine);

    /* --- QNX-specific build facts (<sys/neutrino.h>) --------------------- */
    printf("\nQNX Neutrino build\n");
#ifdef _NTO_VERSION
    printf("  _NTO_VERSION    %d\n", _NTO_VERSION);
#endif
    printf("  __QNX__         %d\n", __QNX__);
    printf("  pointer size    %u bytes\n", (unsigned)sizeof(void *));
    printf("  clock ids       CLOCK_REALTIME / CLOCK_MONOTONIC (POSIX)"
#ifdef CLOCK_SOFTTIME
           " / CLOCK_SOFTTIME (QNX)"
#endif
           "\n");

    /* --- clock resolution ------------------------------------------------ */
    printf("\nClock resolution\n");
    failures += (report_clock("CLOCK_REALTIME", CLOCK_REALTIME) != 0);
    failures += (report_clock("CLOCK_MONOTONIC", CLOCK_MONOTONIC) != 0);

    /* A QNX 8.0 kernel on x86_64 is a 64-bit LPAE kernel: 8-byte pointers. */
    if (sizeof(void *) != 8) {
        printf("\nwarning: expected a 64-bit target (sizeof(void*) == 8)\n");
    }

    printf("\nRESULT: %s\n", failures == 0 ? "OK -- QNX 8.0 runtime reachable"
                                           : "FAILED -- see clock errors above");
    return failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
