/*
 * src/pulse_stress.c -- QNX-Pulse real-time workload and fault generator.
 *
 * Phase 1 client. It measures the one thing a developer tool for QNX has to
 * measure honestly: how late a real-time thread actually wakes up.
 *
 *   - a measurement thread is created with PTHREAD_EXPLICIT_SCHED, SCHED_FIFO
 *     (or SCHED_RR) and a caller-chosen priority,
 *   - every wake-up is an absolute clock_nanosleep(CLOCK_MONOTONIC,
 *     TIMER_ABSTIME) deadline, so the timestamps cannot drift,
 *   - the observed wake-up is timestamped with ClockCycles() and compared
 *     against the deadline converted to cycles with
 *     SYSPAGE_ENTRY(qtime)->cycles_per_sec; the difference is real nanosecond
 *     jitter, not wall-clock rounding,
 *   - the run is reported to pulsed as pulse_event_t records through
 *     devctl(fd, DCMD_PULSE_EMIT, ...): a heartbeat before the run, one
 *     deadline_miss per violating sample, an ipc_latency summary and a
 *     client_exit record at the end.
 *
 * The devctl() calls happen outside the measurement thread on purpose: issuing
 * an IPC from inside the measured loop would perturb the very jitter being
 * measured.
 *
 * Build (QNX cross-compile only):
 *   source scripts/verify-env.sh
 *   make                    # -> build/pulse_stress
 *
 * Run (QEMU guest, as root, with pulsed serving):
 *   /data/home/root/pulsed &
 *   /data/home/root/pulse_stress --iterations 500 --period-us 1000 --priority 20
 *
 * UNVERIFIED until it is actually run on QNX SDP 8.0.
 */

#ifndef _QNX_SOURCE
#define _QNX_SOURCE 1 /* QNX POSIX extensions, before any system header */
#endif

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#ifndef __QNX__
#error "pulse_stress must be cross-compiled for QNX Neutrino 8.0 (qcc -Vgcc_ntox86_64)."
#endif

#include <sys/neutrino.h>
#include <sys/syspage.h>

#include "pulse_protocol.h"

#define PULSE_MAX_ITERATIONS 1000000u
#define PULSE_NS_PER_SEC     1000000000ULL

typedef struct pulse_run {
    uint32_t iterations;
    uint32_t period_us;
    uint64_t cycles_per_sec;
    uint64_t *jitter_ns; /* one entry per completed sample */
    uint32_t samples;
} pulse_run_t;

static uint8_t g_policy = PULSE_POLICY_FIFO;
static int g_verbose;

/* --------------------------------------------------------------------------
 * Helpers
 * ------------------------------------------------------------------------ */

static uint8_t pulse_my_priority(void)
{
    struct sched_param sp;

    memset(&sp, 0, sizeof sp);
    if (SchedGet(0, 0, &sp) != 0) {
        return 0u;
    }
    if (sp.sched_priority < 0) {
        return 0u;
    }
    if (sp.sched_priority > 255) {
        return 255u;
    }
    return (uint8_t)sp.sched_priority;
}

static int pulse_parse_u32(const char *text, uint32_t *out)
{
    char *end = NULL;
    unsigned long value;

    if (text == NULL || *text == '\0') {
        return -1;
    }

    errno = 0;
    value = strtoul(text, &end, 10);
    if (errno != 0 || end == text || *end != '\0' || value > 0xffffffffUL) {
        return -1;
    }

    *out = (uint32_t)value;
    return 0;
}

/* Submit one record to /dev/pulse. */
static int pulse_emit(int fd, uint16_t event_type, uint64_t latency_ns, const char *label)
{
    pulse_event_t ev;

    memset(&ev, 0, sizeof ev);
    ev.timestamp_cycles = (uint64_t)ClockCycles();
    ev.latency_ns = latency_ns;
    ev.pid = getpid();
    ev.tid = (int32_t)pthread_self();
    ev.priority = pulse_my_priority();
    ev.policy = g_policy;
    ev.event_type = event_type;
    strncpy(ev.label, label, sizeof ev.label - 1u);

    if (devctl(fd, DCMD_PULSE_EMIT, &ev, sizeof ev, NULL) != EOK) {
        fprintf(stderr, "pulse_stress: devctl(DCMD_PULSE_EMIT, %s): %s\n",
                pulse_event_type_name(event_type), strerror(errno));
        return -1;
    }

    if (g_verbose) {
        fprintf(stderr, "pulse_stress: emitted %s latency %llu ns (%s)\n",
                pulse_event_type_name(event_type),
                (unsigned long long)latency_ns, ev.label);
    }
    return 0;
}

/* --------------------------------------------------------------------------
 * The measurement thread
 * ------------------------------------------------------------------------ */

static void *pulse_measure_thread(void *arg)
{
    pulse_run_t *run = (pulse_run_t *)arg;
    struct timespec next;
    uint64_t period_ns = (uint64_t)run->period_us * 1000u;
    /* Cycles per period, rounded up, so the expected deadline never lands
     * before the wake-up the kernel actually scheduled. */
    uint64_t period_cycles = (run->cycles_per_sec * (uint64_t)run->period_us + 999999u)
                             / 1000000u;
    uint64_t start;
    uint32_t i;

    clock_gettime(CLOCK_MONOTONIC, &next);
    start = (uint64_t)ClockCycles();

    for (i = 0; i < run->iterations; i++) {
        uint64_t expected_cycles;
        uint64_t observed_cycles;
        int64_t delta;

        /* Absolute deadline: add the period to the previous deadline, never to
         * "now", so scheduling delays cannot accumulate into clock drift. */
        next.tv_nsec += (long)(period_ns % PULSE_NS_PER_SEC);
        next.tv_sec += (time_t)(period_ns / PULSE_NS_PER_SEC);
        while (next.tv_nsec >= 1000000000L) {
            next.tv_nsec -= 1000000000L;
            next.tv_sec += 1;
        }

        if (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL) != 0) {
            break; /* the process is going away; report what we have */
        }

        observed_cycles = (uint64_t)ClockCycles();
        expected_cycles = start + period_cycles * (uint64_t)(i + 1u);

        /* Unsigned wraparound cast back to signed gives the signed lateness. */
        delta = (int64_t)(observed_cycles - expected_cycles);
        run->jitter_ns[i] = (uint64_t)((delta >= 0) ? delta : -delta);
        run->samples = i + 1u;
    }

    return NULL;
}

static int pulse_start_thread(pthread_t *tid, pulse_run_t *run, int priority)
{
    pthread_attr_t attr;
    struct sched_param sp;
    int rc;

    pthread_attr_init(&attr);
    /* Without EXPLICIT_SCHED the thread silently inherits the creator's
     * policy and the SCHED_FIFO request below would be ignored. */
    pthread_attr_setinheritsched(&attr, PTHREAD_EXPLICIT_SCHED);
    pthread_attr_setschedpolicy(&attr,
                               (g_policy == PULSE_POLICY_RR) ? SCHED_RR : SCHED_FIFO);

    memset(&sp, 0, sizeof sp);
    sp.sched_priority = priority;
    pthread_attr_setschedparam(&attr, &sp);

    rc = pthread_create(tid, &attr, pulse_measure_thread, (void *)run);
    pthread_attr_destroy(&attr);

    if (rc != 0) {
        fprintf(stderr, "pulse_stress: pthread_create(%s prio %d): %s\n"
                        "  hint: creating a FIFO thread needs root or the "
                        "PROCMGR_AID_PRIORITY ability\n",
                pulse_policy_name(g_policy), priority, strerror(rc));
        return -1;
    }
    return 0;
}

/* --------------------------------------------------------------------------
 * Entry point
 * ------------------------------------------------------------------------ */

static void pulse_stress_usage(void)
{
    printf("usage: pulse_stress [--iterations N] [--period-us N] [--deadline-us N]\n"
           "                    [--priority N] [--policy fifo|rr] [--dev PATH]\n"
           "                    [-v|--verbose] [-h|--help]\n"
           "\n"
           "  --iterations N   wake-ups to measure          (default 200)\n"
           "  --period-us N    requested period, microseconds (default 1000)\n"
           "  --deadline-us N  jitter counted as a miss, microseconds\n"
           "                   (default: the period)\n"
           "  --priority N     SCHED_FIFO/RR priority       (default 20)\n"
           "  --policy P       fifo (default) or rr\n"
           "  --dev PATH       telemetry device (default " PULSE_DEV_PATH ")\n");
}

int main(int argc, char **argv)
{
    pulse_run_t run;
    const char *dev = PULSE_DEV_PATH;
    uint32_t iterations = 200u;
    uint32_t period_us = 1000u;
    uint32_t deadline_us = 0u;
    int priority = 20;
    uint64_t deadline_ns;
    uint64_t jitter_min = UINT64_MAX;
    uint64_t jitter_max = 0u;
    uint64_t jitter_sum = 0u;
    uint32_t misses = 0u;
    uint32_t emitted = 0u;
    uint32_t emit_failures = 0u;
    pthread_t tid;
    int fd;
    int i;

    for (i = 1; i < argc; i++) {
        const char *arg = argv[i];

        if ((strcmp(arg, "--iterations") == 0 || strcmp(arg, "--period-us") == 0
             || strcmp(arg, "--deadline-us") == 0 || strcmp(arg, "--priority") == 0
             || strcmp(arg, "--policy") == 0 || strcmp(arg, "--dev") == 0)) {
            if (i + 1 >= argc) {
                fprintf(stderr, "pulse_stress: %s needs a value\n", arg);
                return 2;
            }
            i++;
        }

        if (strcmp(arg, "--iterations") == 0) {
            if (pulse_parse_u32(argv[i], &iterations) != 0 || iterations == 0u
                || iterations > PULSE_MAX_ITERATIONS) {
                fprintf(stderr, "pulse_stress: bad iteration count: %s\n", argv[i]);
                return 2;
            }
        } else if (strcmp(arg, "--period-us") == 0) {
            if (pulse_parse_u32(argv[i], &period_us) != 0 || period_us == 0u) {
                fprintf(stderr, "pulse_stress: bad period: %s\n", argv[i]);
                return 2;
            }
        } else if (strcmp(arg, "--deadline-us") == 0) {
            if (pulse_parse_u32(argv[i], &deadline_us) != 0) {
                fprintf(stderr, "pulse_stress: bad deadline: %s\n", argv[i]);
                return 2;
            }
        } else if (strcmp(arg, "--priority") == 0) {
            uint32_t parsed;
            if (pulse_parse_u32(argv[i], &parsed) != 0 || parsed > 255u) {
                fprintf(stderr, "pulse_stress: bad priority: %s\n", argv[i]);
                return 2;
            }
            priority = (int)parsed;
        } else if (strcmp(arg, "--policy") == 0) {
            if (strcmp(argv[i], "fifo") == 0) {
                g_policy = PULSE_POLICY_FIFO;
            } else if (strcmp(argv[i], "rr") == 0) {
                g_policy = PULSE_POLICY_RR;
            } else {
                fprintf(stderr, "pulse_stress: unknown policy: %s\n", argv[i]);
                return 2;
            }
        } else if (strcmp(arg, "--dev") == 0) {
            dev = argv[i];
        } else if (strcmp(arg, "-v") == 0 || strcmp(arg, "--verbose") == 0) {
            g_verbose = 1;
        } else if (strcmp(arg, "-h") == 0 || strcmp(arg, "--help") == 0) {
            pulse_stress_usage();
            return EXIT_SUCCESS;
        } else {
            fprintf(stderr, "pulse_stress: unknown argument: %s\n", arg);
            pulse_stress_usage();
            return 2;
        }
    }

    if (deadline_us == 0u) {
        deadline_us = period_us;
    }
    deadline_ns = (uint64_t)deadline_us * 1000u;

    memset(&run, 0, sizeof run);
    run.iterations = iterations;
    run.period_us = period_us;
    run.cycles_per_sec = (uint64_t)SYSPAGE_ENTRY(qtime)->cycles_per_sec;
    if (run.cycles_per_sec == 0u) {
        fprintf(stderr, "pulse_stress: SYSPAGE_ENTRY(qtime)->cycles_per_sec is 0\n");
        return EXIT_FAILURE;
    }

    run.jitter_ns = calloc(iterations, sizeof *run.jitter_ns);
    if (run.jitter_ns == NULL) {
        fprintf(stderr, "pulse_stress: out of memory (%u samples)\n", (unsigned)iterations);
        return EXIT_FAILURE;
    }

    fd = open(dev, O_RDWR);
    if (fd == -1) {
        fprintf(stderr, "pulse_stress: open(%s): %s\n"
                        "  is the resource manager running? try: pulsed &\n",
                dev, strerror(errno));
        free(run.jitter_ns);
        return EXIT_FAILURE;
    }

    printf("pulse_stress -- QNX-Pulse client\n");
    printf("  device    : %s\n", dev);
    printf("  schedule  : %s prio %d requested, running prio %u\n",
           pulse_policy_name(g_policy), priority, (unsigned)pulse_my_priority());
    printf("  samples   : %u x %u us (deadline %u us)\n",
           (unsigned)iterations, (unsigned)period_us, (unsigned)deadline_us);
    fflush(stdout);

    /* Heartbeat first, so `cat /dev/pulse` shows the client before the run. */
    if (pulse_emit(fd, PULSE_EVT_HEARTBEAT, 0u, "start") == 0) {
        emitted++;
    } else {
        emit_failures++;
    }

    if (pulse_start_thread(&tid, &run, priority) != 0) {
        close(fd);
        free(run.jitter_ns);
        return EXIT_FAILURE;
    }
    pthread_join(tid, NULL);

    for (i = 0; (uint32_t)i < run.samples; i++) {
        uint64_t sample = run.jitter_ns[i];

        if (sample < jitter_min) {
            jitter_min = sample;
        }
        if (sample > jitter_max) {
            jitter_max = sample;
        }
        jitter_sum += sample;

        if (sample > deadline_ns) {
            char label[PULSE_LABEL_MAX];
            misses++;
            snprintf(label, sizeof label, "sample=%d", i);
            if (pulse_emit(fd, PULSE_EVT_DEADLINE_MISS, sample, label) == 0) {
                emitted++;
            } else {
                emit_failures++;
            }
        }
    }

    if (run.samples == 0u) {
        jitter_min = 0u;
    }

    {
        uint64_t mean = (run.samples > 0u) ? (jitter_sum / run.samples) : 0u;
        char lat_min[32];
        char lat_mean[32];
        char lat_max[32];

        pulse_format_latency(lat_min, sizeof lat_min, jitter_min);
        pulse_format_latency(lat_mean, sizeof lat_mean, mean);
        pulse_format_latency(lat_max, sizeof lat_max, jitter_max);

        if (pulse_emit(fd, PULSE_EVT_IPC_LATENCY, mean, "mean") == 0) {
            emitted++;
        } else {
            emit_failures++;
        }
        if (pulse_emit(fd, PULSE_EVT_CLIENT_EXIT, 0u, "done") == 0) {
            emitted++;
        } else {
            emit_failures++;
        }

        printf("  wake-ups  : %u\n", (unsigned)run.samples);
        printf("  jitter    : min %s  mean %s  max %s\n", lat_min, lat_mean, lat_max);
        printf("  misses    : %u of %u (jitter > %u us)\n",
               (unsigned)misses, (unsigned)run.samples, (unsigned)deadline_us);
        printf("  emitted   : %u record(s)%s\n",
               (unsigned)emitted,
               (emit_failures > 0u) ? ", some devctl() calls failed" : "");
    }

    close(fd);
    free(run.jitter_ns);

    printf("\nRESULT: %s\n",
           emit_failures == 0u && run.samples == iterations
               ? "OK -- jitter measured and reported to /dev/pulse"
               : "FAILED -- see the lines above");
    return (emit_failures == 0u && run.samples == iterations) ? EXIT_SUCCESS
                                                              : EXIT_FAILURE;
}
