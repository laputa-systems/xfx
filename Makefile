export TMPDIR := $(CURDIR)/.work/tmp
unexport XSH_MODULE_PATH XSH_DEV
export XSH_PREPARED_CACHE := off
BUILDLIB_ZIP ?= $(TMPDIR)/buildlib-xsh.zip
XMCP_REPO ?= $(CURDIR)/../laputa-systems/xmcp
XSH_ROOT := $(TMPDIR)/xsh
TOOLS := $(XSH_ROOT)/target/debug

.PHONY: tools check substrate baseline modules
tools:
	revision=$$(git -C "$(XSH_ROOT)" rev-parse HEAD) && test "$$revision" = c4642db97e68af279c312f9dee30a606de4d8eae
	dirty=$$(git -C "$(XSH_ROOT)" status --porcelain) && test -z "$$dirty"
	$(MAKE) -C "$(XSH_ROOT)" build

check: tools
	"$(TOOLS)/xsht" check dev tests $(wildcard src/vertical)
	"$(TOOLS)/xsht" lint dev tests $(wildcard src/vertical)
	"$(TOOLS)/xsht" test

substrate: check
	printf '%s  %s\n' 006224af85c529fd5c85f019d8daeffcc865952945237b705bac736f98dbc0ee dev/substrate.json | sha256sum -c -
	cd "$(XSH_ROOT)" && "$(TOOLS)/xsht" test -j 3 --exact-ids-file "$(CURDIR)/dev/substrate.json"

baseline: tools
	sha256sum -c conformance/inputs.sha256
	"$(TOOLS)/xsh" dev/baseline.xsh -- "$(HOME)/.local/bin/fx"
	"$(TOOLS)/xsh" dev/registration.xsh -- "$(HOME)/.local/bin/bun" "$(HOME)/.local/bin/jaq" "$(HOME)/.local/bin/python3"

modules: tools
	"$(TOOLS)/xsh" dev/modules.xsh -- "$(XMCP_REPO)" "$(TOOLS)" "$(BUILDLIB_ZIP)"

X1_USR ?= $(HOME)/usr/.work/wt/hillclimb-score
export X1_USR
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
