export TMPDIR := $(CURDIR)/.work/tmp
XSH_ROOT := $(TMPDIR)/xsh
TOOLS := $(XSH_ROOT)/target/debug

.PHONY: tools check substrate baseline
tools:
	revision=$$(git -C "$(XSH_ROOT)" rev-parse HEAD) && test "$$revision" = c4642db97e68af279c312f9dee30a606de4d8eae
	dirty=$$(git -C "$(XSH_ROOT)" status --porcelain) && test -z "$$dirty"
	$(MAKE) -C "$(XSH_ROOT)" build

check: tools
	"$(TOOLS)/xsht" check dev tests
	"$(TOOLS)/xsht" lint dev tests
	"$(TOOLS)/xsht" test

substrate: check
	cd "$(XSH_ROOT)" && "$(TOOLS)/xsht" test -j 3 --exact-ids-file "$(CURDIR)/dev/substrate.json"

baseline: tools
	"$(TOOLS)/xsh" dev/baseline.xsh -- "$(HOME)/.local/bin/fx"
