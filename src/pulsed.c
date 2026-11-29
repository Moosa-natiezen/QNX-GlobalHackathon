/*
 * src/pulsed.c -- QNX-Pulse: /dev/pulse resource manager and /proc inspector.
 *
 * Phase 1 of QNX-Pulse. This binary has two jobs:
 *
 *   1. Own a custom resource manager at /dev/pulse. Clients submit telemetry
 *      with devctl(fd, DCMD_PULSE_EMIT, &event, sizeof event, NULL); anyone can
 *      see the current picture with `cat /dev/pulse`, which runs the io_read
 *      handler below and prints a human-readable summary.
 *
 *   2. Inspect the live system. /proc/<pid>/as is opened read-only for every
 *      numeric /proc entry, then:
 *        DCMD_PROC_INFO       -> procfs_info    (per-process thread count)
 *        DCMD_PROC_TIDSTATUS  -> procfs_status  (per-thread priority + policy)
 *      The walk stops when the process manager returns ESRCH, i.e. when there
 *      is no thread with a higher TID than the one just described.
 *
 * Modes (all verified locally in the guest, no client required):
 *   pulsed               foreground daemon: attach /dev/pulse and serve forever
 *   pulsed --once        attach, prove the namespace entry, inspect /proc, exit
 *   pulsed --self-test   no attach: /proc walk, ClockCycles/qtime math, a real
 *                        pulse round trip (ChannelCreate + ConnectAttach +
 *                        MsgDeliverEvent + MsgReceivePulse), then exit 0/1
 *
 * Build (QNX cross-compile only):
 *   source scripts/verify-env.sh
 *   make                    # -> build/pulsed
 *
 * Run (QEMU guest, as root):
 *   /data/home/root/pulsed --self-test
 *   /data/home/root/pulsed --once          # then: ls -l /dev/pulse
 *   /data/home/root/pulsed &               # then: cat /dev/pulse
 *
 * UNVERIFIED until it is actually run on QNX SDP 8.0: this file is cross-
 * compiled by qcc, never by a host toolchain (see the #error below).
 */

#ifndef _QNX_SOURCE
#define _QNX_SOURCE 1 /* QNX POSIX extensions, before any system header */
#endif

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* Fail fast if this is ever compiled by a host toolchain: a glibc binary is
 * not evidence of a QNX build, and none of the headers below would be right. */
#ifndef __QNX__
#error "pulsed must be cross-compiled for QNX Neutrino 8.0 (qcc -Vgcc_ntox86_64)."
#endif

/* QNX 8.0 include order is load-bearing, not style.
 *
 * <sys/iofunc.h> is what declares the OCB type:
 *     typedef struct _iofunc_ocb { ... off_t offset; ... } iofunc_ocb_t;
 * <sys/dispatch.h> pulls in <sys/resmgr.h>, which declares every handler in
 * resmgr_io_funcs_t with an OCB argument:
 *     int (*read)(resmgr_context_t *, io_read_t *, RESMGR_OCB_T *);
 *     int (*devctl)(resmgr_context_t *, io_devctl_t *, RESMGR_OCB_T *);
 * so resmgr.h has to see the OCB type already declared. Including the
 * dispatch/resmgr pair first (or pinning RESMGR_OCB_T before iofunc.h) makes
 * qcc 8.0 report:
 *   error: unknown type name 'iofunc_ocb_t'
 *   error: 'resmgr_io_funcs_t' has no member named 'read'   (also 'devctl')
 * -- one root cause: every member typed with RESMGR_OCB_T is discarded once
 * that type fails to parse. The QNX SDP 8.0 C Library Reference states the
 * rule for resmgr_io_funcs_t directly:
 *   "In order to correctly define RESMGR_OCB_T, #include <sys/iofunc.h>
 *    before <sys/resmgr.h>."
 */
#include <sys/iofunc.h>

/* Pin the hooks only now that iofunc_ocb_t exists (guarded, so a header that
 * already chose a different OCB type keeps it). Defining them any earlier is
 * exactly what produced "unknown type name 'iofunc_ocb_t'". */
#ifndef IOFUNC_OCB_T
#define IOFUNC_OCB_T iofunc_ocb_t
#endif
#ifndef RESMGR_OCB_T
#define RESMGR_OCB_T iofunc_ocb_t
#endif

#include <sys/dispatch.h> /* -> <sys/resmgr.h>, now with RESMGR_OCB_T known */
#include <sys/neutrino.h>
#include <sys/procfs.h>
#include <sys/stat.h>
#include <sys/syspage.h>
#include <sys/uio.h> /* SETIOV */

#include "pulse_protocol.h"

#define PULSE_RECENT_MAX    16   /* events kept for the summary tail */
#define PULSE_CLIENT_MAX    8    /* distinct pids tracked */
#define PULSE_THREAD_GUARD  1024 /* hard cap on the per-process TID walk */
#define PULSE_SELFTEST_CODE (_PULSE_CODE_MINAVAIL + 1)

/* --------------------------------------------------------------------------
 * State
 *
 * One device, one dispatch loop, one thread: plain file-scope state is enough
 * and no locking is needed. If pulsed ever goes multi-threaded, these need
 * iofunc_attr_lock()/atomic counters first.
 * ------------------------------------------------------------------------ */

typedef struct pulse_proc_snapshot {
    uint32_t processes;
    uint32_t threads;
    uint32_t threads_fifo;
    uint32_t threads_rr;
    uint32_t threads_other;
    uint32_t highest_priority;
} pulse_proc_snapshot_t;

typedef struct pulse_server {
    uint64_t cycles_per_sec;
    uint64_t started_cycles;
    uint64_t events_total;
    uint64_t event_count[PULSE_EVT_MAX + 1];
    uint64_t latency_count;
    uint64_t latency_min_ns;
    uint64_t latency_max_ns;
    uint64_t latency_sum_ns;
    uint32_t clients;
    int32_t client_pid[PULSE_CLIENT_MAX];
    pulse_event_t recent[PULSE_RECENT_MAX];
    uint32_t recent_head;  /* next slot to write */
    uint32_t recent_count; /* valid entries, saturates at PULSE_RECENT_MAX */
} pulse_server_t;

static pulse_server_t g_srv;
static iofunc_attr_t g_attr; /* the handle handed to resmgr_attach() */
static int g_verbose;

/* io_read renders into this; it is safe because the resmgr loop is single
 * threaded and dispatch_handler() copies the reply before returning. */
static char g_text[4096];

/* --------------------------------------------------------------------------
 * Small helpers
 * ------------------------------------------------------------------------ */

static uint64_t pulse_now_cycles(void)
{
    return (uint64_t)ClockCycles();
}

static uint64_t pulse_cycles_per_sec(void)
{
    return (uint64_t)SYSPAGE_ENTRY(qtime)->cycles_per_sec;
}

/* Append to a bounded buffer without ever computing len - used < 0. */
static void pulse_appendf(char *buf, size_t len, size_t *used, const char *fmt, ...)
{
    va_list ap;
    int n;

    if (*used + 1u >= len) {
        return;
    }

    va_start(ap, fmt);
    n = vsnprintf(buf + *used, len - *used, fmt, ap);
    va_end(ap);

    if (n > 0) {
        size_t next = *used + (size_t)n;
        *used = (next < len) ? next : len - 1u;
    }
}

/* --------------------------------------------------------------------------
 * /proc inspection
 * ------------------------------------------------------------------------ */

/* Walk every thread of one process with DCMD_PROC_TIDSTATUS.
 *
 * The process manager answers for the requested tid, or for the next higher
 * thread ID when that thread is gone, and returns ESRCH once there is none
 * higher - so advancing by one past the tid actually described enumerates the
 * thread table even when TIDs are sparse. */
static void pulse_probe_threads(int fd, pulse_proc_snapshot_t *snap, uint32_t num_threads)
{
    procfs_status st;
    uint32_t probe = 1u;
    uint32_t guard = num_threads + 64u;

    if (guard > PULSE_THREAD_GUARD) {
        guard = PULSE_THREAD_GUARD;
    }

    while (guard-- > 0u) {
        memset(&st, 0, sizeof st);
        st.tid = probe; /* required input: the TID to describe */

        if (devctl(fd, DCMD_PROC_TIDSTATUS, &st, sizeof st, NULL) != EOK) {
            break; /* ESRCH: no thread at or above `probe` */
        }

        switch (st.policy) {
        case SCHED_FIFO:
            snap->threads_fifo++;
            break;
        case SCHED_RR:
            snap->threads_rr++;
            break;
        default:
            snap->threads_other++;
            break;
        }

        if ((uint32_t)st.real_priority > snap->highest_priority) {
            snap->highest_priority = (uint32_t)st.real_priority;
        }

        probe = (uint32_t)st.tid + 1u;
    }
}

/* Count live processes and threads straight out of the process manager. */
static int pulse_scan_proc(pulse_proc_snapshot_t *snap)
{
    DIR *dir;
    struct dirent *de;

    memset(snap, 0, sizeof *snap);

    dir = opendir("/proc");
    if (dir == NULL) {
        if (g_verbose) {
            fprintf(stderr, "pulsed: opendir(/proc): %s\n", strerror(errno));
        }
        return -1;
    }

    while ((de = readdir(dir)) != NULL) {
        char path[64];
        procfs_info info;
        int fd;
        int n;

        /* Only per-process directories: /proc/<pid> is all digits. */
        if (!isdigit((unsigned char)de->d_name[0])) {
            continue;
        }

        n = snprintf(path, sizeof path, "/proc/%s/as", de->d_name);
        if (n <= 0 || (size_t)n >= sizeof path) {
            continue;
        }

        fd = open(path, O_RDONLY);
        if (fd == -1) {
            continue; /* the process exited between readdir() and open() */
        }

        memset(&info, 0, sizeof info);
        if (devctl(fd, DCMD_PROC_INFO, &info, sizeof info, NULL) == EOK) {
            snap->processes++;
            snap->threads += (uint32_t)info.num_threads;
            pulse_probe_threads(fd, snap, (uint32_t)info.num_threads);
        }

        close(fd);
    }

    closedir(dir);
    return 0;
}

/* --------------------------------------------------------------------------
 * Telemetry accounting
 * ------------------------------------------------------------------------ */

static void pulse_note_client(int32_t pid)
{
    uint32_t i;

    for (i = 0; i < g_srv.clients && i < PULSE_CLIENT_MAX; i++) {
        if (g_srv.client_pid[i] == pid) {
            return;
        }
    }

    if (g_srv.clients < PULSE_CLIENT_MAX) {
        g_srv.client_pid[g_srv.clients] = pid;
    }
    g_srv.clients++; /* saturating at the tracked window is fine for a counter */
}

static void pulse_note_latency(uint64_t latency_ns)
{
    if (latency_ns == 0u) {
        return;
    }

    if (g_srv.latency_count == 0u || latency_ns < g_srv.latency_min_ns) {
        g_srv.latency_min_ns = latency_ns;
    }
    if (latency_ns > g_srv.latency_max_ns) {
        g_srv.latency_max_ns = latency_ns;
    }
    g_srv.latency_sum_ns += latency_ns;
    g_srv.latency_count++;
}

/* Validate and take ownership of one submitted record. Returns an errno value. */
static int pulse_accept_event(const void *data, size_t nbytes)
{
    pulse_event_t ev;

    if (data == NULL || nbytes < sizeof ev) {
        return EINVAL;
    }

    memcpy(&ev, data, sizeof ev);
    if (ev.event_type == 0u || ev.event_type > PULSE_EVT_MAX) {
        return EINVAL;
    }

    /* The label is a fixed-width field, not a string: never trust its tail. */
    ev.label[PULSE_LABEL_MAX - 1u] = '\0';

    g_srv.events_total++;
    g_srv.event_count[ev.event_type]++;

    switch (ev.event_type) {
    case PULSE_EVT_IPC_LATENCY:
    case PULSE_EVT_DEADLINE_MISS:
    case PULSE_EVT_PRIO_INVERSION:
        pulse_note_latency(ev.latency_ns);
        break;
    default:
        break;
    }

    if (ev.pid > 0) {
        pulse_note_client(ev.pid);
    }

    g_srv.recent[g_srv.recent_head] = ev;
    g_srv.recent_head = (g_srv.recent_head + 1u) % PULSE_RECENT_MAX;
    if (g_srv.recent_count < PULSE_RECENT_MAX) {
        g_srv.recent_count++;
    }

    if (g_verbose) {
        char lat[32];
        pulse_format_latency(lat, sizeof lat, ev.latency_ns);
        fprintf(stderr, "pulsed: %s pid=%d tid=%d prio=%u %s %s (%s)\n",
                pulse_event_type_name(ev.event_type), (int)ev.pid, (int)ev.tid,
                (unsigned)ev.priority, pulse_policy_name(ev.policy), lat, ev.label);
    }

    return EOK;
}

static void pulse_fill_summary(pulse_summary_t *out)
{
    memset(out, 0, sizeof *out);

    out->version = PULSE_PROTOCOL_VERSION;
    out->clients = g_srv.clients;
    out->events_total = (uint32_t)g_srv.events_total;
    out->latency_samples = (uint32_t)g_srv.latency_count;
    out->latency_min_ns = g_srv.latency_min_ns;
    out->latency_max_ns = g_srv.latency_max_ns;
    out->latency_sum_ns = g_srv.latency_sum_ns;
    out->uptime_ns = pulse_cycles_to_ns(pulse_now_cycles() - g_srv.started_cycles,
                                        g_srv.cycles_per_sec);

    {
        uint32_t i;
        for (i = 1; i <= PULSE_EVT_MAX; i++) {
            out->event_count[i] = (uint32_t)g_srv.event_count[i];
        }
    }
}

/* Render the summary a human can read with `cat /dev/pulse`. */
static void pulse_format_summary(char *buf, size_t len, size_t *used)
{
    pulse_proc_snapshot_t snap;
    uint64_t uptime_ns;
    uint64_t mean_ns = 0u;
    char lat_min[32];
    char lat_mean[32];
    char lat_max[32];
    uint32_t i;

    *used = 0;
    if (len == 0u) {
        return;
    }
    buf[0] = '\0';

    if (pulse_scan_proc(&snap) != 0) {
        memset(&snap, 0, sizeof snap);
    }

    uptime_ns = pulse_cycles_to_ns(pulse_now_cycles() - g_srv.started_cycles,
                                   g_srv.cycles_per_sec);
    if (g_srv.latency_count > 0u) {
        mean_ns = g_srv.latency_sum_ns / g_srv.latency_count;
    }

    pulse_format_latency(lat_min, sizeof lat_min, g_srv.latency_min_ns);
    pulse_format_latency(lat_mean, sizeof lat_mean, mean_ns);
    pulse_format_latency(lat_max, sizeof lat_max, g_srv.latency_max_ns);

    pulse_appendf(buf, len, used, "QNX-Pulse -- /dev/pulse telemetry\n");
    pulse_appendf(buf, len, used, "  device    : %s (pulsed pid %d)\n",
                  PULSE_DEV_PATH, (int)getpid());
    pulse_appendf(buf, len, used, "  uptime    : %llu.%09llu s  (ClockCycles @ %llu Hz)\n",
                  (unsigned long long)(uptime_ns / 1000000000ULL),
                  (unsigned long long)(uptime_ns % 1000000000ULL),
                  (unsigned long long)g_srv.cycles_per_sec);
    pulse_appendf(buf, len, used,
                  "  /proc     : %u processes, %u threads "
                  "(fifo %u, rr %u, other %u, max prio %u)\n",
                  (unsigned)snap.processes, (unsigned)snap.threads,
                  (unsigned)snap.threads_fifo, (unsigned)snap.threads_rr,
                  (unsigned)snap.threads_other, (unsigned)snap.highest_priority);
    pulse_appendf(buf, len, used,
                  "  events    : %llu total (heartbeat %llu, ipc_latency %llu, "
                  "deadline_miss %llu, prio_inversion %llu, client_exit %llu)\n",
                  (unsigned long long)g_srv.events_total,
                  (unsigned long long)g_srv.event_count[PULSE_EVT_HEARTBEAT],
                  (unsigned long long)g_srv.event_count[PULSE_EVT_IPC_LATENCY],
                  (unsigned long long)g_srv.event_count[PULSE_EVT_DEADLINE_MISS],
                  (unsigned long long)g_srv.event_count[PULSE_EVT_PRIO_INVERSION],
                  (unsigned long long)g_srv.event_count[PULSE_EVT_CLIENT_EXIT]);
    pulse_appendf(buf, len, used, "  clients   : %u distinct pid\n", (unsigned)g_srv.clients);
    pulse_appendf(buf, len, used, "  latency   : min %s  mean %s  max %s  (%llu samples)\n",
                  lat_min, lat_mean, lat_max,
                  (unsigned long long)g_srv.latency_count);

    if (g_srv.recent_count == 0u) {
        pulse_appendf(buf, len, used, "  recent    : none yet\n");
        return;
    }

    pulse_appendf(buf, len, used, "  recent    : (oldest first)\n");
    for (i = 0; i < g_srv.recent_count; i++) {
        uint32_t slot = (g_srv.recent_head + PULSE_RECENT_MAX - g_srv.recent_count + i)
                        % PULSE_RECENT_MAX;
        const pulse_event_t *ev = &g_srv.recent[slot];
        char lat[32];

        pulse_format_latency(lat, sizeof lat, ev->latency_ns);
        pulse_appendf(buf, len, used,
                      "    pid %-6d tid %-4d prio %-3u %-5s %-14s %10s  \"%s\"\n",
                      (int)ev->pid, (int)ev->tid, (unsigned)ev->priority,
                      pulse_policy_name(ev->policy),
                      pulse_event_type_name(ev->event_type), lat, ev->label);
    }
}

/* --------------------------------------------------------------------------
 * Resource manager handlers
 * ------------------------------------------------------------------------ */

static int pulse_io_read(resmgr_context_t *ctp, io_read_t *msg, RESMGR_OCB_T *ocb)
{
    /* The dispatch layer hands back whatever RESMGR_OCB_T is; the explicit
     * cast keeps this correct even if a future build forgets the define. */
    iofunc_ocb_t *iocb = (iofunc_ocb_t *)ocb;
    size_t used = 0;
    size_t off;
    size_t nbytes;
    int status;

    if ((status = iofunc_read_verify(ctp, msg, ocb, NULL)) != EOK) {
        return status;
    }

    /* Pulses and other extended types are not part of this interface. */
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) {
        return ENOSYS;
    }

    pulse_format_summary(g_text, sizeof g_text, &used);
    off = (iocb->offset > 0) ? (size_t)iocb->offset : 0u;

    if (off >= used) {
        _IO_SET_READ_NBYTES(ctp, 0);
        return _RESMGR_NPARTS(0);
    }

    nbytes = used - off;
    if (nbytes > (size_t)msg->i.nbytes) {
        nbytes = (size_t)msg->i.nbytes;
    }
    if (nbytes == 0u) {
        _IO_SET_READ_NBYTES(ctp, 0);
        return _RESMGR_NPARTS(0);
    }

    SETIOV(ctp->iov, g_text + off, nbytes);
    _IO_SET_READ_NBYTES(ctp, (int)nbytes);
    iocb->offset += (off_t)nbytes;

    return _RESMGR_NPARTS(1);
}

static int pulse_io_devctl(resmgr_context_t *ctp, io_devctl_t *msg, RESMGR_OCB_T *ocb)
{
    iofunc_ocb_t *iocb = (iofunc_ocb_t *)ocb; /* see pulse_io_read() */
    int status;

    /* Let iofunc handle the standard DCMD_ALL_* commands; it returns
     * _RESMGR_DEFAULT for anything that belongs to us. */
    if ((status = iofunc_devctl_default(ctp, msg, iocb)) != _RESMGR_DEFAULT) {
        return status;
    }

    switch (msg->i.dcmd) {
    case DCMD_PULSE_EMIT:
        status = pulse_accept_event(_DEVCTL_DATA(msg->i), msg->i.nbytes);
        break;

    case DCMD_PULSE_SNAPSHOT:
        if (msg->i.nbytes < sizeof(pulse_summary_t)) {
            status = EINVAL; /* never truncate counters silently */
            break;
        }

        /* Clear the reply header first, then write the payload right behind it:
         * the reply buffer is ctp->msg, which stays alive until MsgReply(). */
        memset(&msg->o, 0, sizeof msg->o);
        msg->o.ret_val = EOK;
        msg->o.nbytes = (uint32_t)sizeof(pulse_summary_t);
        pulse_fill_summary((pulse_summary_t *)_DEVCTL_DATA(msg->o));
        return _RESMGR_PTR(ctp, &msg->o, sizeof msg->o + sizeof(pulse_summary_t));

    default:
        status = ENOTTY; /* unknown device command */
        break;
    }

    memset(&msg->o, 0, sizeof msg->o);
    msg->o.ret_val = status;
    return _RESMGR_PTR(ctp, &msg->o, sizeof msg->o);
}

/* --------------------------------------------------------------------------
 * Serving
 * ------------------------------------------------------------------------ */

static void pulse_print_snapshot(void)
{
    size_t used = 0;

    pulse_format_summary(g_text, sizeof g_text, &used);
    fputs(g_text, stdout);
    fflush(stdout);
}

static int pulse_serve(int once)
{
    dispatch_t *dpp;
    dispatch_context_t *ctp;
    resmgr_attr_t rattr;
    resmgr_connect_funcs_t connect_funcs;
    resmgr_io_funcs_t io_funcs;
    int id;

    dpp = dispatch_create();
    if (dpp == NULL) {
        perror("dispatch_create");
        return EXIT_FAILURE;
    }

    memset(&rattr, 0, sizeof rattr);
    rattr.nparts_max = 1;
    rattr.msg_max_size = 2048;

    /* Start from the iofunc defaults, then take over read and devctl. */
    iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &connect_funcs,
                     _RESMGR_IO_NFUNCS, &io_funcs);
    iofunc_attr_init(&g_attr, S_IFCHR | 0666, NULL, NULL);
    io_funcs.read = pulse_io_read;
    io_funcs.devctl = pulse_io_devctl;

    id = resmgr_attach(dpp, &rattr, PULSE_DEV_PATH, _FTYPE_ANY, 0,
                       &connect_funcs, &io_funcs, &g_attr);
    if (id == -1) {
        perror("resmgr_attach(" PULSE_DEV_PATH ")");
        dispatch_destroy(dpp);
        return EXIT_FAILURE;
    }

    ctp = dispatch_context_alloc(dpp);
    if (ctp == NULL) {
        perror("dispatch_context_alloc");
        resmgr_detach(dpp, id, 0);
        dispatch_destroy(dpp);
        return EXIT_FAILURE;
    }

    printf("pulsed: %s attached (pid %d, clock %llu Hz)\n",
           PULSE_DEV_PATH, (int)getpid(),
           (unsigned long long)g_srv.cycles_per_sec);
    pulse_print_snapshot();

    if (once) {
        /* Verification mode: the namespace entry is live while we hold it, so
         * another shell can `ls -l /dev/pulse` during this window. No message
         * loop runs, so no client can be served - that is deliberate. */
        printf("pulsed: holding the namespace entry for 1 s (ls -l %s), then exiting\n",
               PULSE_DEV_PATH);
        fflush(stdout);
        sleep(1);

        if (resmgr_detach(dpp, id, 0) == -1) {
            perror("resmgr_detach");
        }
        dispatch_destroy(dpp);
        printf("pulsed: detached, exiting\n");
        return EXIT_SUCCESS;
    }

    printf("pulsed: serving; press Ctrl-C to stop, `cat %s` to read the summary\n",
           PULSE_DEV_PATH);
    fflush(stdout);

    for (;;) {
        ctp = dispatch_block(ctp);
        if (ctp == NULL) {
            perror("dispatch_block");
            resmgr_detach(dpp, id, 0);
            dispatch_destroy(dpp);
            return EXIT_FAILURE;
        }
        dispatch_handler(ctp);
    }
}

/* --------------------------------------------------------------------------
 * --self-test: everything that can be proven without a second process
 * ------------------------------------------------------------------------ */

static int pulse_check_proc(void)
{
    pulse_proc_snapshot_t snap;

    if (pulse_scan_proc(&snap) != 0) {
        printf("  /proc     : FAILED (cannot open /proc)\n");
        return 1;
    }

    printf("  /proc     : %u processes, %u threads (fifo %u, rr %u, other %u, max prio %u)\n",
           (unsigned)snap.processes, (unsigned)snap.threads,
           (unsigned)snap.threads_fifo, (unsigned)snap.threads_rr,
           (unsigned)snap.threads_other, (unsigned)snap.highest_priority);

    if (snap.processes == 0u || snap.threads == 0u) {
        printf("  /proc     : FAILED (process manager returned nothing)\n");
        return 1;
    }
    return 0;
}

static int pulse_check_clock(void)
{
    uint64_t t0 = pulse_now_cycles();
    uint64_t elapsed;
    uint64_t ns;

    delay(50); /* QNX millisecond delay */

    elapsed = pulse_now_cycles() - t0;
    ns = pulse_cycles_to_ns(elapsed, g_srv.cycles_per_sec);

    printf("  clock     : delay(50) took %llu cycles = %llu ns\n",
           (unsigned long long)elapsed, (unsigned long long)ns);

    /* Wide tolerance: this runs under QEMU and only proves the conversion is
     * in the right ballpark, not that the timer is precise. */
    if (ns < 40000000u || ns > 500000000u) {
        printf("  clock     : FAILED (expected 40-500 ms)\n");
        return 1;
    }
    return 0;
}

static int pulse_check_pulse(void)
{
    struct sigevent ev;
    struct _pulse pulse;
    int chid;
    int coid;
    int failures = 0;

    chid = ChannelCreate(0);
    if (chid == -1) {
        perror("ChannelCreate");
        return 1;
    }

    coid = ConnectAttach(0, 0, chid, _NTO_SIDE_CHANNEL, 0);
    if (coid == -1) {
        perror("ConnectAttach");
        ChannelDestroy(chid);
        return 1;
    }

    memset(&ev, 0, sizeof ev);
    SIGEV_PULSE_INIT(&ev, coid, SIGEV_PULSE_PRIO_INHERIT, PULSE_SELFTEST_CODE, 42);

    if (MsgDeliverEvent(0, &ev) == -1) {
        perror("MsgDeliverEvent");
        failures++;
    } else {
        memset(&pulse, 0, sizeof pulse);
        if (MsgReceivePulse(chid, &pulse, sizeof pulse, NULL) == -1) {
            perror("MsgReceivePulse");
            failures++;
        } else if (pulse.code != PULSE_SELFTEST_CODE || pulse.value.sival_int != 42) {
            printf("  pulse     : FAILED (code %d value %d)\n",
                   (int)pulse.code, (int)pulse.value.sival_int);
            failures++;
        } else {
            printf("  pulse     : code %d value %d (ok)\n",
                   (int)pulse.code, (int)pulse.value.sival_int);
        }
    }

    ConnectDetach(coid);
    ChannelDestroy(chid);
    return failures;
}

static int pulse_self_test(void)
{
    pulse_event_t ev;
    int failures = 0;

    printf("pulsed --self-test (protocol v%u, event %u B, summary %u B)\n",
           (unsigned)PULSE_PROTOCOL_VERSION,
           (unsigned)sizeof(pulse_event_t), (unsigned)sizeof(pulse_summary_t));

    failures += pulse_check_proc();
    failures += pulse_check_clock();
    failures += pulse_check_pulse();

    /* The accounting path a real client drives through DCMD_PULSE_EMIT. */
    memset(&ev, 0, sizeof ev);
    ev.timestamp_cycles = pulse_now_cycles();
    ev.latency_ns = 1234u;
    ev.pid = getpid();
    ev.tid = (int32_t)pthread_self();
    ev.priority = 10;
    ev.policy = PULSE_POLICY_OTHER;
    ev.event_type = (uint16_t)PULSE_EVT_IPC_LATENCY;
    strncpy(ev.label, "selftest", sizeof ev.label - 1u);

    if (pulse_accept_event(&ev, sizeof ev) != EOK) {
        printf("  accounting: FAILED (event rejected)\n");
        failures++;
    } else {
        printf("  accounting: %llu event(s), latency min %llu ns, max %llu ns\n",
               (unsigned long long)g_srv.events_total,
               (unsigned long long)g_srv.latency_min_ns,
               (unsigned long long)g_srv.latency_max_ns);
    }

    printf("\nRESULT: %s\n",
           failures == 0 ? "OK -- /proc, ClockCycles and pulse paths work"
                         : "FAILED -- see the lines marked FAILED");
    return failures == 0;
}

/* --------------------------------------------------------------------------
 * Entry point
 * ------------------------------------------------------------------------ */

static void pulse_usage(void)
{
    printf("usage: pulsed [--once | --self-test] [-v|--verbose] [-h|--help]\n"
           "\n"
           "  (no flags)   attach %s and serve until killed\n"
           "  --once       attach, print the namespace + /proc snapshot, exit\n"
           "  --self-test  no attach: /proc, clock and pulse checks, exit 0/1\n"
           "  -v           log every accepted event to stderr\n",
           PULSE_DEV_PATH);
}

int main(int argc, char **argv)
{
    int once = 0;
    int self_test = 0;
    int i;

    for (i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--once") == 0) {
            once = 1;
        } else if (strcmp(argv[i], "--self-test") == 0) {
            self_test = 1;
        } else if (strcmp(argv[i], "-v") == 0 || strcmp(argv[i], "--verbose") == 0) {
            g_verbose = 1;
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            pulse_usage();
            return EXIT_SUCCESS;
        } else {
            fprintf(stderr, "pulsed: unknown argument: %s\n", argv[i]);
            pulse_usage();
            return 2;
        }
    }

    if (once && self_test) {
        fprintf(stderr, "pulsed: --once and --self-test are mutually exclusive\n");
        return 2;
    }

    memset(&g_srv, 0, sizeof g_srv);
    g_srv.cycles_per_sec = pulse_cycles_per_sec();
    g_srv.started_cycles = pulse_now_cycles();
    if (g_srv.cycles_per_sec == 0u) {
        fprintf(stderr, "pulsed: SYSPAGE_ENTRY(qtime)->cycles_per_sec is 0\n");
        return EXIT_FAILURE;
    }

    if (self_test) {
        return pulse_self_test() ? EXIT_SUCCESS : EXIT_FAILURE;
    }

    return pulse_serve(once);
}
