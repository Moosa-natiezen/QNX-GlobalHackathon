# ---------------------------------------------------------------------------
# QNX Global Hackathon — QNX Neutrino RTOS 8.0 (SDP 8.0)
#
# This project is cross-compiled for QNX only. Configure it with the toolchain
# file; a host (Linux/glibc) configure is rejected on purpose.
#
#   source scripts/verify-env.sh
#   cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=cmake/qnx-x86_64.cmake
#   cmake --build build -j"$(nproc)"
#   # -> build/hello_qnx   (ELF 64-bit, QNX Neutrino)
# ---------------------------------------------------------------------------
cmake_minimum_required(VERSION 3.16)
project(hello_qnx VERSION 0.1.0 LANGUAGES C)

if(NOT CMAKE_SYSTEM_NAME STREQUAL "QNX")
    message(FATAL_ERROR
        "This project targets QNX Neutrino RTOS 8.0 only (CMAKE_SYSTEM_NAME is "
        "'${CMAKE_SYSTEM_NAME}').\n"
        "Configure with the QNX toolchain file:\n"
        "    source scripts/verify-env.sh\n"
        "    cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=cmake/qnx-x86_64.cmake")
endif()

if(CMAKE_SYSTEM_VERSION VERSION_LESS 8.0)
    message(WARNING "QNX SDP ${CMAKE_SYSTEM_VERSION} requested; this project targets QNX 8.0")
endif()

add_executable(hello_qnx src/hello_qnx.c)

target_compile_definitions(hello_qnx PRIVATE _QNX_SOURCE)
target_compile_options(hello_qnx PRIVATE -Wall -Wextra)
set_target_properties(hello_qnx PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}"
    C_STANDARD 11
    C_STANDARD_REQUIRED ON)
