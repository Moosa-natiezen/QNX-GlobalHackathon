# ---------------------------------------------------------------------------
# Minimal GNU Make build for the QNX 8.0 smoke test.
#
#   source scripts/verify-env.sh     # exports QNX_HOST / QNX_TARGET / PATH
#   make                             # -> build/hello_qnx  (QNX x86_64 ELF)
#   make clean
#
# Override the variant with:  make QNX_ARCH=gcc_ntoaarch64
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

.PHONY: all clean check-env verify
all: check-env $(TARGET)

# Fail with a pointer to the SDK instead of a bare "qcc: command not found".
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

$(TARGET): $(SRC) | $(BUILD_DIR)
	$(CC) $(CFLAGS) $< -o $@ $(LDFLAGS)
	@echo "built: $@"
	@file $@ 2>/dev/null || true

$(BUILD_DIR):
	mkdir -p $@

# Re-check the produced binary really is a QNX Neutrino ELF.
verify: $(TARGET)
	@file $(TARGET)
	@case "$$(file -b $(TARGET))" in \
	  *QNX*) echo "OK: $(TARGET) is a QNX Neutrino binary" ;; \
	  *) echo "error: $(TARGET) is not a QNX Neutrino binary" >&2; exit 1 ;; \
	esac

clean:
	rm -rf $(BUILD_DIR)
