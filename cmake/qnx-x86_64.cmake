# ---------------------------------------------------------------------------
# cmake/qnx-x86_64.cmake — CMake toolchain file for QNX Neutrino RTOS 8.0 (x86_64)
#
# Usage (the QNX environment must be sourced first):
#
#   source scripts/verify-env.sh
#   cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=cmake/qnx-x86_64.cmake
#   cmake --build build -j"$(nproc)"
#
# qcc/q++ are compiler *wrappers*: the variant (`-Vgcc_ntox86_64`) selects the
# real target GCC, so it is passed through the initial flags rather than as a
# compiler target triple.
# ---------------------------------------------------------------------------

set(CMAKE_SYSTEM_NAME QNX)
set(CMAKE_SYSTEM_VERSION 8.0)
set(CMAKE_SYSTEM_PROCESSOR x86_64)

# qcc -V variant and matching directory under $QNX_TARGET.
set(QNX_ARCH "gcc_ntox86_64" CACHE STRING "qcc/q++ -V variant for the target")
set(QNX_ARCH_DIR "x86_64" CACHE STRING "architecture directory under QNX_TARGET")

# --- Require the sourced QNX SDP 8.0 environment ---------------------------
foreach(_qnx_var QNX_HOST QNX_TARGET)
    if(NOT DEFINED ENV{${_qnx_var}} OR "$ENV{${_qnx_var}}" STREQUAL "")
        message(FATAL_ERROR
            "${_qnx_var} is not set, so this is not a QNX SDP 8.0 build environment.\n"
            "Source the SDK first, then re-configure:\n"
            "    source scripts/verify-env.sh\n"
            "or  source \"$ENV{HOME}/qnx800/qnxsdp-env.sh\"\n"
            "Falling back to a host (Linux/glibc) build is never acceptable for this repository.")
    endif()
endforeach()

if(NOT EXISTS "$ENV{QNX_HOST}")
    message(FATAL_ERROR "QNX_HOST=$ENV{QNX_HOST} does not exist. Re-source qnxsdp-env.sh.")
endif()
if(NOT EXISTS "$ENV{QNX_TARGET}")
    message(FATAL_ERROR "QNX_TARGET=$ENV{QNX_TARGET} does not exist. Re-source qnxsdp-env.sh.")
endif()

# --- Compilers -------------------------------------------------------------
set(CMAKE_C_COMPILER   qcc)
set(CMAKE_CXX_COMPILER q++)

set(CMAKE_C_FLAGS_INIT         "-V${QNX_ARCH} -D_QNX_SOURCE")
set(CMAKE_CXX_FLAGS_INIT       "-V${QNX_ARCH} -D_QNX_SOURCE")
set(CMAKE_ASM_FLAGS_INIT       "-V${QNX_ARCH}")
set(CMAKE_EXE_LINKER_FLAGS_INIT "-V${QNX_ARCH}")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "-V${QNX_ARCH}")

# Static libraries first during try_compile: no target runtime is needed while
# CMake probes the compiler.
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)

# --- Target root -----------------------------------------------------------
# Only headers/libraries/packages come from the QNX target tree; programs
# (cmake, make, python...) always come from the host.
set(CMAKE_FIND_ROOT_PATH "$ENV{QNX_TARGET}")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)

if(EXISTS "$ENV{QNX_TARGET}/${QNX_ARCH_DIR}")
    list(APPEND CMAKE_FIND_ROOT_PATH "$ENV{QNX_TARGET}/${QNX_ARCH_DIR}")
endif()
