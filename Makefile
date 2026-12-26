export TMPDIR := $(shell mkdir -p '$(CURDIR)/.work/tmp' && realpath '$(CURDIR)/.work/tmp')
unexport XSH_MODULE_PATH XSH_DEV
export XSH_PREPARED_CACHE := off
HOST_SYSTEM := $(shell uname -s)
HOST_MACHINE := $(shell uname -m)
ifeq ($(HOST_SYSTEM),Darwin)
  ifeq ($(HOST_MACHINE),arm64)
    XFX_RUNTIME_TARGET := aarch64-apple-darwin
  endif
else ifeq ($(HOST_SYSTEM),Linux)
  ifeq ($(HOST_MACHINE),aarch64)
    XFX_RUNTIME_TARGET := aarch64-linux-musl
  else ifeq ($(HOST_MACHINE),x86_64)
    XFX_RUNTIME_TARGET := x86_64-linux-musl
  endif
endif
ifeq ($(XFX_RUNTIME_TARGET),)
$(error unsupported host for XSH runtime asset: $(HOST_SYSTEM) $(HOST_MACHINE))
endif
RUNTIME_ASSET ?= $(TMPDIR)/xsh-release-52c07face589edfd1638557c3671e714f11185bc-$(XFX_RUNTIME_TARGET)
XMCP_ARCHIVE ?= $(CURDIR)/conformance/x3/xmcp-modules.zip
MODULES_PATH := $(CURDIR)/.work/tmp/x3-modules-cache/buildlib-xsh/buildlib-5a3a2660d4c753d26903ddb1c12cc4170b0d530cb4f9765d1a3038bac010daeb
XSH_ROOT := $(TMPDIR)/xsh
TOOLS := $(XSH_ROOT)/target/debug

.PHONY: tools check substrate baseline modules
tools:
	revision=$$(git -C "$(XSH_ROOT)" rev-parse HEAD) && test "$$revision" = 52c07face589edfd1638557c3671e714f11185bc
	dirty=$$(git -C "$(XSH_ROOT)" status --porcelain) && test -z "$$dirty"
	$(MAKE) -C "$(XSH_ROOT)" build

check: tools modules
	XSH_MODULE_PATH="$(MODULES_PATH)" "$(TOOLS)/xsht" check dev tests $(wildcard src) $(wildcard bootstrap/*.xsh)
	XSH_MODULE_PATH="$(MODULES_PATH)" "$(TOOLS)/xsht" lint dev tests $(wildcard src) $(wildcard bootstrap/*.xsh)
	XSH_MODULE_PATH="$(MODULES_PATH)" "$(TOOLS)/xsht" test

substrate: check
	printf '%s  %s\n' 006224af85c529fd5c85f019d8daeffcc865952945237b705bac736f98dbc0ee dev/substrate.json | sha256sum -c -
	cd "$(XSH_ROOT)" && "$(TOOLS)/xsht" test -j 3 --exact-ids-file "$(CURDIR)/dev/substrate.json"

baseline: tools
	sha256sum -c conformance/inputs.sha256
	"$(TOOLS)/xsh" dev/baseline.xsh -- "$(HOME)/.local/bin/fx"
	"$(TOOLS)/xsh" dev/registration.xsh -- "$(HOME)/.local/bin/bun" "$(HOME)/.local/bin/jaq" "$(HOME)/.local/bin/python3"

modules: tools
	"$(TOOLS)/xsh" dev/modules.xsh -- "$(CURDIR)" "$(XMCP_ARCHIVE)" "$(RUNTIME_ASSET)" "$(TMPDIR)/x3-modules-cache"

export X1_ROOT := $(CURDIR)
export X1_REVIEW := $(REVIEW)
OPERATIONS := init status next brief claim recover unit replay sweep accept land qualify
.PHONY: $(OPERATIONS)
$(OPERATIONS): tools
	sha256sum -c conformance/inputs.sha256
	"$(TOOLS)/xsh" dev/campaign.xsh -- "$@" "$(UNIT)" "$(CANDIDATE)" "$(LEASE)" "$(FOCUS)"

.PHONY: controls
controls: tools
	"$(TOOLS)/xsh" dev/controls.xsh

.PHONY: x4-closing x6-closing
x4-closing: tools modules
	"$(TOOLS)/xsh" dev/closing.xsh -- x4 "$(CURDIR)" "$(shell git rev-parse HEAD)" "$(FOCUS)" full

x6-closing: tools modules
	"$(TOOLS)/xsh" dev/closing.xsh -- x6 "$(CURDIR)" "$(shell git rev-parse HEAD)" "$(FOCUS)" tests-only
