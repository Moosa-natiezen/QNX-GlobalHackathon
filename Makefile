# ---------------------------------------------------------------------------
# Minimal GNU Make build for the QNX 8.0 smoke test.
#
# Linux / macOS / WSL (sh):
#   source scripts/verify-env.sh     # exports QNX_HOST / QNX_TARGET / PATH
#   make                             # -> build/hello_qnx  (QNX x86_64 ELF)
#   make clean
#
# Native Windows (cmd.exe, QNX SDP 8.0 for Windows + GNU make.exe):
#   powershell -ExecutionPolicy Bypass -File scripts\win\verify-env.ps1
#   make
#
# Override the variant with:  make QNX_ARCH=gcc_ntoaarch64
#
# The recipes branch on $(OS): on Windows make runs cmd.exe, where `mkdir -p`,
# `rm -rf`, `test -z`, `command -v` and `file` are not available, so the
# Windows branch uses `if not exist ... mkdir`, `rmdir /s /q` and `where`.
# ---------------------------------------------------------------------------

QNX_ARCH ?= gcc_ntox86_64
BUILD_DIR ?= build
TARGET    ?= $(BUILD_DIR)/hello_qnx
SRC       ?= src/hello_qnx.c

# Make predefines CC=cc, so only replace that default (never a user override).
ifeq ($(origin CC),default)
CC := qcc
endif

CFLAGS  ?= -V$(QNX_ARCH) -g -O2 -Wall -Wextra -D_QNX_SOURCE
LDFLAGS ?=

# --- host shell differences -------------------------------------------------
ifeq ($(OS),Windows_NT)
WIN := 1
MKDIR_BUILD  = if not exist "$(BUILD_DIR)" mkdir "$(BUILD_DIR)"
REMOVE_BUILD = if exist "$(BUILD_DIR)" rmdir /s /q "$(BUILD_DIR)"
SHOW_BINARY  = file "$(TARGET)" 2>nul || echo [INFO] file.exe is not in PATH - inspect with: ntox86_64-objdump -p "$(TARGET)"
else
WIN := 0
MKDIR_BUILD  = mkdir -p "$(BUILD_DIR)"
REMOVE_BUILD = rm -rf "$(BUILD_DIR)"
SHOW_BINARY  = file "$(TARGET)" 2>/dev/null || true
endif

.PHONY: all clean check-env verify
all: check-env $(TARGET)

ifeq ($(WIN),1)
# Fail with a pointer to the SDK instead of a bare "qcc: command not found".
check-env:
	@if not defined QNX_HOST (echo error: QNX SDP 8.0 environment is not sourced - QNX_HOST is unset. & echo        run: powershell -ExecutionPolicy Bypass -File scripts\win\verify-env.ps1 & exit /b 1)
	@if not defined QNX_TARGET (echo error: QNX SDP 8.0 environment is not sourced - QNX_TARGET is unset. & echo        run: powershell -ExecutionPolicy Bypass -File scripts\win\verify-env.ps1 & exit /b 1)
	@where $(CC) >nul 2>&1 || (echo error: '$(CC)' not found in PATH - QNX SDP 8.0 toolchain missing. & echo        run: powershell -ExecutionPolicy Bypass -File scripts\win\verify-env.ps1 & exit /b 1)
else
check-env:
	@if [ -z "$$QNX_TARGET" ] || [ -z "$$QNX_HOST" ]; then \
	  echo "error: QNX SDP 8.0 environment is not sourced (QNX_HOST/QNX_TARGET are empty)." >&2; \
	  echo "       run: source scripts/verify-env.sh" >&2; \
	  echo "       SDK expected at \$$HOME/qnx800, or set QNX_SDP_ROOT to the install root." >&2; \
	  exit 1; \
	fi
	@command -v $(CC) >/dev/null 2>&1 || { \
	  echo "error: '$(CC)' not found in PATH — QNX SDP 8.0 toolchain missing." >&2; \
	  echo "       run: source scripts/verify-env.sh   (SDK at \$$HOME/qnx800)" >&2; \
	  exit 1; }
endif

$(TARGET): $(SRC) | $(BUILD_DIR)
	$(CC) $(CFLAGS) $< -o $@ $(LDFLAGS)
	@echo built: $@
	@$(SHOW_BINARY)

$(BUILD_DIR):
	@$(MKDIR_BUILD)

# Re-check the produced binary really is a QNX Neutrino ELF.
ifeq ($(WIN),1)
verify: $(TARGET)
	@echo verify: cmd.exe has no 'case'; check the ELF header with ntox86_64-objdump -p "$(TARGET)"
	@$(SHOW_BINARY)
else
verify: $(TARGET)
	@file $(TARGET)
	@case "$$(file -b $(TARGET))" in \
	  *QNX*) echo "OK: $(TARGET) is a QNX Neutrino binary" ;; \
	  *) echo "error: $(TARGET) is not a QNX Neutrino binary" >&2; exit 1 ;; \
	esac
endif

clean:
	@$(REMOVE_BUILD)
