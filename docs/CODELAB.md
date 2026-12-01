# Hands-On QNX Neutrino 8.0: Microkernel Telemetry & Resource Managers

Build a real `/dev/pulse` resource manager, measure `SCHED_FIFO` wake-up jitter with the
CPU cycle counter, read live thread priorities out of `/proc`, and attribute a killed
client to an exact PID — all inside a QNX 8.0 guest on QEMU `x86_64`.

> **Track:** QNX Global Hackathon — **Best Codelab** (companion to the
> **Developer Tooling & Host Tools** submission QNX-Pulse)
> **Target:** QNX Neutrino RTOS **8.0**, `x86_64`, `qcc -Vgcc_ntox86_64`
> **Language:** C (gnu11), no third-party runtime dependencies
> **Time:** ~90 minutes end to end; ~15 minutes if you only want the demo running
> **Verified on:** QNX Neutrino **8.0.0** (`x86pc` `x86_64`) under QEMU, `2.43 GHz`
> cycle counter, `114` live kernel threads — see [`evidence/`](evidence/)

Every command below is copy-pasteable and states its working directory. Nothing in this
codelab needs SSH, a network service in the guest, or a browser.

---

## What you are building

| Checkpoint | You prove | QNX mechanism |
| ---------- | --------- | ------------- |
| 0 | The SDK really produces QNX binaries | `qcc -Vgcc_ntox86_64`, `file` |
| 1 | A device appears in the process manager namespace | `dispatch_create`, `resmgr_attach`, `iofunc_attr_init`, `io_read` |
| 2 | You can measure real nanoseconds on a microkernel | `ClockCycles()`, `SYSPAGE_ENTRY(qtime)`, `clock_nanosleep(TIMER_ABSTIME)` |
| 3 | You can read the scheduler without shelling out | `/proc/<pid>/as`, `DCMD_PROC_INFO`, `DCMD_PROC_TIDSTATUS` |
| 4 | The kernel tells you which client died | extended OCB, `iofunc_mount_t.funcs`, `io_funcs.close_ocb` |
| 5 | The whole loop survives a `SIGKILL`ed client | `pulse_stress`, `cat /dev/pulse`, SSE cockpit on `:8080` |

The finished system looks like this:

```
                QNX Neutrino 8.0 guest (x86_64, QEMU)
 +--------------------------+          +--------------------------------------+
 | pulse_stress             |          | pulsed                               |
 |  SCHED_FIFO measurement  | devctl() |  /dev/pulse   <- resmgr_attach()     |
 |  ClockCycles() -> ns     | -------> |    io_devctl() -> DCMD_PULSE_EMIT    |
 |  heartbeat / latency /   |          |    io_read()   -> `cat /dev/pulse`   |
 |  deadline_miss / exit    |          |  /proc walk -> DCMD_PROC_TIDSTATUS   |
 +--------------------------+          |  HTTP + SSE on :8080 (UI in-binary)  |
                                       +------------------+-------------------+
                                                          |
 host browser  <======== QEMU hostfwd tcp::8080-:8080 ====+
```

Repository map for this codelab:

```
include/pulse_protocol.h   shared wire format + devctl commands
src/pulsed.c               the resource manager, /proc inspector, HTTP/SSE cockpit
src/pulse_stress.c         the SCHED_FIFO client and fault injector
web/index.html             cockpit UI, compiled into pulsed at build time
scripts/                   env check, image build, QEMU launcher, payload packer
docs/CODELAB.md            this file
docs/evidence/             captured 8.0.0 run record
```

---

## Part 0 — Prerequisites & environment setup

### 0.1 What you need

| Item | Version / note |
| ---- | -------------- |
| QNX SDP | **8.0** (QNX Everywhere or the developer portal). 7.x APIs differ; do not follow along on 7.x |
| Host OS | Linux, macOS, WSL, or Windows with the Windows SDP + GNU make |
| Emulator | `qemu-system-x86_64` (any recent release) |
| Disk | ~4 GB for the target image; images are **never** committed |
| Make | GNU make; the repo's `Makefile` selects POSIX or `cmd.exe` recipes automatically |

Install the host tools once:

```bash
# Linux (Debian/Ubuntu) — from any directory
sudo apt install -y qemu-system-x86 make python3
```

### 0.2 Source the SDK and prove the compiler is the QNX one

```bash
# from the repository root
export QNX_SDP_DIR="${QNX_SDP_DIR:-$HOME/qnx800}"
source "$QNX_SDP_DIR/qnxsdp-env.sh"

echo "$QNX_TARGET | $QNX_HOST | $QNX_SDP_VERSION"
qcc -V                       # lists the installed variants; look for gcc_ntox86_64
qcc -Vgcc_ntox86_64 -dumpversion
```

The repo ships a stricter check, which also finds the SDK when it is not at `~/qnx800`:

```bash
# from the repository root
./scripts/verify-env.sh --strict
# expect: "== READY: QNX SDP 8.0 cross-build environment verified =="
```

If it fails with `[FAIL] QNX SDP 8.0 not found`, point `QNX_SDP_ROOT` at the directory
that **contains** `qnxsdp-env.sh` and run it again.

### 0.3 Why `-cpu max`

QNX 8.0 `x86_64` stalls in QEMU when the CPU model is the legacy default `qemu64`: the
boot loader prints `QNX v1.2d Boot Loader: qnx_sdp.ifs ...` and then nothing, because the
serial console is never initialized. `scripts/run-qemu.sh` therefore defaults to
`QNX_QEMU_CPU=max`:

```bash
# from the repository root — prints the exact command line, boots nothing
./scripts/run-qemu.sh -n
```

Use `--cpu max` explicitly if you launch QEMU yourself.

### 0.4 Build a QNX 8.0 target image with `mkqnximage`

You do not need the 20 GB desktop package. `mkqnximage` assembles a bootable image from
the SDP's own runtime components:

```bash
# from the repository root
./scripts/build-qnx-image.sh            # -> images/qnx800-x86_64.vmdk + its extents
# or, if you prefer the raw tool (needs an empty directory):
#   mkdir -p ~/qnx-vm && cd ~/qnx-vm
#   mkqnximage --type=qemu --arch=x86_64 --build
```

`mkqnximage --type=qemu` writes a VMDK **descriptor** plus a flat extent file. Both must
travel together or QEMU fails with `Could not open '.../disk-qemu': No such file or
directory`; the helper script copies them as a pair (`--clean` rebuilds from scratch and
wipes the guest's `/data`).

### 0.5 Build, package, boot — the zero-SSH loop

The guest gets its binaries on a **second raw IDE disk**, not over the network. `make
package` writes `build/payload.tar` with every member mode `0755`, and `run-qemu.sh`
attaches it as `index=1`, which the guest sees as `/dev/hd1`:

```bash
# from the repository root
source "$QNX_SDP_DIR/qnxsdp-env.sh"
make                    # -> build/hello_qnx, build/pulsed, build/pulse_stress
make package            # -> build/payload.tar (members are already 0755)
file build/pulsed       # expect: ELF 64-bit LSB ... for QNX Neutrino
```

Then boot. Keep this terminal for the guest console (`Ctrl-A` then `X` quits QEMU):

```bash
# from the repository root
./scripts/run-qemu.sh
```

QEMU forwards `tcp::8080-:8080` (cockpit) and `tcp::2222-:22` (optional SSH) to the guest.

> **Port 8000 is taken.** QNX 8.0 images start `qconn` on `:8000` by default, so the
> cockpit defaults to **8080**. Nothing in this codelab needs `qconn`; leave it alone
> rather than killing it.

In the guest console, deploy from `/dev/hd1`:

```bash
# QNX guest, root shell
mkdir -p /data/home/root
tar -xf /dev/hd1 -C /data/home/root
ls -l /data/home/root
```

**Checkpoint 0 — pass when:** `file build/pulsed` says *for QNX Neutrino*, and
`/data/home/root` contains executable `pulsed` and `pulse_stress`.

---

## Part 1 — Building a QNX resource manager (`/dev/pulse`)

A resource manager is a process that owns a name in the process manager's namespace and
answers POSIX messages sent to it. That is the whole trick: any client that can `open()`
`/dev/pulse` gets the kernel's message-passing machinery pointed at your handlers.

### 1.1 The five calls that make a device

| Call | What it does |
| ---- | ------------ |
| `dispatch_create()` | allocates the dispatch handle that owns the channel and the block/handler loop |
| `dispatch_context_alloc()` | allocates the per-iteration context (`ctp`) the blocking call fills in |
| `iofunc_func_init()` | pre-fills `resmgr_connect_funcs_t` + `resmgr_io_funcs_t` with the iofunc defaults, so you only override what you need |
| `iofunc_attr_init()` | creates the `iofunc_attr_t` (the inode-like attributes: mode, owner, mount point) |
| `resmgr_attach()` | publishes the path, hands QNX your two function tables and your attribute |
| `dispatch_block()` / `dispatch_handler()` | sleep on the channel, then run the handler the message selected |

### 1.2 The actual wiring

From `src/pulsed.c` (`pulse_serve()`), trimmed to the essential lines:

```c
dispatch_t *dpp = dispatch_create();
resmgr_attr_t rattr;
resmgr_connect_funcs_t connect_funcs;
resmgr_io_funcs_t io_funcs;

memset(&rattr, 0, sizeof rattr);
rattr.nparts_max  = 1;
rattr.msg_max_size = 2048;          /* biggest message we accept */

iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &connect_funcs,
                 _RESMGR_IO_NFUNCS, &io_funcs);
iofunc_attr_init(&g_attr, S_IFCHR | 0666, NULL, NULL);

io_funcs.read      = pulse_io_read;        /* `cat /dev/pulse` */
io_funcs.devctl    = pulse_io_devctl;      /* DCMD_PULSE_EMIT / _SNAPSHOT */
io_funcs.close_ocb = pulse_io_close_ocb;   /* Part 4: who died */

id = resmgr_attach(dpp, &rattr, "/dev/pulse", _FTYPE_ANY, 0,
                   &connect_funcs, &io_funcs, &g_attr);
if (id == -1) { perror("resmgr_attach"); return EXIT_FAILURE; }

dispatch_context_t *ctp = dispatch_context_alloc(dpp);
for (;;) {
    ctp = dispatch_block(ctp);      /* sleeps in the kernel */
    dispatch_handler(ctp);          /* runs read/devctl/close for you */
}
```

Three details that bite people:

1. **`msg_max_size` is the real contract.** A `devctl()` whose payload is larger is
   rejected by the library before your handler runs. `include/pulse_protocol.h` fails the
   *build* if `pulse_event_t` ever grows past that budget.
2. **`_FTYPE_ANY`** lets the same path serve both `open()` and `devctl()` without
   splitting the namespace.
3. **The attribute must outlive `resmgr_attach()`.** `g_attr` is file-scope in `pulsed`
   for exactly that reason; a stack-allocated `iofunc_attr_t` is a use-after-return.

### 1.3 `io_read()` — the human-readable view

`cat /dev/pulse` is not a special tool. It is `open()` + `read()`, which lands in your
`io_read` handler. The handler formats a summary into a static buffer, respects the
client's file offset, and replies with one IOV:

```c
static int pulse_io_read(resmgr_context_t *ctp, io_read_t *msg, RESMGR_OCB_T *ocb)
{
    iofunc_ocb_t *iocb = (iofunc_ocb_t *)ocb;
    size_t used = 0, off, nbytes;
    int status;

    if ((status = iofunc_read_verify(ctp, msg, ocb, NULL)) != EOK)
        return status;
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE)
        return ENOSYS;                       /* pulses are not part of this API */

    pulse_format_summary(g_text, sizeof g_text, &used);   /* the text you see */

    off = (iocb->offset > 0) ? (size_t)iocb->offset : 0u;
    if (off >= used) { _IO_SET_READ_NBYTES(ctp, 0); return _RESMGR_NPARTS(0); }

    nbytes = used - off;
    if (nbytes > (size_t)msg->i.nbytes) nbytes = (size_t)msg->i.nbytes;

    SETIOV(ctp->iov, g_text + off, nbytes);
    _IO_SET_READ_NBYTES(ctp, (int)nbytes);
    iocb->offset += (off_t)nbytes;
    return _RESMGR_NPARTS(1);
}
```

`iocb->offset` is what makes `cat` work: `cat` reads in 4 KB chunks until a read returns
zero, so a handler that always answers with the whole buffer loops forever. Clamping by
`off` and advancing `iocb->offset` is the fix.

### 1.4 Ingesting a record: `devctl()`, not `write()`

`resmgr_io_funcs_t` also has a `write` member, and a `write(fd, &ev, sizeof ev)` ingestion
path works fine for a device that only ever takes one struct. **This project uses
`devctl()` instead**, and that choice is worth understanding:

| | `write()` / `io_write()` | `devctl()` / `io_devctl()` |
| --- | --- | --- |
| Framing | you own it; a short write is legal and you must handle partial records | the library guarantees the whole payload arrived |
| Command space | one channel | `dcmd` gives you `EMIT`, `SNAPSHOT`, and room for more |
| Errors | `errno` from `write` only | `ret_val` in the reply *and* `errno` on the client |
| Reply data | none | `_RESMGR_PTR` / `_DEVCTL_DATA(msg->o)` carries a struct back |

The server side is a `switch` on the command. `__DIOT`/`__DIOF` in the shared header encode
direction and payload size so both sides cannot drift:

```c
switch (msg->i.dcmd) {
case DCMD_PULSE_EMIT:
    pulse_ocb_touch(ctp, ocb);                       /* Part 4 bookkeeping */
    status = pulse_accept_event(_DEVCTL_DATA(msg->i), msg->i.nbytes,
                                (pulse_client_ocb_t *)ocb);
    break;

case DCMD_PULSE_SNAPSHOT:
    if (msg->i.nbytes < sizeof(pulse_summary_t)) { status = EINVAL; break; }
    memset(&msg->o, 0, sizeof msg->o);
    msg->o.ret_val = EOK;
    msg->o.nbytes  = (uint32_t)sizeof(pulse_summary_t);
    pulse_fill_summary((pulse_summary_t *)_DEVCTL_DATA(msg->o));
    return _RESMGR_PTR(ctp, &msg->o, sizeof msg->o + sizeof(pulse_summary_t));

default:
    status = ENOTTY;                                 /* unknown device command */
}
memset(&msg->o, 0, sizeof msg->o);
msg->o.ret_val = status;
return _RESMGR_PTR(ctp, &msg->o, sizeof msg->o);
```

The client side is a single call — no `ConnectAttach`, no `MsgSend` by hand:

```c
pulse_event_t ev;
memset(&ev, 0, sizeof ev);
ev.timestamp_cycles = (uint64_t)ClockCycles();
ev.event_type = PULSE_EVT_HEARTBEAT;
ev.pid = getpid();
ev.priority = 20;
ev.policy = PULSE_POLICY_FIFO;

if (devctl(fd, DCMD_PULSE_EMIT, &ev, sizeof ev, NULL) != EOK)
    fprintf(stderr, "devctl: %s\n", strerror(errno));
```

> **Exercise (optional, not part of this repo's path).** Add a `write` handler and compare:
>
> ```c
> static int pulse_io_write(resmgr_context_t *ctp, io_write_t *msg, RESMGR_OCB_T *ocb)
> {
>     int nbytes = _IO_WRITE_GET_NBYTES(msg);
>     if (nbytes != (int)sizeof(pulse_event_t)) {
>         _IO_SET_WRITE_NBYTES(ctp, 0);
>         return EINVAL;               /* refuse a partial record, never split one */
>     }
>     if (pulse_accept_event(_IO_WRITE_PREV(msg), (size_t)nbytes,
>                            (pulse_client_ocb_t *)ocb) != EOK) {
>         _IO_SET_WRITE_NBYTES(ctp, 0);
>         return EINVAL;
>     }
>     _IO_SET_WRITE_NBYTES(ctp, nbytes);
>     return EOK;
> }
> /* then: io_funcs.write = pulse_io_write; */
> ```
>
> `_IO_WRITE_PREV(msg)` walks back over the write header to the payload; this is the one
> place where `write` is *easier* to get subtly wrong than `devctl`.

### 1.5 The include-order trap (QNX 8.0)

`resmgr_io_funcs_t` declares every handler with a `RESMGR_OCB_T *` argument, and that type
comes from `<sys/iofunc.h>`. Include `<sys/dispatch.h>` (which pulls in `<sys/resmgr.h>`)
first and `qcc` 8.0 reports:

```
error: unknown type name 'iofunc_ocb_t'
error: 'resmgr_io_funcs_t' has no member named 'read'    (also 'devctl', 'close_ocb')
```

One failed type discards every member typed with it, which is why the error looks like five
problems. `src/pulsed.c` pins the order explicitly:

```c
#include <sys/iofunc.h>     /* declares iofunc_ocb_t */
#ifndef RESMGR_OCB_T
#define RESMGR_OCB_T iofunc_ocb_t
#endif
#include <sys/dispatch.h>   /* -> <sys/resmgr.h>, now with RESMGR_OCB_T known */
```

Link `pulsed` with `-lsocket` if you keep the cockpit, and with nothing else — the resmgr
library is in libc.

**Checkpoint 1 — pass when**, in the guest:

```bash
# QNX guest
/data/home/root/pulsed --once &      # attaches, prints a snapshot, exits after 1 s
ls -l /dev/pulse                     # while it is alive: crw-rw-rw- ... /dev/pulse
```

`ls` reporting `crw-rw-rw-` is proof the character device exists in the process manager
namespace, not that a file was created: there is no backing file anywhere on disk.

---

## Part 2 — Hardware-cycle nanosecond timing

### 2.1 Two numbers, one clock

QNX exposes the CPU's timestamp counter directly: `ClockCycles()` is a register read, not a
syscall, so it costs tens of cycles instead of microseconds. To turn its deltas into
nanoseconds you need the frequency, which the kernel publishes in the system page:

```c
uint64_t cycles = (uint64_t)ClockCycles();
uint64_t hz     = (uint64_t)SYSPAGE_ENTRY(qtime)->cycles_per_sec;
```

On the verified QEMU guest `hz` is **2 430 000 000** (2.43 GHz): one cycle is ~0.41 ns, and
a 1 kHz period (1000 µs) is 2 430 000 cycles.

### 2.2 The conversion, and the overflow that eats it

The naive form `cycles * 1000000000ULL / hz` overflows `uint64_t` after about 18 seconds at
1 GHz. Split whole seconds from the remainder first (`include/pulse_protocol.h`):

```c
static inline uint64_t pulse_cycles_to_ns(uint64_t cycles, uint64_t cycles_per_sec)
{
    if (cycles_per_sec == 0u) return 0u;
    return (cycles / cycles_per_sec) * 1000000000ULL
         + ((cycles % cycles_per_sec) * 1000000000ULL) / cycles_per_sec;
}
```

The remainder term is always `< hz`, so `remainder * 1e9` stays under 1.8e19.

### 2.3 Absolute deadlines, or you measure your own sleep

`clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL)` sleeps until a point on the
timeline. Sleeping *for* a period (`0, &rel`) re-arms from the moment the thread actually
ran, so every late wake-up is added to the next deadline and the run silently drifts. The
measurement thread advances the previous deadline by exactly one period:

```c
next.tv_nsec += (long)(period_ns % 1000000000ULL);
next.tv_sec  += (time_t)(period_ns / 1000000000ULL);
while (next.tv_nsec >= 1000000000L) { next.tv_nsec -= 1000000000L; next.tv_sec += 1; }

if (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL) != 0)
    break;                                   /* the process is going away */

observed = (uint64_t)ClockCycles();
expected = start + period_cycles * (uint64_t)(i + 1u);
delta    = (int64_t)(observed - expected);   /* signed lateness, in cycles */
jitter   = (delta >= 0) ? delta : -delta;    /* magnitude, in cycles */
```

`period_cycles` is rounded **up**, so a deadline never lands fractionally before the wake-up
the kernel actually scheduled.

### 2.4 The thread has to ask for `SCHED_FIFO`

A thread inherits its creator's policy by default, so `pthread_attr_setschedpolicy()` alone
does nothing. `PTHREAD_EXPLICIT_SCHED` is what makes the request real:

```c
pthread_attr_init(&attr);
pthread_attr_setinheritsched(&attr, PTHREAD_EXPLICIT_SCHED);
pthread_attr_setschedpolicy(&attr, SCHED_FIFO);   /* or SCHED_RR */
memset(&sp, 0, sizeof sp);
sp.sched_priority = 20;
pthread_attr_setschedparam(&attr, &sp);
pthread_create(&tid, &attr, pulse_measure_thread, &run);
```

Without root (or the `PROCMGR_AID_PRIORITY` ability) this fails with `EPERM`, which is why
the guest prompt is `#`.

### 2.5 Do not measure from inside the measurement

Emitting a `devctl()` record costs an IPC round trip; doing it inside the loop would
perturb the jitter you are trying to observe. `pulse_stress` collects every sample in an
array and ships the aggregate afterwards (`mean` as one `ipc_latency` record, one
`deadline_miss` per violating sample).

**Checkpoint 2 — pass when:**

```bash
# QNX guest, with pulsed serving
/data/home/root/pulsed &
/data/home/root/pulse_stress --iterations 500 --period-us 1000 --priority 20
```

prints a `jitter : min ... mean ... max ...` line and `RESULT: OK -- jitter measured and
reported to /dev/pulse`.

---

## Part 3 — Live `/proc` inspection without polling bloat

`/proc` on QNX is procnto's own interface, and `/proc/<pid>/as` is not a file you read: it
is a **handle to the address space** that you drive with `devctl()`. That is how you get
scheduler truth without parsing `pidin` output.

### 3.1 Per-process: `DCMD_PROC_INFO`

```c
DIR *dir = opendir("/proc");
while ((de = readdir(dir)) != NULL) {
    if (!isdigit((unsigned char)de->d_name[0])) continue;   /* only /proc/<pid> */

    snprintf(path, sizeof path, "/proc/%s/as", de->d_name);
    fd = open(path, O_RDONLY);
    if (fd == -1) continue;                /* the process exited between readdir and open */

    procfs_info info;
    memset(&info, 0, sizeof info);
    if (devctl(fd, DCMD_PROC_INFO, &info, sizeof info, NULL) == EOK) {
        processes++;
        threads += (uint32_t)info.num_threads;
        pulse_probe_threads(fd, pid, name, census, (uint32_t)info.num_threads);
    }
    close(fd);
}
```

`procfs_info` carries no process name, so the census takes one from
`/proc/<pid>/cmdline` (argv[0]'s basename) and falls back to `pid <n>` when unreadable.

### 3.2 Per-thread: `DCMD_PROC_TIDSTATUS` and the ESRCH walk

You cannot ask "list the threads". You ask for **a** TID, and the process manager answers
for that thread or the next higher live one. When no thread is at or above the TID you
asked about, it fails with `ESRCH` — that is the loop terminator, and it is why the probe
advances to `st.tid + 1` rather than `probe + 1` (TIDs are sparse):

```c
uint32_t probe = 1u;
while (guard-- > 0u) {
    procfs_status st;
    memset(&st, 0, sizeof st);
    st.tid = probe;                                /* required input */

    if (devctl(fd, DCMD_PROC_TIDSTATUS, &st, sizeof st, NULL) != EOK)
        break;                                     /* ESRCH: nothing at or above `probe` */

    switch (st.policy) {
    case SCHED_FIFO: fifo++;  break;
    case SCHED_RR:   rr++;    break;
    default:         other++; break;
    }
    if ((uint32_t)st.real_priority > highest) highest = (uint32_t)st.real_priority;

    probe = (uint32_t)st.tid + 1u;
}
```

A `guard` of `num_threads + 64` (capped at 1024) means a pathological process cannot turn
the census into an infinite loop.

### 3.3 What the fields mean

| Field | Meaning |
| ----- | ------- |
| `st.priority` | the thread's effective priority |
| `st.real_priority` | priority without temporary inheritance boosts — what you want in a table |
| `st.policy` | `SCHED_FIFO`, `SCHED_RR`, `SCHED_OTHER` (QNX priorities run `0`–`255`, higher wins) |
| `st.state` | a `_NTO_TSTATE_*` **bitmask**, not an enum — print it raw or decode it, never `switch` on it |

### 3.4 Do not walk `/proc` on every animation frame

`/api/snapshot` forces a fresh walk (the browser's Refresh should be honest); the 250 ms SSE
tick reuses a cached census at most every `PULSE_CENSUS_MIN_MS` (250 ms). The slow part
(`opendir` + `devctl`) runs outside the mutex and the result is published in one
assignment, so the resmgr dispatch thread never waits behind a socket write.

**Checkpoint 3 — pass when** `pulsed --self-test` prints a `/proc` line and the process
count is non-zero, and `pidin` agrees with it:

```bash
# QNX guest
/data/home/root/pulsed --self-test | grep '/proc'
pidin | head -20
```

---

## Part 4 — Client fault attribution with per-connection OCBs

This is the part that separates a toy from a tool. A client that is killed with `slay` or
`SIGKILL` never runs `close(fd)`. How does the server learn who died?

### 4.1 The wrong mental model: `_PULSE_CODE_COIDDEATH` is client-side

The common assumption — "the server gets a `_PULSE_CODE_COIDDEATH` pulse when a client
dies" — is backwards. In QNX 8.0:

- `_NTO_CHF_COID_DISCONNECT` on a channel makes the kernel deliver
  **`_PULSE_CODE_COIDDEATH` to the client** whose *server* connection went away, with the
  `coid` as the pulse value. It fires in the process that lost its server, not in the
  server that lost a client.
- The **server-side** mechanism is the connection teardown the kernel performs for the dead
  client. The resource-manager library turns that into `io_close_ocb()` / `io_close_dup()` /
  `ocb_free()` — QNX 8.0 Programmer's Guide, *"Detecting client termination"*: "the
  resource manager's `io_close_dup()` and `io_close_ocb()` handlers, as well as the
  `ocb_free()` function, will be called if a client is terminated for any reason."

So this codelab hooks `close_ocb`. That callout runs with `ctp->rcvid == 0` and an invalid
`ctp->msg`, which is exactly why the OCB has to remember who the connection belonged to.

### 4.2 An OCB that knows its owner

The default `iofunc_ocb_t` holds an attribute pointer and a file offset — no identity. The
fix is an **extended OCB**: your struct with `iofunc_ocb_t` **first**, so every library cast
stays valid.

```c
typedef struct pulse_client_ocb {
    iofunc_ocb_t ocb;           /* MUST be the first member */
    int32_t      pid;           /* ctp->info.pid: the client process            */
    int32_t      tid;           /* ctp->info.tid at open                        */
    int32_t      scoid;         /* ctp->info.scoid: this specific connection    */
    uint64_t     opened_cycles;
    uint64_t     last_cycles;
    uint64_t     events;        /* DCMD_PULSE_EMIT records accepted             */
    int          clean_exit;    /* client sent PULSE_EVT_CLIENT_EXIT            */
} pulse_client_ocb_t;
```

`scoid` is the server-side connection id (`_msg_info.scoid`, "a unique server-side client
process identifier"). Keep it next to the pid: a client can reconnect, and a recycled PID
must not inherit an old verdict.

### 4.3 Allocating it: the mount callouts

`resmgr_io_funcs_t` has no `ocb_calloc` member in 8.0. The documented override is the
`iofunc_mount_t` you attach to the attribute, pointing at an `iofunc_funcs_t`:

```c
static IOFUNC_OCB_T *pulse_ocb_calloc(resmgr_context_t *ctp, IOFUNC_ATTR_T *attr)
{
    pulse_client_ocb_t *cocb = calloc(1, sizeof *cocb);
    if (cocb == NULL) return NULL;

    cocb->ocb.attr = attr;                 /* the library completes the rest */
    if (ctp != NULL) {
        cocb->pid   = ctp->info.pid;
        cocb->tid   = ctp->info.tid;
        cocb->scoid = ctp->info.scoid;
    }
    cocb->opened_cycles = (uint64_t)ClockCycles();
    cocb->last_cycles   = cocb->opened_cycles;
    return &cocb->ocb;                     /* offset 0, so the cast is exact */
}

static void pulse_ocb_free(IOFUNC_OCB_T *ocb) { free(ocb); }
```

Install them as a **matched pair** before `resmgr_attach()`:

```c
iofunc_funcs_t funcs;
iofunc_mount_t mount;
iofunc_attr_t  attr;

memset(&funcs, 0, sizeof funcs);
funcs.nfuncs     = _IOFUNC_NFUNCS;         /* struct-size handshake; mandatory */
funcs.ocb_calloc = pulse_ocb_calloc;
funcs.ocb_free   = pulse_ocb_free;

memset(&mount, 0, sizeof mount);
mount.funcs = &funcs;
attr.mount  = &mount;
```

Both `funcs` and `mount` must stay alive for the life of the attach — `pulsed` keeps them
file-scope. `_IOFUNC_NFUNCS` is what lets the library tell your layout from an older one;
if you pass a hand-rolled count, you get silent misbehaviour, not a compile error.

### 4.4 Attribute the death, and only a real death

The close callout converts "connection ended" into a telemetry record — but only for
connections that were actually streaming:

```c
static void pulse_note_disconnect(const pulse_client_ocb_t *cocb, const char *label)
{
    if (cocb == NULL || cocb->pid <= 0 || cocb->events == 0u || cocb->clean_exit)
        return;                              /* reader, or a client that said goodbye */

    pulse_event_t ev;
    memset(&ev, 0, sizeof ev);
    ev.timestamp_cycles = (uint64_t)ClockCycles();
    ev.pid              = cocb->pid;         /* the pid the kernel told us about */
    ev.event_type       = PULSE_EVT_CLIENT_EXIT;
    snprintf(ev.label, sizeof ev.label, "%s", label);      /* "coiddeath" */

    if (pulse_accept_event(&ev, sizeof ev, NULL) != EOK) return;

    pthread_mutex_lock(&g_lock);
    g_srv.client_crash++;
    g_srv.last_crash_pid   = cocb->pid;
    g_srv.last_crash_cycles = ev.timestamp_cycles;
    pthread_mutex_unlock(&g_lock);
}

static int pulse_io_close_ocb(resmgr_context_t *ctp, void *reserved, RESMGR_OCB_T *ocb)
{
    pulse_note_disconnect((const pulse_client_ocb_t *)ocb, "coiddeath");
    return iofunc_close_ocb_default(ctp, reserved, ocb);   /* frees via ocb_free */
}
```

Three rules make this trustworthy:

| Connection state | Verdict | Why |
| ---------------- | ------- | --- |
| `events > 0`, no `CLIENT_EXIT`, disappeared | **crash**, attributed to `pid` | it was streaming and never said goodbye |
| `clean_exit == 1` | clean | normal `close()` path, already counted as `client_exit` |
| `events == 0` | ignore | `cat /dev/pulse` and `ls` open the path too; they are not crashes |

Nothing here needs a new event type: the synthesized record is a real `pulse_event_t` fed
through the same `pulse_accept_event()`, so counters, the ring buffer, `cat /dev/pulse`,
`/api/snapshot` and the SSE stream all see it with zero extra plumbing.

### 4.5 Prove the rules without a second process

`pulsed --self-test` drives `pulse_note_disconnect()` directly with a synthetic OCB: it
exercises all three rows above and fails if a clean exit or a read-only reader is ever booked
as a crash. That is why the accounting rules are testable even where `slay` is awkward to
script — and the real kernel path is then exercised by Part 5, exercise 6.

**Checkpoint 4 — pass when** `pulsed --self-test` prints:

```
  coiddeath : pid <n> attributed; clean exit and read-only reader ignored
```

---

## Part 5 — Fault injection and verification exercises

Run every command **in the QNX guest** unless marked *host*. Start one daemon and leave it
running:

```bash
# QNX guest
/data/home/root/pulsed -v &
```

### 5.1 Exercise 1 — the kernel's own story first

```bash
# QNX guest
/data/home/root/pulsed --self-test
```

Pass when the last line is `RESULT: OK -- /proc, ClockCycles and pulse paths work` and the
`pulse` line shows your own code and value round-tripping through
`ChannelCreate` + `ConnectAttach` + `MsgDeliverEvent` + `MsgReceivePulse`.

### 5.2 Exercise 2 — the namespace entry is real

```bash
# QNX guest
/data/home/root/pulsed --once &
sleep 0.2
ls -l /dev/pulse
```

Pass when `ls` reports a character device (`c`) with mode `crw-rw-rw-` while the process is
alive. When it exits, `ls /dev/pulse` fails with `ENOENT`: the namespace entry belongs to
the process, not to the filesystem.

### 5.3 Exercise 3 — 1 kHz `SCHED_FIFO` jitter

```bash
# QNX guest
/data/home/root/pulse_stress --iterations 500 --period-us 1000 --priority 20
```

Expected shape:

```
pulse_stress -- QNX-Pulse client
  device    : /dev/pulse
  schedule  : fifo prio 20 requested, running prio 20
  samples   : 500 x 1000 us (deadline 1000 us)
  wake-ups  : 500
  jitter    : min ...  mean ...  max ...
  misses    : ... of 500 (jitter > 1000 us)
  emitted   : ... record(s)

RESULT: OK -- jitter measured and reported to /dev/pulse
```

Then read what the **server** recorded, which is the point of the exercise — the numbers
come from the daemon's counters, not from the client's stdout:

```bash
# QNX guest
cat /dev/pulse
```

```
QNX-Pulse -- /dev/pulse telemetry
  device    : /dev/pulse (pulsed pid ...)
  uptime    : ... s  (ClockCycles @ 2430000000 Hz)
  cockpit   : listening on 0.0.0.0 (see the startup line)
  /proc     : ... processes, ... threads (fifo ..., rr ..., other ..., max prio ...)
  events    : ... total (heartbeat ..., ipc_latency ..., deadline_miss ..., prio_inversion ..., client_exit ...)
  clients   : ... distinct pid
  coiddeath : none attributed
  latency   : min ...  mean ...  max ...  (... samples)
  recent    : (oldest first)
    pid ...    tid ...  prio 20   fifo  heartbeat              0 ns  "start"
    ...
```

The `ClockCycles @ 2430000000 Hz` line is the verified 2.43 GHz cycle counter of the QEMU
guest; on your host it will be whatever `SYSPAGE_ENTRY(qtime)->cycles_per_sec` reports.
`coiddeath : none attributed` is correct here: a clean run sends `CLIENT_EXIT`.

### 5.4 Exercise 4 — burst IPC load

The burst mode shortens the period to 250 µs, raises the sample count to 1500, and starts
two `SCHED_FIFO` spinners one priority below the measured thread, so the CPU is never idle:

```bash
# QNX guest
/data/home/root/pulse_stress --mode burst
```

Pass when the run ends with `RESULT: OK` while the spinners held the cores, and
`cat /dev/pulse` shows `deadline_miss` count rise. The interesting number is the difference
between the idle 1 kHz run and this one — that is scheduler contention made visible.

### 5.5 Exercise 5 — priority inversion

```bash
# QNX guest
/data/home/root/pulse_stress --mode inversion
```

Three `SCHED_FIFO` threads, one `PTHREAD_PRIO_NONE` mutex:

| Thread | Priority | Does |
| ------ | -------- | ---- |
| low | 10 | takes the mutex, then sleeps 350 ms holding it |
| medium | 20 | spins for 900 ms, preempting low |
| high | 30 | blocks on the mutex and measures how long it waits |

Because the mutex has **no** priority inheritance, the medium spinner keeps the low-priority
holder off the CPU and the high-priority thread waits for the whole hold window. On the
verified 8.0.0 guest the high-priority thread measured a **351.45 ms** blocking spike — the
350 ms hold plus wake-up overhead, with no inheritance to shorten it. The wait is reported
as `PULSE_EVT_PRIO_INVERSION`, so `/dev/pulse` and the cockpit both record it:

```
  measured  : high waited 351.45 ms for the mutex
  verdict   : INVERSION OBSERVED -- a medium-priority spinner delayed the
              low-priority lock holder
```

> **Why `PTHREAD_PRIO_NONE` on purpose:** with `PTHREAD_PRIO_INHERIT` the holder inherits
> the waiter's priority, the medium spinner cannot preempt it, and there is no inversion
> left to demonstrate. The failure mode is the deliverable here.

### 5.6 Exercise 6 — crash attribution (`slay` / `SIGKILL`)

The client emits a heartbeat and a few real latency samples, then kills itself **with the
`/dev/pulse` file descriptor still open**:

```bash
# QNX guest
/data/home/root/pulse_stress --mode crash
echo "script_rc=$?"          # 137 = 128 + SIGKILL(9)
```

The process is gone before it can `close()` or send `CLIENT_EXIT`; the kernel tears the
connection down and `pulsed` runs the close callout for that OCB. Now ask the server what it
saw:

```bash
# QNX guest
cat /dev/pulse | head -12
```

```
  coiddeath : 1 crash(es) attributed, last pid 1234 12.345678 ms after start
```

and the same fact as JSON, from the host (the daemon is already listening on `:8080`):

```bash
# host — cockpit JSON
curl -s http://127.0.0.1:8080/api/snapshot | tr ',' '\n' | grep -E 'client_crash|last_crash_pid'
# "client_crash":1
# "last_crash_pid":1234
```

The manual path proves the same thing with a process you control:

```bash
# QNX guest, two shells
/data/home/root/pulse_stress --iterations 1000000 --period-us 1000 &
slay -f pulse_stress                          # from the second shell
cat /dev/pulse | grep coiddeath               # one more crash attributed
```

Confirm the process really is gone — the cockpit's diagnostics tell you to do the same:

```bash
# QNX guest
pidin | grep pulse_stress        # no rows expected
```

Finally, prove the negative: a **clean** run must not move the counter.

```bash
# QNX guest
/data/home/root/pulse_stress --mode normal --iterations 20
cat /dev/pulse | grep coiddeath        # still the same count as before
```

### 5.7 Exercise 7 — the live cockpit and the event stream

The daemon serves its own UI: `web/index.html` is converted into
`build/pulse_ui_asset.h` at build time and compiled into `pulsed`, so nothing is read from
disk on QNX and no CDN is contacted. Open, from the **host**:

```
http://127.0.0.1:8080/
```

The four buttons under **Fault & Workload Injection** `posix_spawn()` the sibling
`pulse_stress` inside the guest:

| Button | `POST /api/stress` |
| ------ | ------------------ |
| Run 1 kHz jitter test | `?mode=normal` |
| Trigger burst load | `?mode=burst` |
| Simulate priority inversion | `?mode=inversion` |
| Simulate client crash (COIDDEATH) | `?mode=crash` |

No browser needed:

```bash
# host
curl -s  http://127.0.0.1:8080/api/snapshot | head -c 400; echo
curl -sN http://127.0.0.1:8080/api/events | head -3          # text/event-stream
curl -s -X POST 'http://127.0.0.1:8080/api/stress?mode=crash'
```

`/api/events` sends one JSON frame every 250 ms with `Content-Type: text/event-stream` and
no `Content-Length` (close-delimited, which `Connection: close` makes legal). Watch the
`Telemetry Breakdown` card: the `crash` chip is `events.client_crash`, and the
**Real-Time Diagnostics** card opens with a `COIDDEATH` item naming
`attribution.last_crash_pid` — the exact process the kernel said died.

**Checkpoint 5 — pass when** all of these hold:

- [ ] `pulsed --self-test` ends in `RESULT: OK`
- [ ] `ls -l /dev/pulse` shows a character device while `--once` holds it
- [ ] `pulse_stress` normal and burst both end in `RESULT: OK`
- [ ] inversion reports a wait in the ~350 ms range and `INVERSION OBSERVED`
- [ ] `--mode crash` and a manual `slay` each increment `coiddeath` and name the dead PID
- [ ] a clean run does **not** increment `client_crash`
- [ ] `curl /api/snapshot` on the host returns `client_crash` and `last_crash_pid`
- [ ] `pidin | grep <dead pid>` is empty afterwards

### 5.8 Cleanup

```bash
# QNX guest
slay pulsed            # or Ctrl-C in the shell that started it
slay pulse_stress      # if a runaway workload is still spinning
```

QEMU: `Ctrl-A`, then `X`.

---

## Troubleshooting

| Symptom | Cause | Fix |
| ------- | ----- | --- |
| Guest hangs after `Boot Loader: qnx_sdp.ifs` | QEMU's legacy `qemu64` CPU model | boot with `-cpu max` (`scripts/run-qemu.sh` already does) |
| `Could not open '.../disk-qemu'` | only the VMDK descriptor was copied | publish the extent with it (`scripts/build-qnx-image.sh --clean`) |
| `pulsed: bind: Address already in use` | `qconn` owns `:8000`, or a daemon is already running | keep the 8080 default, or `--port 9000`; `slay pulsed` first |
| `pulse_stress: open(/dev/pulse): No such file or directory` | no resource manager attached | start `pulsed &` in the guest |
| `pthread_create(...): Operation not permitted` | creating a `SCHED_FIFO` thread needs privilege | run as `root` or grant `PROCMGR_AID_PRIORITY` |
| `unknown type name 'iofunc_ocb_t'` | `<sys/dispatch.h>` included before `<sys/iofunc.h>` | see §1.5, fix the include order |
| `'resmgr_io_funcs_t' has no member named 'read'` | same root cause as above | one include-order fix repairs all of them |
| `tar -xf /dev/hd1` extracts non-executable files | payload packaged without modes | use `make package` (0755) instead of a manual `tar -cf` |
| `cat /dev/pulse` repeats forever | `io_read` ignores `iocb->offset` | clamp by offset and advance it |
| Crash never attributed | the client sent `CLIENT_EXIT`, or opened without emitting | check `clean_exit` / `events` in the OCB; see §4.4 |
| `IOFUNC_NFUNCS` mismatch / garbage OCB | `funcs.nfuncs` hand-rolled | set it to `_IOFUNC_NFUNCS` |

---

## What you actually learned

| QNX concept | Where it lives | Why it matters |
| ----------- | -------------- | -------------- |
| Resource manager | `resmgr_attach`, `dispatch_*` | one process can serve a whole device API, no kernel module |
| `devctl()` | `__DIOT`/`__DIOF` in `pulse_protocol.h` | typed, versioned, reply-carrying device commands |
| Pulse / message passing | `ChannelCreate`, `ConnectAttach`, `MsgDeliverEvent`, `MsgReceivePulse` | the transport under every service in a QNX system |
| `ClockCycles()` + `qtime` | `pulse_cycles_to_ns()` | nanosecond timing without syscall overhead |
| `SCHED_FIFO` + `PTHREAD_EXPLICIT_SCHED` | `pulse_start_thread()` | priority is only real if the thread asks for it |
| procnto `/proc` | `DCMD_PROC_INFO`, `DCMD_PROC_TIDSTATUS` | scheduler truth, no `ps` parsing |
| Extended OCB | `iofunc_mount_t.funcs` | per-connection state, and the only way to know who died |
| Fault isolation | `close_ocb` + `client_crash` | a killed client cannot take the service down |

## Where to go next

- `include/pulse_protocol.h` — add an event type end to end (struct, counter, JSON, UI).
- `src/pulsed.c` — add `io_notify` / `ionotify()` so clients are pushed to instead of polling.
- `pulse_stress` — measure interrupt latency with `InterruptAttachEvent()` instead of a timer.
- QNX 8.0 C Library Reference: <https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/r/resmgr_attach.html>
- QNX 8.0 Programmer's Guide, *Writing a Resource Manager*:
  <https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.prog/topic/resmgr.html>

## References in this repository

- [README](../README.md) — architecture, verified results, build and run reference
- [`evidence/`](evidence/) — the QNX Neutrino 8.0.0 run record this codelab quotes
- `src/pulsed.c`, `src/pulse_stress.c` — every snippet above is real code from these files
- `web/index.html` — the cockpit served from the daemon's own memory
