# Workflow — cross-compile for QNX Neutrino 8.0

All commands are run from the repository root unless stated otherwise.

## 0. Preflight

```bash
echo "QNX_SDP_DIR=${QNX_SDP_DIR:-<unset>}"
source "${QNX_SDP_DIR:?set QNX_SDP_DIR to your QNX SDP 8.0 install, e.g. ~/qnx800}/qnxsdp-env.sh"
echo "QNX_TARGET=$QNX_TARGET"; echo "QNX_HOST=$QNX_HOST"; echo "QNX_SDP_VERSION=$QNX_SDP_VERSION"
which qcc ntox86_64-gcc ntoaarch64-gcc
```

Expected: `QNX_SDP_VERSION` reports an 8.0.x SDP, and `qcc` resolves under `$QNX_HOST`.
If `qcc` is not found, **stop** — report the missing SDK instead of building with host GCC.

## 1. CMake build (preferred)

```bash
cmake -S . -B build \
  -DCMAKE_TOOLCHAIN_FILE=cmake/qnx-x86_64.cmake \
  -DQNX_TARGET_ARCH=x86_64
cmake --build build -j"$(nproc)"
```

CMake toolchain files belong in `cmake/` and must set, at minimum:

```cmake
set(CMAKE_SYSTEM_NAME QNX)
set(CMAKE_SYSTEM_VERSION 8.0)
set(CMAKE_SYSTEM_PROCESSOR x86_64)          # or aarch64
set(CMAKE_C_COMPILER   ntox86_64-gcc)       # or ntoaarch64-gcc / qcc
set(CMAKE_CXX_COMPILER ntox86_64-g++)       # or ntoaarch64-g++ / qcc
set(CMAKE_FIND_ROOT_PATH "$ENV{QNX_TARGET}")
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
add_compile_definitions(_QNX_SOURCE)
```

## 2. Plain Make build (QNX recursive Makefiles)

```bash
source "${QNX_SDP_DIR:?}/qnxsdp-env.sh"
make -C src -j"$(nproc)"
```

A QNX `common.mk` should set `CC = qcc`, `CCOPTS += -Vgcc_ntox86_64` (or `-Vgcc_ntoaarch64`),
and include `$(QNX_TARGET)/usr/include/qnx/common.mk` when using the recursive Makefile style.

## 3. Verify the binary is a QNX target

```bash
file build/<target>            # expect: ELF 64-bit LSB ... for QNX Neutrino
ntox86_64-objdump -p build/<target> | head -20
```

Record the `file` output verbatim in `docs/evidence/`. A `for GNU/Linux` result means the
toolchain was not selected — fix the toolchain, do not reinterpret the requirement.

## 4. Common failure modes

| Symptom | Cause | Fix |
| --- | --- | --- |
| `qcc: command not found` | SDK env not sourced | `source "$QNX_SDP_DIR/qnxsdp-env.sh"` |
| Linker finds host `libc.so.6` | `CMAKE_FIND_ROOT_PATH` unset | use the `cmake/qnx-*.cmake` toolchain file |
| `_QNX_SOURCE` APIs undefined | macro not defined | add `-D_QNX_SOURCE` |
| `file` says GNU/Linux | host `gcc` leaked into `CC` | clear cache: `rm -rf build/` then reconfigure |
