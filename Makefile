HOLDIR ?= $(HOLBUILD_HOLDIR)
HOLBUILD_KEEP_TEST_LOGS ?=
POLYC ?= polyc
POLY ?= $(dir $(realpath $(shell command -v $(POLYC))))poly
PREFIX ?= $(HOME)/.local
BINDIR ?= $(PREFIX)/bin
DATADIR ?= $(PREFIX)/share/holbuild
MANDIR ?= $(PREFIX)/share/man/man1
BASHCOMPDIR ?= $(PREFIX)/share/bash-completion/completions
ZSHCOMPDIR ?= $(PREFIX)/share/zsh/site-functions
FISHCOMPDIR ?= $(PREFIX)/share/fish/vendor_completions.d
VENDORED_HOL_FILES := $(shell sed 's|^|vendor/hol/|' vendor/hol/FILES)
RUNTIME_SOURCES := sml/ahead_load_runtime.sml sml/checkpoint_save_runtime.sml sml/holbuild_runtime.sml sml/deferred_proofs_runtime.sml \
	sml/fingerprint_runtime.sml sml/proof_runtime.sml sml/probe_points_runtime.sml sml/termination_checkpoint_runtime.sml sml/tactic_compat_runtime.sml sml/diagnostic_limits.sml sml/sha256.sml sml/bounded_output.sml \
	sml/spawn.sml sml/temp_path.sml sml/hash.sml sml/proof_ir_types.sml sml/proof_ir.sml \
	$(wildcard sml/analyser/*.sml)
NON_RUNTIME_SOURCES := $(filter-out $(RUNTIME_SOURCES),$(wildcard sml/*.sml sml/*/*.sml))

.PHONY: all check-vendored-hol install uninstall test golden-key-dump-check clean

all: bin/holbuild

GOLDEN_KEY_BASELINE := tests/golden/key-dumps

golden-key-dump-check: bin/holbuild
	@tmp=$$(mktemp -d); trap 'rm -rf "$$tmp"' EXIT; \
	HOLDIR="$(HOLDIR)" HOLBUILD_HOLDIR="$(HOLBUILD_HOLDIR)" tests/golden-key-dump.sh capture "$$tmp"; \
	tests/golden-key-dump.sh diff "$(GOLDEN_KEY_BASELINE)" "$$tmp";

check-vendored-hol:
	@test -s vendor/hol/REV || (echo "missing vendor/hol/REV" >&2; exit 1)
	@while IFS= read -r file; do \
		case "$$file" in ''|'#'*) continue ;; esac; \
		test -f "vendor/hol/$$file" || { echo "missing vendored HOL file: vendor/hol/$$file" >&2; exit 1; }; \
	done < vendor/hol/FILES

# polyc's own compile step, but with one GC thread: Poly/ML 5.9.2 can abort
# with more than ~100 GC threads (polyml/polyml#327). polyc then links.
# sml/driver_main.c replaces libpolymain's main (see the file for why). polyc
# links one input, so both objects go in an archive, from which the linker takes
# that main before reaching libpolymain's. Merging them with ld -r instead made
# GNU ld's LTO plugin crash in some final links.
# Poly/ML's --error-exit leaves warnings nonfatal. Driver files are loaded
# by relative sml/ paths, and vendored files by absolute paths.
bin/holbuild: Makefile $(NON_RUNTIME_SOURCES) $(RUNTIME_SOURCES) sml/driver_main.c vendor/hol/REV vendor/hol/FILES $(VENDORED_HOL_FILES) | check-vendored-hol
	@mkdir -p bin
	@status=0; output=$$(printf '%s\n' \
		'val () = PolyML.Compiler.reportDiscardNonUnit := true;' \
		'val () = use "sml/holbuild-script.sml"; val () = PolyML.export("$@.ml.o", main);' | \
		HOLBUILD_COMPILE_DATADIR="$(abspath $(DATADIR))" $(POLY) -q --error-exit --gcthreads=1 2>&1) || status=$$?; \
	if [ -n "$$output" ]; then printf '%s\n' "$$output"; fi; \
	test "$$status" -eq 0 || exit "$$status"; \
	if printf '%s\n' "$$output" | grep -Eq '^sml/.*:[0-9]+(\.[0-9]+-[0-9]+)?: warning:'; then \
		rm -f $@.ml.o; exit 1; \
	fi
	$(CC) -c -o $@.main.o sml/driver_main.c
	rm -f $@.o
	$(AR) rcs $@.o $@.ml.o $@.main.o
	$(POLYC) -o $@ $@.o
	rm -f $@.o $@.ml.o $@.main.o

install: bin/holbuild
# Custom layouts can't locate their data relative to the executable. Re-export
# with this install's DATADIR even if an earlier make used different options.
ifneq ($(abspath $(DATADIR)),$(abspath $(BINDIR)/../share/holbuild))
	$(MAKE) -B bin/holbuild
endif
	install -d "$(DESTDIR)$(BINDIR)" "$(DESTDIR)$(DATADIR)/copyrights" "$(DESTDIR)$(MANDIR)"
	install -m 755 bin/holbuild "$(DESTDIR)$(BINDIR)/holbuild"
	install -m 644 man/holbuild.1 "$(DESTDIR)$(MANDIR)/holbuild.1"
	install -m 644 vendor/hol/copyrights/smlnj.txt "$(DESTDIR)$(DATADIR)/copyrights/smlnj.txt"
	install -m 644 vendor/hol/copyrights/sml-toml "$(DESTDIR)$(DATADIR)/copyrights/sml-toml"
	install -m 644 vendor/hol/COPYRIGHT "$(DESTDIR)$(DATADIR)/copyrights/hol4.txt"
	install -m 644 LICENSE "$(DESTDIR)$(DATADIR)/LICENSE"
	@for file in $(RUNTIME_SOURCES); do \
		install -d "$(DESTDIR)$(DATADIR)/$$(dirname "$$file")"; \
		install -m 644 "$$file" "$(DESTDIR)$(DATADIR)/$$file" || exit; \
	done
	install -m 644 sml/mcp_json.sml "$(DESTDIR)$(DATADIR)/sml/mcp_json.sml"
	install -m 644 sml/mcp_script.sml "$(DESTDIR)$(DATADIR)/sml/mcp_script.sml"
	install -d "$(DESTDIR)$(DATADIR)/sml/mcp"
	install -m 644 sml/mcp/output_limit.sml "$(DESTDIR)$(DATADIR)/sml/mcp/output_limit.sml"
	install -d "$(DESTDIR)$(DATADIR)/sml/mcp_worker"
	install -m 644 sml/mcp_worker/*.sml "$(DESTDIR)$(DATADIR)/sml/mcp_worker/"
	install -d "$(DESTDIR)$(DATADIR)/skills/holbuild-mcp"
	install -m 644 skills/holbuild-mcp/SKILL.md "$(DESTDIR)$(DATADIR)/skills/holbuild-mcp/SKILL.md"
	install -d "$(DESTDIR)$(BASHCOMPDIR)" "$(DESTDIR)$(ZSHCOMPDIR)" "$(DESTDIR)$(FISHCOMPDIR)"
	install -m 644 completions/holbuild.bash "$(DESTDIR)$(BASHCOMPDIR)/holbuild"
	install -m 644 completions/_holbuild "$(DESTDIR)$(ZSHCOMPDIR)/_holbuild"
	install -m 644 completions/holbuild.fish "$(DESTDIR)$(FISHCOMPDIR)/holbuild.fish"

uninstall:
	rm -f "$(DESTDIR)$(BINDIR)/holbuild" "$(DESTDIR)$(MANDIR)/holbuild.1" "$(DESTDIR)$(DATADIR)/copyrights/smlnj.txt" \
		"$(DESTDIR)$(DATADIR)/copyrights/sml-toml" "$(DESTDIR)$(DATADIR)/copyrights/hol4.txt" "$(DESTDIR)$(DATADIR)/LICENSE"
	@for file in $(RUNTIME_SOURCES); do rm -f "$(DESTDIR)$(DATADIR)/$$file"; done
	rm -f "$(DESTDIR)$(DATADIR)/sml/mcp_json.sml" "$(DESTDIR)$(DATADIR)/sml/mcp_script.sml" \
		"$(DESTDIR)$(DATADIR)/sml/mcp/output_limit.sml" "$(DESTDIR)$(DATADIR)/sml/mcp_worker/"*.sml \
		"$(DESTDIR)$(DATADIR)/skills/holbuild-mcp/SKILL.md"
	rm -f "$(DESTDIR)$(BASHCOMPDIR)/holbuild" "$(DESTDIR)$(ZSHCOMPDIR)/_holbuild" "$(DESTDIR)$(FISHCOMPDIR)/holbuild.fish"

test: bin/holbuild
	HOLBUILD_KEEP_TEST_LOGS="$(HOLBUILD_KEEP_TEST_LOGS)" HOLDIR="$(HOLDIR)" tests/run.sh $(TESTS)
ifeq ($(strip $(TESTS)),)
	$(MAKE) golden-key-dump-check
endif

clean:
	rm -f bin/holbuild bin/holbuild.o bin/holbuild.ml.o bin/holbuild.main.o
	rmdir bin 2>/dev/null || true
