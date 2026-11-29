/*
 * include/pulse_protocol.h -- QNX-Pulse shared telemetry protocol (Phase 1).
 *
 * Single source of truth for everything that crosses the /dev/pulse boundary:
 * the event record clients submit, the counters the resource manager reports
 * back, and the devctl() commands that carry them. Both pulsed (the server) and
 * pulse_stress (the client) include this header, so the wire format cannot
 * drift between them.
 *
 * devctl() direction follows QNX convention:
 *   __DIOT  data flows to the device      (client -> pulsed: submit an event)
 *   __DIOF  data flows from the device    (pulsed -> client: read counters)
 *
 * This header is QNX-only on purpose. It needs <devctl.h>, and a host build of
 * the protocol would not be evidence of anything (AGENTS.md section 2).
 */
#ifndef QNX_PULSE_PROTOCOL_H
#define QNX_PULSE_PROTOCOL_H

#include <stdint.h>
#include <stdio.h>

#ifndef __QNX__
#error "pulse_protocol.h requires the QNX SDP 8.0 toolchain (qcc -Vgcc_ntox86_64)."
#endif

#include <devctl.h> /* __DIOT / __DIOF */

#define PULSE_PROTOCOL_VERSION 1u

/* The namespace entry pulsed attaches; see pulse_attach() in src/pulsed.c. */
#define PULSE_DEV_PATH "/dev/pulse"

/* --------------------------------------------------------------------------
 * Event types
 *
 * Clients tag every record with one of these. PULSE_EVT_MAX is the highest
 * valid type and the number of per-type counters a summary carries, so the
 * numbering must stay dense.
 * ------------------------------------------------------------------------ */
#define PULSE_EVT_HEARTBEAT      1u /* client started, no latency yet */
#define PULSE_EVT_IPC_LATENCY    2u /* measured wake-up / round-trip latency */
#define PULSE_EVT_DEADLINE_MISS  3u /* latency exceeded the requested period */
#define PULSE_EVT_PRIO_INVERSION 4u /* priority inversion suspected */
#define PULSE_EVT_CLIENT_EXIT    5u /* client finished cleanly */
#define PULSE_EVT_MAX            PULSE_EVT_CLIENT_EXIT

#define PULSE_LABEL_MAX 32u

/* Scheduling policy as recorded in pulse_event_t.policy. These are QNX-Pulse
 * values, not raw SCHED_* constants, so the record stays well defined even if
 * a client is built against a different header revision. */
#define PULSE_POLICY_OTHER 0u /* SCHED_OTHER (FIFO/RR not requested) */
#define PULSE_POLICY_FIFO  1u /* SCHED_FIFO */
#define PULSE_POLICY_RR    2u /* SCHED_RR */

/* --------------------------------------------------------------------------
 * One telemetry record, as submitted with DCMD_PULSE_EMIT.
 *
 * 60 bytes of fields plus natural alignment padding; the padding is harmless
 * because both sides of the devctl() call compile this same definition. The
 * label is a fixed-width, NUL-padded field, never a pointer.
 * ------------------------------------------------------------------------ */
typedef struct pulse_event {
    uint64_t timestamp_cycles; /* ClockCycles() when the client saw the event */
    uint64_t latency_ns;       /* 0 for events that carry no latency */
    int32_t  pid;              /* submitting process */
    int32_t  tid;              /* submitting thread */
    uint8_t  priority;         /* thread priority at submission time */
    uint8_t  policy;           /* PULSE_POLICY_* */
    uint16_t event_type;       /* PULSE_EVT_* */
    char     label[PULSE_LABEL_MAX]; /* free-form tag, e.g. "period=1000us" */
} pulse_event_t;

/* --------------------------------------------------------------------------
 * Aggregated counters, as returned by DCMD_PULSE_SNAPSHOT (and rendered by
 * `cat /dev/pulse`). Append new fields at the end and bump
 * PULSE_PROTOCOL_VERSION; never reorder what is already here.
 * ------------------------------------------------------------------------ */
typedef struct pulse_summary {
    uint32_t version;   /* PULSE_PROTOCOL_VERSION */
    uint32_t processes; /* live /proc/<pid> directories scanned */
    uint32_t threads;   /* sum of procfs_info.num_threads */
    uint32_t threads_fifo;
    uint32_t threads_rr;
    uint32_t threads_other;
    uint32_t highest_priority; /* highest real_priority seen by the /proc walk */
    uint32_t clients;          /* distinct pids that submitted events */
    uint32_t events_total;
    uint32_t event_count[PULSE_EVT_MAX + 1]; /* [0] is unused */
    uint32_t latency_samples;
    uint64_t latency_min_ns;
    uint64_t latency_max_ns;
    uint64_t latency_sum_ns;
    uint64_t uptime_ns; /* since pulsed attached the path */
} pulse_summary_t;

/* --------------------------------------------------------------------------
 * devctl() commands
 * ------------------------------------------------------------------------ */
#define PULSE_DCMD_CLASS 'P'

/* Submit one pulse_event_t. The client passes the struct by value (nbytes must
 * be sizeof(pulse_event_t)); no data is returned. */
#define DCMD_PULSE_EMIT __DIOT(PULSE_DCMD_CLASS, 1, pulse_event_t)

/* Read the aggregate counters. The client passes a pulse_summary_t buffer;
 * nbytes must be sizeof(pulse_summary_t) or the request is refused with EINVAL
 * rather than truncated. */
#define DCMD_PULSE_SNAPSHOT __DIOF(PULSE_DCMD_CLASS, 2, pulse_summary_t)

/* --------------------------------------------------------------------------
 * Small shared helpers
 * ------------------------------------------------------------------------ */

/* A negative array size fails the build if the record ever outgrows the reply
 * buffer pulsed allocates for a devctl() message (resmgr_attr_t.msg_max_size,
 * 2048 bytes). Guards against someone extending pulse_event_t carelessly. */
typedef char pulse_event_fits_in_msg_max[(sizeof(pulse_event_t) <= 128u) ? 1 : -1];

static inline const char *pulse_event_type_name(uint16_t event_type)
{
    switch (event_type) {
    case PULSE_EVT_HEARTBEAT:      return "heartbeat";
    case PULSE_EVT_IPC_LATENCY:    return "ipc_latency";
    case PULSE_EVT_DEADLINE_MISS:  return "deadline_miss";
    case PULSE_EVT_PRIO_INVERSION: return "prio_inversion";
    case PULSE_EVT_CLIENT_EXIT:    return "client_exit";
    default:                       return "unknown";
    }
}

static inline const char *pulse_policy_name(uint8_t policy)
{
    switch (policy) {
    case PULSE_POLICY_FIFO: return "fifo";
    case PULSE_POLICY_RR:   return "rr";
    default:                return "other";
    }
}

/* Render a duration as "n ns" / "n.nnn us" / "n.nnn ms". Shared so the server
 * and the client never disagree about how a latency is displayed. */
static inline void pulse_format_latency(char *buf, size_t len, uint64_t latency_ns)
{
    if (latency_ns < 1000u) {
        snprintf(buf, len, "%llu ns", (unsigned long long)latency_ns);
    } else if (latency_ns < 1000000u) {
        snprintf(buf, len, "%llu.%03llu us",
                 (unsigned long long)(latency_ns / 1000u),
                 (unsigned long long)(latency_ns % 1000u));
    } else {
        snprintf(buf, len, "%llu.%03llu ms",
                 (unsigned long long)(latency_ns / 1000000u),
                 (unsigned long long)((latency_ns % 1000000u) / 1000u));
    }
}

/* Convert a ClockCycles() delta to nanoseconds using
 * SYSPAGE_ENTRY(qtime)->cycles_per_sec.
 *
 * Split into whole seconds plus remainder before scaling: cycles * 1e9 would
 * overflow uint64_t after ~18 s at 1 GHz. */
static inline uint64_t pulse_cycles_to_ns(uint64_t cycles, uint64_t cycles_per_sec)
{
    if (cycles_per_sec == 0u) {
        return 0u;
    }
    return (cycles / cycles_per_sec) * 1000000000ULL
         + ((cycles % cycles_per_sec) * 1000000000ULL) / cycles_per_sec;
}

#endif /* QNX_PULSE_PROTOCOL_H */
