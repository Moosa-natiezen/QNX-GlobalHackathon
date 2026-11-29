# ---------------------------------------------------------------------------
# Minimal GNU Make build for QNX-Pulse (QNX SDP 8.0, x86_64).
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
# BUILD-TIME HELPERS (Python 3, optional)
#   Two helpers run at build time, never on the target:
#     scripts/gen_ui_asset.py     web/index.html -> build/pulse_ui_asset.h
#     scripts/package_payload.py  build/payload.tar with explicit 0755 modes
#   No interpreter is assumed. `py -3`, `python3` and `python` are probed with a
#   trivial import, so the Microsoft Store stub at ...\WindowsApps\python3
#   ("Permission denied") is skipped instead of breaking the build. Override
#   with:  make PYTHON=/path/to/python3     (make PYTHON= forces the fallback)
#   With no working interpreter under a POSIX shell, build/pulse_ui_asset.h is
#   written by an inline pure POSIX sh fallback (no python, od, wc or awk: the
#   /usr/bin/sh in a Windows QNX toolchain lacks awk and wc, and its od rejects
#   the GNU `-An -v -tx1` flags) and `make package` degrades to plain `tar -cf`
#   with a warning, so neither goal fails on a Python-less host. cmd.exe has no
#   sh: run make from Git Bash there (its /usr/bin/sh runs the fallback) or
#   install Python.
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

# The cockpit UI is embedded, never fetched: web/index.html is converted into a
# generated C header before pulsed is compiled (AGENTS.md 8.2). The header is
# build output, so it lives under build/ and is never committed.
UI_HTML    ?= web/index.html
UI_HEADER  ?= $(BUILD_DIR)/pulse_ui_asset.h
GEN_UI     ?= scripts/gen_ui_asset.py
PACKAGER   ?= scripts/package_payload.py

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

# pulsed serves the cockpit over BSD sockets; QNX keeps those in libsocket.
LDFLAGS_PULSED ?= -lsocket

# --- which shell will run the recipes ---------------------------------------
# /bin/sh, bash, dash, zsh, and Git for Windows' C:/.../usr/bin/sh.exe all end
# in something containing "sh"; cmd.exe does not.
ifneq (,$(findstring sh,$(notdir $(SHELL))))
POSIX_SH := 1
else
POSIX_SH := 0
endif

# --- Python for the build-time helpers (optional, probed) -------------------
# Never trust the first `python3` on PATH. On Windows the Microsoft Store alias
# (C:/Users/<user>/AppData/Local/Microsoft/WindowsApps/python3.exe) is a stub
# that dies with "Permission denied" yet still shadows a real interpreter that
# is installed later in PATH. So every candidate is probed with a cheap import
# and only one that actually runs is kept. `py -3` first: on Windows that is
# where Python really is registered. Override with: make PYTHON=/path/to/python3
ifeq ($(POSIX_SH),1)
PYTHON_PROBE_REDIRECT = >/dev/null 2>&1
else
PYTHON_PROBE_REDIRECT = >NUL 2>&1
endif

# $(call probe_python,<candidate>) expands to <candidate> when it runs Python 3.
define probe_python
$(shell $(1) -c "import sys" $(PYTHON_PROBE_REDIRECT) && echo $(1))
endef

ifeq ($(origin PYTHON),undefined)
PYTHON := $(strip $(call probe_python,py -3))
ifeq ($(PYTHON),)
PYTHON := $(strip $(call probe_python,python3))
endif
ifeq ($(PYTHON),)
PYTHON := $(strip $(call probe_python,python))
endif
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
	$(info PYTHON     = $(if $(strip $(PYTHON)),$(PYTHON),none - pure POSIX sh fallback))
	@$(CHECK_TOOL)

$(TARGET): $(SRC) | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ $(LDFLAGS)
	@echo built: $@
	@$(SHOW_BINARY)

# Embed the cockpit UI before pulsed is compiled. Regenerated whenever the HTML
# or the generator changes; skipped if the bytes would be identical.
#
# With a working interpreter the Python helper writes the header. Without one,
# the POSIX sh clone below writes the same bytes and the same length (as
# sizeof - 1), so `make` still produces a buildable pulsed; only the comment
# text and the one-byte-per-line layout differ. `make PYTHON=` forces this path.
#
# It needs neither python nor od/wc/awk: the /usr/bin/sh that ships with a
# Windows QNX toolchain has no awk or wc, and its od rejects the GNU
# `-An -v -tx1` flags. So the byte list comes from xxd or hexdump when one is
# installed, and otherwise from a pure sh loop that reads the file through dd
# and formats each byte with the shell's own printf builtin. The length is C's
# sizeof(PULSE_UI_HTML) - 1u, so nothing counts bytes at build time. (A NUL
# byte cannot live in a shell variable, so a document containing one takes a
# slower byte-at-a-time path that is still exact.) Each command stays on one
# physical line because make splits a recipe at newlines.
ifeq ($(strip $(PYTHON)),)
$(UI_HEADER): $(UI_HTML) $(GEN_UI) | $(BUILD_DIR)
	@set -e; \
	LC_ALL=C; export LC_ALL; \
	in="$(UI_HTML)"; out="$(UI_HEADER)"; tmp="$$out.tmp"; \
	if [ ! -s "$$in" ]; then echo "error: cannot read $$in or it is empty" >&2; exit 1; fi; \
	if ! tr -d '\r' < "$$in" | grep -qi '<html' || ! tr -d '\r' < "$$in" | grep -qi '</html>'; then \
	  echo "error: $$in is not a complete HTML document" >&2; exit 1; \
	fi; \
	printf '%s\n' \
	  "/* Generated by the Makefile POSIX sh fallback from $$in -- do not edit." \
	  ' * Build output: git-ignored and regenerated by `make`. */' \
	  '#ifndef PULSE_UI_ASSET_H' \
	  '#define PULSE_UI_ASSET_H' \
	  '' \
	  '#include <stddef.h>' \
	  '' \
	  '/* Served verbatim as GET / by src/pulsed.c. PULSE_UI_HTML_LEN is the document' \
	  ' * length in bytes: it excludes the trailing NUL sentinel, so the array can' \
	  ' * also be used as a NUL-terminated C string. */' \
	  'static const unsigned char PULSE_UI_HTML[] = {' > "$$tmp"; \
	if command -v xxd >/dev/null 2>&1; then \
	  xxd -p -c 1 "$$in" | sed 's/^/    0x/; s/$$/,/' >> "$$tmp"; \
	elif command -v hexdump >/dev/null 2>&1; then \
	  hexdump -v -e '1/1 "%02x\n"' "$$in" | sed 's/^/    0x/; s/$$/,/' >> "$$tmp"; \
	elif tr -d '\000' < "$$in" > "$$tmp.nonul" && cmp -s "$$tmp.nonul" "$$in"; then \
	  rm -f "$$tmp.nonul"; \
	  off=0; \
	  while :; do \
	    chunk=$$(dd if="$$in" bs=1024 skip="$$off" count=1 2>/dev/null; printf Z); \
	    chunk=$${chunk%Z}; \
	    off=$$((off + 1)); \
	    [ -n "$$chunk" ] || break; \
	    while [ -n "$$chunk" ]; do \
	      ch=$${chunk%"$${chunk#?}"}; \
	      chunk=$${chunk#?}; \
	      if [ "$$ch" = "'" ]; then printf '    0x27,\n'; \
	      else printf '    0x%02x,\n' "'$$ch"; fi; \
	    done; \
	  done >> "$$tmp"; \
	else \
	  rm -f "$$tmp.nonul"; \
	  echo "note: $$in contains NUL bytes - using the byte-at-a-time sh fallback" >&2; \
	  printf '\n' > "$$tmp.newline"; \
	  off=0; \
	  while :; do \
	    dd if="$$in" bs=1 skip="$$off" count=1 of="$$tmp.byte" 2>/dev/null; \
	    [ -s "$$tmp.byte" ] || break; \
	    IFS= read -r ch < "$$tmp.byte" || true; \
	    if [ -z "$$ch" ]; then \
	      if cmp -s "$$tmp.byte" "$$tmp.newline"; then printf '    0x0a,\n'; \
	      else printf '    0x00,\n'; fi; \
	    elif [ "$$ch" = "'" ]; then printf '    0x27,\n'; \
	    else printf '    0x%02x,\n' "'$$ch"; fi; \
	    off=$$((off + 1)); \
	  done >> "$$tmp"; \
	  rm -f "$$tmp.byte" "$$tmp.newline"; \
	fi; \
	printf '%s\n' \
	  '    0x00' \
	  '};' \
	  '' \
	  '/* sizeof() counts the trailing NUL; subtracting it gives the document byte' \
	  ' * count without a build-time counter such as wc. */' \
	  'static const size_t PULSE_UI_HTML_LEN = sizeof(PULSE_UI_HTML) - 1u;' \
	  '' \
	  '#endif /* PULSE_UI_ASSET_H */' >> "$$tmp"; \
	count=$$(grep -cE '^    0x[0-9a-fA-F]{2},$$' "$$tmp" || true); \
	case "$$count" in ''|0) echo "error: could not encode any bytes from $$in" >&2; rm -f "$$tmp"; exit 1;; esac; \
	if [ -f "$$out" ] && cmp -s "$$tmp" "$$out"; then \
	  rm -f "$$tmp"; \
	  echo "unchanged $$out ($$count bytes of HTML, POSIX sh fallback)"; \
	else \
	  mv "$$tmp" "$$out"; \
	  echo "generated $$out ($$count bytes of HTML, POSIX sh fallback)"; \
	fi
else
$(UI_HEADER): $(UI_HTML) $(GEN_UI) | $(BUILD_DIR)
	@$(PYTHON) "$(GEN_UI)" --input "$(UI_HTML)" --output "$(UI_HEADER)"
endif

# QNX-Pulse daemon: /dev/pulse resmgr + /proc inspector + embedded HTTP/SSE
# cockpit. -I$(BUILD_DIR) picks up the generated pulse_ui_asset.h; -lsocket is
# required for the QNX BSD socket calls in the HTTP thread.
$(APP): $(APP_SRC) $(PROTOCOL) $(UI_HEADER) | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) -I"$(BUILD_DIR)" $(CFLAGS) $< -o $@ $(LDFLAGS) $(LDFLAGS_PULSED)
	@echo built: $@

$(STRESS): $(STRESS_SRC) $(PROTOCOL) | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ $(LDFLAGS)
	@echo built: $@

$(BUILD_DIR):
	@$(MKDIR_BUILD)

# Package the binaries as a tar so run-qemu.sh / run-qemu.ps1 can attach it as
# a second raw IDE disk (/dev/hd1 in the guest). The archive holds bare file
# names, so the guest can untar it straight into /data/home/root.
#
# Modes matter: `tar -cf` records whatever the host filesystem reports, and on
# Windows the cross-compiled binaries are not executable files at all, so a
# plain archive extracts as 0644 and the guest needs `chmod +x`. The Python
# helper writes every member with mode 0755 and re-reads the archive to prove
# it, so `tar -xf /dev/hd1` produces runnable binaries. If the interpreter is
# unavailable the recipe degrades to `tar -cf` and says so.
ifeq ($(POSIX_SH),1)
package: all
	@if [ -n "$(PYTHON)" ] && $(PYTHON) "$(PACKAGER)" --output "$(PAYLOAD)" --directory "$(BUILD_DIR)" \
	    --mode 755 $(notdir $(BINARIES)); then \
	  :; \
	else \
	  echo "[WARN] no working Python interpreter - falling back to plain tar -cf;" >&2; \
	  echo "[WARN] the guest may need 'chmod +x' after extraction." >&2; \
	  tar -cf "$(PAYLOAD)" -C "$(BUILD_DIR)" $(notdir $(BINARIES)) || exit 1; \
	fi
	@echo packaged: $(PAYLOAD) [$(notdir $(BINARIES))]
	@tar -tvf "$(PAYLOAD)"
else
package: all
	@$(PYTHON) "$(PACKAGER)" --output "$(PAYLOAD)" --directory "$(BUILD_DIR)" --mode 755 $(notdir $(BINARIES)) || (echo [WARN] no working Python interpreter - falling back to plain tar -cf & tar -cf "$(PAYLOAD)" -C "$(BUILD_DIR)" $(notdir $(BINARIES)))
	@echo packaged: $(PAYLOAD) [$(notdir $(BINARIES))]
	@tar -tvf "$(PAYLOAD)"
endif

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
