# ---------------------------------------------------------------------------
# Minimal GNU Make build for the QNX 8.0 smoke test.
#
# Linux / macOS / WSL (sh):
#   source scripts/verify-env.sh     # exports QNX_HOST / QNX_TARGET / PATH
#   make                             # -> build/hello_qnx   (QNX x86_64 ELF)
#                                       build/pulsed
#                                       build/pulse_stress
#   make package                     # -> build/payload.tar (guest /dev/hd1)
#   make clean
#
# Native Windows (QNX SDP 8.0 for Windows + GNU make.exe):
#   . .\scripts\win\verify-env.ps1   # PowerShell: sets QNX_HOST / QNX_TARGET
#   make                             # from cmd.exe or Git Bash, both work
#
# Override the variant with:  make QNX_ARCH=gcc_ntoaarch64
#
# WHICH SHELL RUNS THE RECIPES
# GNU make on Windows runs sh.exe when it finds one in PATH (Git for Windows
# ships /usr/bin/sh) and cmd.exe otherwise, whatever shell you typed `make` in.
# So every recipe below is selected from the shell make actually uses
# ($(SHELL)), never from $(OS) alone: `if not defined ...` is never handed to
# /usr/bin/sh, and `command -v` is never handed to cmd.exe.
#
# The QNX environment is validated with make's own ifndef/$(error), which needs
# no shell at all, so the diagnostic is identical in every shell.
# ---------------------------------------------------------------------------

QNX_ARCH   ?= gcc_ntox86_64
BUILD_DIR  ?= build
TARGET     ?= $(BUILD_DIR)/hello_qnx
APP        ?= $(BUILD_DIR)/pulsed
STRESS     ?= $(BUILD_DIR)/pulse_stress
PAYLOAD    ?= $(BUILD_DIR)/payload.tar
SRC        ?= src/hello_qnx.c
APP_SRC    ?= src/pulsed.c
STRESS_SRC ?= src/pulse_stress.c
PROTOCOL   ?= include/pulse_protocol.h

# Everything `make` builds and `make package` ships to the guest.
BINARIES := $(TARGET) $(APP) $(STRESS)

# Make predefines CC=cc, so only replace that default (never a user override).
ifeq ($(origin CC),default)
CC := qcc
endif

# -Iinclude lives in CPPFLAGS so that `make CFLAGS=...` cannot drop the
# project headers by accident.
CPPFLAGS ?= -Iinclude
CFLAGS   ?= -V$(QNX_ARCH) -g -O2 -Wall -Wextra -D_QNX_SOURCE
LDFLAGS  ?=
OBJDUMP  ?= ntox86_64-objdump

# --- which shell will run the recipes ---------------------------------------
# /bin/sh, bash, dash, zsh, and Git for Windows' C:/.../usr/bin/sh.exe all end
# in something containing "sh"; cmd.exe does not.
ifneq (,$(findstring sh,$(notdir $(SHELL))))
POSIX_SH := 1
else
POSIX_SH := 0
endif

# --- QNX environment gate (pure make syntax, no shell) ----------------------
# Checked at parse time for build goals only, so `make clean` still works on a
# machine without the SDK.
BUILD_GOALS := $(filter-out clean,$(or $(MAKECMDGOALS),all))

ifneq (,$(BUILD_GOALS))
ifndef QNX_HOST
$(error QNX SDP 8.0 environment is not sourced - QNX_HOST is unset. Linux/WSL/macOS: source scripts/verify-env.sh | Windows: . ./scripts/win/verify-env.ps1)
endif
ifndef QNX_TARGET
$(error QNX SDP 8.0 environment is not sourced - QNX_TARGET is unset. Linux/WSL/macOS: source scripts/verify-env.sh | Windows: . ./scripts/win/verify-env.ps1)
endif
endif

# --- per-shell recipe fragments --------------------------------------------
ifeq ($(POSIX_SH),1)
MKDIR_BUILD  = mkdir -p "$(BUILD_DIR)"
REMOVE_BUILD = rm -rf "$(BUILD_DIR)"
CHECK_TOOL   = command -v $(CC) >/dev/null 2>&1 || { \
	  echo "error: '$(CC)' is not in PATH - QNX SDP 8.0 toolchain missing." >&2; \
	  echo "       run: source scripts/verify-env.sh   (Windows: . ./scripts/win/verify-env.ps1)" >&2; \
	  exit 1; }
SHOW_BINARY  = if command -v file >/dev/null 2>&1; then file "$(TARGET)"; \
	  else echo "[INFO] 'file' is not available - inspect with: $(OBJDUMP) -p \"$(TARGET)\""; fi
else
MKDIR_BUILD  = if not exist "$(BUILD_DIR)" mkdir "$(BUILD_DIR)"
REMOVE_BUILD = if exist "$(BUILD_DIR)" rmdir /s /q "$(BUILD_DIR)"
CHECK_TOOL   = where $(CC) >nul 2>&1 || (echo error: '$(CC)' is not in PATH - QNX SDP 8.0 toolchain missing. & echo        run: powershell -ExecutionPolicy Bypass -File scripts\win\verify-env.ps1 & exit /b 1)
SHOW_BINARY  = where file >nul 2>&1 && file "$(TARGET)" || echo [INFO] 'file' is not in PATH - inspect with: $(OBJDUMP) -p "$(TARGET)"
endif

.PHONY: all clean check-env verify package
all: check-env $(BINARIES)

# $(info ...) prints without starting a shell, so the summary is byte-identical
# under /usr/bin/sh and cmd.exe.
check-env:
	$(info QNX_HOST   = $(QNX_HOST))
	$(info QNX_TARGET = $(QNX_TARGET))
	$(info CC         = $(CC))
	@$(CHECK_TOOL)

$(TARGET): $(SRC) | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ $(LDFLAGS)
	@echo built: $@
	@$(SHOW_BINARY)

# QNX-Pulse binaries. Both include the shared protocol header, so touching it
# rebuilds them; neither needs anything beyond libc on QNX.
$(APP): $(APP_SRC) $(PROTOCOL) | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ $(LDFLAGS)
	@echo built: $@

$(STRESS): $(STRESS_SRC) $(PROTOCOL) | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ $(LDFLAGS)
	@echo built: $@

$(BUILD_DIR):
	@$(MKDIR_BUILD)

# Package the binaries as a tar so run-qemu.sh / run-qemu.ps1 can attach it as
# a second raw IDE disk (/dev/hd1 in the guest). tar.exe ships in System32 on
# Windows 10/11, so this single recipe is valid under /usr/bin/sh and cmd.exe
# alike - no shell-specific fragment needed. The archive holds bare file names,
# so the guest can untar it straight into /data/home/root.
package: all
	@tar -cf "$(PAYLOAD)" -C "$(BUILD_DIR)" $(notdir $(BINARIES))
	@echo packaged: $(PAYLOAD) [$(notdir $(BINARIES))]

# Re-check the produced binary really is a QNX Neutrino ELF.
ifeq ($(POSIX_SH),1)
verify: $(TARGET)
	@if command -v file >/dev/null 2>&1; then \
	  case "$$(file -b "$(TARGET)")" in \
	    *QNX*) echo "OK: $(TARGET) is a QNX Neutrino binary" ;; \
	    *) echo "error: $(TARGET) is not a QNX Neutrino binary" >&2; exit 1 ;; \
	  esac; \
	else \
	  echo "[INFO] 'file' is not available - check the ELF header with: $(OBJDUMP) -p \"$(TARGET)\"" >&2; \
	fi
else
verify: $(TARGET)
	@echo verify: cmd.exe has no 'case'; check the ELF header with $(OBJDUMP) -p "$(TARGET)"
	@$(SHOW_BINARY)
endif

clean:
	@$(REMOVE_BUILD)
