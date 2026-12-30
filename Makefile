# ═══════════════════════════════════════════════════════════════════
# SDK resolution
#
# Uses fvm by default (.fvmrc pins the version). Contributors without
# fvm can override:  make check DART=dart FLUTTER=flutter
# ═══════════════════════════════════════════════════════════════════

DART    ?= fvm dart
FLUTTER ?= fvm flutter

# SDK=floor runs a target with the Dart of the pubspec's lower bound. A CI row
# has it installed by `fvm-floor: true`, which names its program in
# FVM_FLOOR_DART; a developer names any older Dart there.
ifeq ($(SDK),floor)
ifeq ($(strip $(FVM_FLOOR_DART)),)
$(error SDK=floor needs FVM_FLOOR_DART, the path of the floor SDK's dart)
endif
DART := $(FVM_FLOOR_DART)
endif
TEST_RESULTS_DIR ?= test-results
# The row's machine factor, passed by the row as SLOWDOWN=<n>: 1 on the reference machine.
SLOWDOWN ?= 1
export SLOWDOWN
TIMEOUT := --timeout=$(SLOWDOWN)x
# What a compiled run does with the law of test/batteries/blocking_battery.dart, how
# long one call may hold the isolate: judged, or printed, which writes how near each
# call came to the limit and fails nothing. The rows of CI set printed: a shared
# machine stops at times of its own.
BLOCK_LAW ?= judged
ifeq ($(filter judged printed,$(BLOCK_LAW)),)
$(error BLOCK_LAW must be judged or printed, not $(BLOCK_LAW))
endif
export BLOCK_LAW
VERBOSE := $(if $(CI),--verbose,)

.PHONY: check hooks support support-write support-lock doc-samples doc-samples-write doc-samples-web \
        analyze analyze-example analyze-floor lint-shell platforms format test-guards words-guard \
        test test-unit test-web test-compat-long test-cross-version compat-fixtures compat-web-fixtures compat-sealed-fixtures compat-manifest test-device test-tools test-downgrade test-example test-byob verify-example \
        archive archive-write test-headroom ask-mutation interface-members needs-write seal-vectors bench-seal migration-before migration-after migration-cases clean

# ═══════════════════════════════════════════════════════════════════
# § 1 — Gate
#
# make check    Full local gate before PR.
# make hooks    Activate the repo's git hooks (commit-msg, pre-commit).
#               Run once after cloning — they stay dormant otherwise.
#               Idempotent.
# ═══════════════════════════════════════════════════════════════════

# Written by hand: a new check of tool/support.yaml is added here too.
check: lint-shell analyze analyze-floor platforms test-guards support archive test-unit test-tools test-downgrade analyze-example test-example test-byob test-web
	@if [ -s $(NOT_RUN_LOG) ]; then echo "=== make check: not green, these did not run ==="; cat $(NOT_RUN_LOG); exit 1; fi

# A target that uses cellar_ciphers cannot run where that package cannot be
# had (tool/resolve_cipher_package.sh). By itself it then fails with one line.
# Under `make check` the rest runs on, and the check fails at its end with the
# list of what did not run.
NOT_RUN_LOG := $(TEST_RESULTS_DIR)/not-run
IN_CHECK := $(filter check,$(MAKECMDGOALS))
$(if $(IN_CHECK),$(shell rm -f $(NOT_RUN_LOG); mkdir -p $(TEST_RESULTS_DIR)))
define WITH_CIPHERS
rc=0; DART="$(DART)" NOT_RUN_LOG="$(if $(IN_CHECK),$(NOT_RUN_LOG))" bash tool/resolve_cipher_package.sh $@ $(1) || rc=$$?; \
if [ $$rc -eq 3 ] && [ -n "$(IN_CHECK)" ]; then exit 0; fi; \
if [ $$rc -ne 0 ]; then exit 1; fi
endef

# The support file against what was written from it: the jobs of checks.yml,
# the `check:` line above and docs/SUPPORT.md. `make
# support-write` writes them again after a change of tool/support.yaml.
# `make support-lock` writes tool/support.lock.json again: the makers' tables
# at the pins of tool/versions.env (it downloads them) and the outside calls
# of the seam folders. Run it after a pin moves or a seam file changes.
# The support tool runs its pub get from its own tree, which in CI is the
# action checkout outside this package; support_dart.sh runs the Dart command
# from the package root so `fvm dart` finds .fvmrc.
SUPPORT_DART = bash $(CURDIR)/tool/support_dart.sh $(DART)
support:
	@$(DART) pub get > /dev/null
	@DART="$(SUPPORT_DART)" bash tool/ci_tool.sh tool/support_matrix/support.sh check
support-write:
	@$(DART) pub get > /dev/null
	@DART="$(SUPPORT_DART)" bash tool/ci_tool.sh tool/support_matrix/support.sh write
support-lock:
	@$(DART) pub get > /dev/null
	@DART="$(SUPPORT_DART)" bash tool/ci_tool.sh tool/support_matrix/lock.sh

hooks:
	@bash tool/ci_tool.sh tool/ci/install_hooks.sh

# ═══════════════════════════════════════════════════════════════════
# § 2 — Analyze
#
# make format         Format in place (analyze also formats; this is the
#                     standalone entry).
# make analyze        Resolve, format, analyze at --fatal-infos. Resolve runs
#                     FIRST because `dart format` reads the resolved language
#                     version — an unresolved tree formats differently.
#                     Locally format fixes in place; under CI a diff fails.
#                     Analysis is the shared analyze_core.sh (canonical in
#                     whuppi/ci, stamped into tool/) — a suppression-comment
#                     ban + dart analyze --fatal-infos over lib, test, tool
#                     and example; an INFO fails like an error.
# make analyze-floor  Resolve to the OLDEST in-range dependencies and
#                     analyze the shipped code (lib only). The lower bounds
#                     are only honest if the code analyzes against them.
#                     Snapshots and restores the lock so a local run leaves
#                     the tree clean.
# make platforms      Gate pub.dev platform support via the shared
#                     platforms_gate.sh: pana (pinned in tool/versions.env)
#                     must report all six platforms — a regression like an
#                     unconditional dart:io import silently drops web (the
#                     conditional re-exports in backends/ are what it
#                     protects).
# make lint-shell     Shell portability gate via the shared lint_shell.sh:
#                     shellcheck + a bash-3.2 + BSD scan over every tracked
#                     script and workflow run block.
# make words-guard    Retired words in comments and docs, through the words
#                     guard of whuppi/ci (tool/words.tsv); a new one fails.
# ═══════════════════════════════════════════════════════════════════

# cellar's own Dart: what `format` and `analyze` read. The Dart under tool/ is
# stamped from whuppi/ci, where it is formatted, analyzed and tested: formatting
# it here would make every copy drift, and analyzing it here needs the tool's
# own packages, which a run that only analyzes has not fetched.
FORMAT_DIRS := lib test example

format:
	@$(DART) format $(FORMAT_DIRS)

# example_flutter is a Flutter package of its own, and test/example a Dart one.
# Both use cellar_ciphers, so `analyze-example` reads each by itself. APP_FORMAT_DIRS
# formats the app's Dart. lib/tour.dart is a byte copy of example/main.dart,
# formatted with it: its analysis is the analysis of that file, which belongs
# to no package.
APP_FORMAT_DIRS := example_flutter/lib example_flutter/integration_test

analyze:
	@echo "=== Dart: pub get ==="
	@$(DART) pub get
	@rm -rf test/byob_example/.dart_tool test/doc_samples/.dart_tool test/downgrade_100/.dart_tool test/example/.dart_tool
	@cd test/byob_example && $(DART) pub get >/dev/null
	@cd test/doc_samples && $(DART) pub get >/dev/null
	@cd test/downgrade_100 && $(DART) pub get >/dev/null
	@echo "=== Dart: format ==="
	@if [ -n "$$CI" ]; then \
	  $(DART) format --set-exit-if-changed $(FORMAT_DIRS) $(APP_FORMAT_DIRS); \
	else \
	  $(DART) format $(FORMAT_DIRS) $(APP_FORMAT_DIRS); \
	fi
	@echo "=== Dart: analyze (shared core) ==="
	@DART="$(DART)" FLUTTER="$(FLUTTER)" ANALYZE_DIRS="lib test" EXAMPLE_DIR="" bash tool/ci_tool.sh tool/analyze_core.sh

# The two packages of the example, which need cellar_ciphers: a target of its
# own, so that `analyze` never passes over a part it did not read.
analyze-example:
	@echo "=== Dart: analyze (the example, on phones and on the VM) ==="
	@$(call WITH_CIPHERS,example_flutter); \
	(cd example_flutter && $(FLUTTER) pub get >/dev/null && $(FLUTTER) analyze --fatal-infos)
	@$(call WITH_CIPHERS,test/example); \
	(cd test/example && $(DART) analyze --fatal-infos)

analyze-floor:
	@$(DART) pub get >/dev/null
	@cp pubspec.lock .pubspec.lock.floor-backup; \
	$(DART) pub downgrade >/dev/null && $(DART) analyze --fatal-infos lib; rc=$$?; \
	mv .pubspec.lock.floor-backup pubspec.lock; \
	$(DART) pub get >/dev/null 2>&1 || true; \
	if [ $$rc -eq 0 ]; then echo "✓ floor analyze clean (lockfile restored)"; fi; \
	exit $$rc

platforms:
	@DART="$(DART)" bash tool/ci_tool.sh tool/platforms_gate.sh

lint-shell:
	@bash tool/ci_tool.sh tool/lint_shell.sh

# ═══════════════════════════════════════════════════════════════════
# § 2b — Test-suite guards
#
# make test-guards   Mechanical rules over the suite itself:
#                    - the changelog shape and the migration guide: the
#                      newest breaking entry has its section in
#                      docs/MIGRATION.md (floor 2.0.0)
#                    - package:web / dart:js_interop only under
#                      test/platform/web/ or the web suite (the VM
#                      suites must compile without a browser target)
#                    - no dart:ffi outside the FileSystemOs seam in lib/ and
#                      the two folders of test/platform/native/ that test a
#                      binding itself, unix_ffi/ and win32_ffi/ — every
#                      other test drives the seam, not the syscalls (rule P9
#                      of test/guards/layout_rules.dart)
#                    - dart:io in lib/src/backends/file_system/ only under
#                      os/ (the backend may import FileSystemException
#                      alone, to catch what the port throws)
#                    - every test is bounded by a factor, never a fixed
#                      duration, and the default bound is one number in
#                      two files (test/guards/test_bounds_test.dart, run
#                      first)
#                    - no empty directories in lib/ or test/ —
#                      incomplete or superseded work
#                    - no 64-bit ByteData accessors anywhere — dart2js
#                      has none, and the suite runs in real Chrome
#                    - no same-named test files in different
#                      directories — merge at the location mirroring
#                      lib/
#                    - dart:io only in test/platform/native/,
#                      test/stress/, the runners, test/guards/, or a
#                      file marked 'vm-only: <reason>'
#                    - the metadata names a layer keeps in a record written
#                      as a string only in lib/src/rules/reserved_metadata.dart
#                      or a format spec under lib/src/format/specs/, the one
#                      home of a stored name (the core file takes its values
#                      from the spec)
#                    - no type test, cast or pattern (`case`, a switch
#                      arm, an object pattern) naming VolumeHost,
#                      ChunkStore or StoredBytesReporter in lib/
#                      — what a backend can
#                      do is read from its capabilities value
#                    - no `web.window` and no `window.` in lib/ — the
#                      web backend reaches IndexedDB, the lock manager
#                      and URL through the global scope, so it loads in
#                      a worker
#                    - no `throw UnsupportedError` or `throw UnimplementedError`
#                      in lib/ outside a *_unsupported.dart — what a backend may
#                      lack is a BackendCapabilities field, never a throw
#                    - no *_test.dart outside test/runners/ and
#                      test/guards/ — suites are batteries, runners are
#                      the entry points
#                    - every battery imported by the native suite and
#                      the web suite; a test/platform/web/ battery is
#                      web-suite only; a test/platform/native/ battery
#                      is in one of the native file system
#                      runners and in no other; a
#                      test/stress/ battery is
#                      native-stress-runner only
#                    - no test sets Directory.current — the runner files
#                      are isolates of one process, with one current folder
# make doc-samples   Every Dart sample of the README equals a region of a
#                    file under test/doc_samples/ (part of test-guards).
# make doc-samples-write  Fills the README's samples from those files.
# make doc-samples-web    Builds the samples under web/ with dart2js
#                    (part of test-guards).
# ═══════════════════════════════════════════════════════════════════

# The files that run the batteries of test/platform/native/, each battery in one.
FILE_SYSTEM_RUNNERS := test/runners/native_file_system_runner_test.dart test/runners/native_earlier_stores_runner_test.dart test/runners/native_committed_stores_runner_test.dart

words-guard:
	@bash tool/ci_tool.sh tool/words_guard.sh

# `--only README.md` goes when the last document has moved to the tool.
doc-samples:
	@DART="$(DART)" bash tool/ci_tool.sh tool/doc_samples/doc_samples.sh check --only README.md
doc-samples-write:
	@DART="$(DART)" bash tool/ci_tool.sh tool/doc_samples/doc_samples.sh write --only README.md
doc-samples-web:
	@cd test/doc_samples && $(DART) pub get > /dev/null
	@DART="$(DART)" bash tool/ci_tool.sh tool/doc_samples/doc_samples.sh web

# Two guards read the published 1.0.0 out of the pub cache
# (tool/compat/migration_samples.dart), so the target fetches it first.
test-guards: words-guard doc-samples doc-samples-web
	@cd test/downgrade_100 && $(DART) pub get > /dev/null
	@$(DART) test $(TIMEOUT) test/guards -p vm --concurrency=1
	@bash tool/ci_tool.sh tool/check_changelog_shape.sh
	@./tool/check_migration.sh
	@bad=$$(grep -rln "package:web/\|dart:js_interop" test/ --include="*.dart" \
	  | grep -v "^test/runners/web_runner_test.dart" \
	  | grep -v "^test/runners/web_no_writable_runner_test.dart" \
	  | grep -v "^test/runners/web_no_blob_put_runner_test.dart" \
	  | grep -v "^test/platform/web/" | grep -v "^test/doc_samples/" | grep -v "^test/downgrade_100/" || true); \
	if [ -n "$$bad" ]; then \
	  echo "browser-only import outside test/platform/web/ or the web"; \
	  echo "runner — everything else must compile without a browser:"; \
	  echo "$$bad"; exit 1; fi
	@bad=$$(grep -rlE "import 'dart:io'" lib/src/backends/file_system --include="*.dart" \
	  | grep -v "^lib/src/backends/file_system/os/" \
	  | while read -r f; do \
	      grep -E "import 'dart:io'" "$$f" | grep -qvE "^import 'dart:io' show FileSystemException;$$" && echo "$$f"; \
	    done || true); \
	if [ -n "$$bad" ]; then \
	  echo "dart:io outside lib/src/backends/file_system/os/ — every file"; \
	  echo "operation goes through the FileSystemOs port:"; \
	  echo "$$bad"; exit 1; fi
	@bad=$$(grep -rlE "package:(test|matcher|test_api)/" lib/ --include="*.dart" || true); \
	if [ -n "$$bad" ]; then \
	  echo "a test framework imported under lib/ — package:cellar/testing.dart"; \
	  echo "brings its own kit, so no framework is a dependency:"; \
	  echo "$$bad"; exit 1; fi
	@bad=$$(grep -rlE "dart:io|dart:js_interop|package:web/" lib/testing.dart lib/src/testing --include="*.dart" || true); \
	if [ -n "$$bad" ]; then \
	  echo "a platform library in the testing library — it is the same on"; \
	  echo "every platform:"; \
	  echo "$$bad"; exit 1; fi
	@empty=$$(find lib test -name .dart_tool -prune -o -type d -empty -print); \
	if [ -n "$$empty" ]; then \
	  echo "empty directories — incomplete or superseded work, delete them:"; \
	  echo "$$empty"; exit 1; fi
	@bad=$$(grep -rln "etUint64\|etInt64" lib/ example/lib test/ --include="*.dart" || true); \
	if [ -n "$$bad" ]; then \
	  echo "64-bit ByteData accessors — dart2js has none; use two 32-bit"; \
	  echo "halves (~/ and % 0x100000000):"; \
	  echo "$$bad"; exit 1; fi
	@bad=$$(grep -rnE "web\.window|window\." lib/ --include="*.dart" || true); \
	if [ -n "$$bad" ]; then \
	  echo "the window object in lib/ — IndexedDB, the lock manager and URL"; \
	  echo "come from the global scope, so the backend loads in a worker:"; \
	  echo "$$bad"; exit 1; fi
	@bad=$$(grep -rnE "throw[[:space:]]+(const[[:space:]]+)?(UnimplementedError|UnsupportedError)" lib/ --include="*.dart" \
	  | grep -vE "(_unsupported|/unsupported_system)\.dart:" || true); \
	if [ -n "$$bad" ]; then \
	  echo "a method of StorageBackend works on every backend; what a backend may"; \
	  echo "lack is a BackendCapabilities field, never a throw inside an operation:"; \
	  echo "$$bad"; exit 1; fi
	@dupes=$$(find test -name "*_test.dart" -exec basename {} \; | sort | uniq -d); \
	if [ -n "$$dupes" ]; then \
	  echo "same-named test files in different directories — merge at the"; \
	  echo "location mirroring lib/:"; \
	  echo "$$dupes"; exit 1; fi
	@bad=$$(grep -rlE "import 'dart:io'" test/ --include="*.dart" \
	  | grep -v "^test/runners/" | grep -v "^test/platform/native/" \
	  | grep -v "^test/guards/" | grep -v "^test/stress/" \
	  | while read -r f; do grep -qi "vm-only:" "$$f" || echo "$$f"; done); \
	if [ -n "$$bad" ]; then \
	  echo "dart:io outside test/platform/native/ without a 'vm-only: <reason>'"; \
	  echo "marker — a battery must compile for the browser:"; \
	  echo "$$bad"; exit 1; fi
	@bad=$$(find test -name "*_test.dart" ! -path "test/runners/*" ! -path "test/guards/*" ! -path "test/downgrade_100/*" ! -path "test/example/*"); \
	if [ -n "$$bad" ]; then \
	  echo "Test entry outside test/runners/ and test/guards/ — suites are"; \
	  echo "batteries, runners are the only other *_test.dart entry points:"; \
	  echo "$$bad"; exit 1; fi
	@bad=""; \
	for f in $$(find test -name "*_battery.dart" ! -path "test/stress/*"); do \
	  rel=$${f#test/}; \
	  case "$$f" in \
	    test/platform/web/*) \
	      grep -q "$$rel" test/runners/native_batteries.dart && bad="$$bad$$f (web-only battery in native runner)\n"; \
	      grep -q "$$rel" $(FILE_SYSTEM_RUNNERS) && bad="$$bad$$f (web-only battery in a native file system runner)\n"; \
	      grep -q "$$rel" test/runners/web_batteries.dart \
	        || grep -q "$$rel" test/runners/web_no_blob_put_runner_test.dart \
	        || bad="$$bad$$f (missing from web runner)\n"; ;; \
	    test/platform/native/*) \
	      case "$$(grep -l "$$rel" $(FILE_SYSTEM_RUNNERS) | wc -l | tr -d ' ')" in \
	        1) ;; \
	        0) bad="$$bad$$f (missing from the native file system runners)\n" ;; \
	        *) bad="$$bad$$f (in more than one native file system runner)\n" ;; \
	      esac; \
	      grep -q "$$rel" test/runners/native_batteries.dart && bad="$$bad$$f (vm-only battery in native runner)\n"; \
	      grep -q "$$rel" test/runners/web_batteries.dart && bad="$$bad$$f (vm-only battery in web runner)\n"; ;; \
	    *) \
	      grep -q "$$rel" test/runners/native_batteries.dart || bad="$$bad$$f (missing from native runner)\n"; \
	      grep -q "$$rel" test/runners/web_batteries.dart || bad="$$bad$$f (missing from web runner)\n"; ;; \
	  esac; \
	done; \
	if [ -n "$$bad" ]; then \
	  echo "battery/runner completeness violation:"; \
	  printf "$$bad"; exit 1; fi
	@bad=$$(grep -rnE "Directory\.current[[:space:]]*=[^=]" test/ --include="*.dart" || true); \
	if [ -n "$$bad" ]; then \
	  echo "a test sets the current folder, which the runner files beside it share —"; \
	  echo "name a file below the current folder instead:"; \
	  echo "$$bad"; exit 1; fi
	@bad=""; \
	for f in $$(find test/stress -name "*_battery.dart"); do \
	  rel=$${f#test/}; \
	  grep -q "$$rel" test/runners/native_stress_runner_test.dart || bad="$$bad$$f (missing from native stress runner)\n"; \
	  grep -q "$$rel" test/runners/native_batteries.dart && bad="$$bad$$f (stress battery in native runner)\n"; \
	  grep -q "$$rel" test/runners/web_batteries.dart && bad="$$bad$$f (vm-only battery in web runner)\n"; \
	done; \
	if [ -n "$$bad" ]; then \
	  echo "stress battery/runner violation:"; \
	  printf "$$bad"; exit 1; fi
	@bad=$$(grep -rlE "['\"](encrypted|originalSize)['\"]" lib/ --include="*.dart" \
	  | grep -v "^lib/src/rules/reserved_metadata.dart$$" \
	  | grep -v "^lib/src/format/specs/" || true); \
	if [ -n "$$bad" ]; then \
	  echo "a reserved metadata name written as a string outside"; \
	  echo "lib/src/rules/reserved_metadata.dart — import the constant:"; \
	  echo "$$bad"; exit 1; fi
	@name='(VolumeHost|ChunkStore|StoredBytesReporter)'; \
	pre='(^|[^A-Za-z0-9_])'; post='([^A-Za-z0-9_]|$$)'; \
	bad=$$(grep -rnE \
	  -e "$$pre(is!?|as)[[:space:]]+$$name$$post" \
	  -e "$$pre"'case([^A-Za-z0-9_].*)?[^A-Za-z0-9_]'"$$name$$post" \
	  -e "$$pre$$name[[:space:]]*\\(" \
	  -e "^[[:space:]]*(final[[:space:]]+|var[[:space:]]+)?$$name[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]*(when[[:space:]]|=>)" \
	  -e "\\|\\|[[:space:]]*$$name$$post" \
	  -e "$$pre$$name[[:space:]]*\\|\\|" \
	  lib/ --include="*.dart" || true); \
	if [ -n "$$bad" ]; then \
	  echo "a type test, cast or pattern naming a capability interface —"; \
	  echo "read the backend's capabilities value instead:"; \
	  echo "$$bad"; exit 1; fi
# The worker of the README is a program: this build starts at its `main` and
# generates its code, where doc-samples-web imports the file and calls nothing.
	@cd test/doc_samples && $(DART) compile js -O1 -o .dart_tool/volume_worker.dart.js web/opfs_worker.dart > /dev/null
	@echo "✓ test guards clean"

# ═══════════════════════════════════════════════════════════════════
# § 3 — Test
#
# make test        Unit (VM) + the same batteries in Chrome.
# make test-unit   Every battery + conformance + the native-only
#                  suites (real filesystem, OS seam) on the VM. How long a
#                  call holds the isolate runs once more in a compiled
#                  program, which alone is held to the law (the tag
#                  `blocking`; BLOCK_LAW=printed judges nothing).
# make test-web    The SAME batteries in real Chrome, plus the browser-
#                  only suites (IndexedDB, Blob URLs) — `dart test`, NOT
#                  `flutter test --platform chrome` (CanvasKit hang; see
#                  dart_test.yaml).
# make test-cross-version  A release tag's real code (v1.0.0, on the SDK its
#                  .fvmrc pins; fvm installs the SDK when it is missing) writes
#                  ops 0 to 149 of each seed, and today's code continues them.
#                  Not part of make check. CELLAR_COMPAT_SEEDS picks the seeds.
# make test-compat-long  The compat driver alone, on the VM runners, with seeds
#                  1 to 200 (CELLAR_COMPAT_SEEDS=1..200). Without a seed spec
#                  the driver runs seeds 1 to 4, plus CELLAR_COMPAT_ROTATING
#                  when that is set; CELLAR_COMPAT_SEEDS takes N, a..b or a,b.
#                  The browser suite reads the same settings through a hybrid
#                  file (test/platform/web/compat_seeds_hybrid.dart).
# make compat-sealed-fixtures TAG=<tag>  Writes the committed stores of sealed
#                  objects into test/fixtures/compat/<tag>/, from the code in
#                  this tree: a folder and a part store on the VM, IndexedDB in
#                  Chrome. Run by hand, once for each format; never in check.
# make compat-manifest TAG=<tag>  Writes test/fixtures/compat/<tag>/MANIFEST.json,
#                  or adds a row for each pack that has none.
# ═══════════════════════════════════════════════════════════════════

test: test-unit test-web

test-cross-version:
	@mkdir -p $(TEST_RESULTS_DIR)/cross-version/old_page
	CELLAR_COMPAT_SCRATCH=$(TEST_RESULTS_DIR)/cross-version bash tool/compat/web/build_old_page.sh v1.0.0 $(TEST_RESULTS_DIR)/cross-version/old_page/cellar_1_0_0.js
	CELLAR_COMPAT_SCRATCH=$(TEST_RESULTS_DIR)/cross-version $(DART) test $(TIMEOUT) test/runners/native_file_system_runner_test.dart -t cross-version
	CELLAR_OLD_PAGE_JS=$(TEST_RESULTS_DIR)/cross-version/old_page/cellar_1_0_0.js $(DART) test $(TIMEOUT) -p chrome test/runners/cross_version_web_runner_test.dart -t cross-version
	CELLAR_OLD_PAGE_JS=$(TEST_RESULTS_DIR)/cross-version/old_page/cellar_1_0_0.js $(DART) test $(TIMEOUT) -p chrome -c dart2wasm test/runners/cross_version_web_runner_test.dart -t cross-version
	@$(MAKE) --no-print-directory migration-before DART="$(DART)" FLUTTER="$(FLUTTER)"
	@$(MAKE) --no-print-directory migration-cases DART="$(DART)" FLUTTER="$(FLUTTER)"

# make migration-before  The Before samples of docs/MIGRATION.md compile against
#                  the 1.0.0 tag: tag_worktree.sh checks the tag out under the
#                  test results, with the SDK its .fvmrc pins, the samples are
#                  written into it and analysed there. Part of test-cross-version.
# make migration-after  The After samples compile against lib/, as test-guards
#                  checks them: written under .dart_tool and analysed.
migration-before:
	@set -e; \
	mkdir -p $(TEST_RESULTS_DIR)/migration; \
	tag=$(TEST_RESULTS_DIR)/migration/tag; \
	git worktree remove --force $$tag >/dev/null 2>&1 || true; \
	info=$$(bash tool/compat/tag_worktree.sh v1.0.0 $$tag); \
	dir=$$(printf '%s\n' "$$info" | sed -n 1p); sdk=$$(printf '%s\n' "$$info" | sed -n 2p); \
	out=$$dir/.dart_tool/migration_samples/before; \
	$(DART) run tool/compat/migration_samples.dart before $$out; \
	(cd $$dir && { $$sdk pub get --offline >/dev/null 2>&1 || $$sdk pub get >/dev/null; }); \
	(cd $$dir && $$sdk analyze --format=machine $$out/*.dart > $(CURDIR)/$(TEST_RESULTS_DIR)/migration/before.log 2>&1 || true); \
	git worktree remove --force $$tag >/dev/null 2>&1 || true; git worktree prune; \
	if grep -q '^ERROR|' $(TEST_RESULTS_DIR)/migration/before.log; then \
	  grep '^ERROR|' $(TEST_RESULTS_DIR)/migration/before.log; exit 1; fi; \
	echo "migration-before: every Before sample compiles against v1.0.0"

migration-after:
	@set -e; \
	mkdir -p $(TEST_RESULTS_DIR)/migration; \
	out=.dart_tool/migration_samples/after; \
	$(DART) run tool/compat/migration_samples.dart after $$out; \
	$(DART) analyze --format=machine $$out/*.dart > $(TEST_RESULTS_DIR)/migration/after.log 2>&1 || true; \
	if grep -q '^ERROR|' $(TEST_RESULTS_DIR)/migration/after.log; then \
	  grep '^ERROR|' $(TEST_RESULTS_DIR)/migration/after.log; exit 1; fi; \
	echo "migration-after: every After sample compiles against lib/"

# make migration-cases  The store samples of docs/MIGRATION.md (tool/compat/
#                  migration_cases.yaml) run twice over one seeded folder: the
#                  Before on the 1.0.0 tag, the After on HEAD. Both print every
#                  key with its length, hash and metadata; the outputs must match.
#                  Not part of test-guards. A case not run says why on its line.
migration-cases:
	@set -e; \
	out=$(TEST_RESULTS_DIR)/migration/cases; \
	rm -rf $$out; mkdir -p $$out; \
	tag=$$out/tag; \
	info=$$(bash tool/compat/tag_worktree.sh v1.0.0 $$tag); \
	dir=$$(printf '%s\n' "$$info" | sed -n 1p); sdk=$$(printf '%s\n' "$$info" | sed -n 2p); \
	pkg=$$out/before_pkg; mkdir -p $$pkg/bin; \
	sdkc=$$(sed -n 's/^ *sdk: *\(.*\)$$/\1/p' $$dir/pubspec.yaml | sed -n 1p); \
	printf 'name: migration_before\npublish_to: none\nenvironment:\n  sdk: %s\ndependencies:\n  cellar:\n    path: %s\n' "$$sdkc" "$$dir" > $$pkg/pubspec.yaml; \
	(cd $$pkg && { $$sdk pub get --offline >/dev/null 2>&1 || $$sdk pub get >/dev/null; }); \
	ids=$$($(DART) run tool/compat/migration_samples.dart cases before $$pkg/bin); \
	$(DART) run tool/compat/migration_samples.dart cases after .dart_tool/migration_samples/cases >/dev/null; \
	fail=0; \
	for id in $$(printf '%s\n' "$$ids" | grep -v '^skip'); do \
	  folder=$(CURDIR)/$$out/$$id/store; mkdir -p $$out/$$id; \
	  if ! (cd $$pkg && CASE_FOLDER=$$folder $$sdk run bin/$$id.dart > $(CURDIR)/$$out/$$id.before.txt 2> $(CURDIR)/$$out/$$id.before.err); then \
	    echo "$$id: the Before did not run: $$(tail -2 $(CURDIR)/$$out/$$id.before.err)"; fail=1; continue; fi; \
	  if ! CASE_FOLDER=$$folder $(DART) run .dart_tool/migration_samples/cases/$${id}_after.dart > $$out/$$id.after.txt 2> $$out/$$id.after.err; then \
	    echo "$$id: the After did not run: $$(tail -2 $$out/$$id.after.err)"; fail=1; continue; fi; \
	  if cmp -s $$out/$$id.before.txt $$out/$$id.after.txt; then echo "$$id: same keys on both sides"; \
	  else echo "$$id: the keys differ"; diff $$out/$$id.before.txt $$out/$$id.after.txt | head -20; fail=1; fi; \
	done; \
	printf '%s\n' "$$ids" | grep '^skip' || true; \
	git worktree remove --force $$tag >/dev/null 2>&1 || true; git worktree prune; \
	exit $$fail

# Writes the committed compat fixtures from the release tags' real code, by hand.
# TAG=<tag> names one tag of tool/compat/core/fixture_stacks.dart; without it every
# tag of the table is written. A run whose files are there is skipped.
# Never in check: it writes test/fixtures/compat/ only where a file is missing.
COMPAT_TAGS := $(shell sed -n "s/^  '\([^']*\)': CompatTag.*/\1/p" tool/compat/core/fixture_stacks.dart)

compat-fixtures:
	@mkdir -p $(TEST_RESULTS_DIR)/compat-fixtures
	CELLAR_COMPAT_TAG=$(TAG) CELLAR_COMPAT_SCRATCH=$(TEST_RESULTS_DIR)/compat-fixtures $(DART) run tool/compat/make_fixtures.dart

# Writes the committed web fixtures from the release tag's real web code, in Chrome.
# Never in check: a file that exists is never overwritten, so a run only adds files.
compat-web-fixtures:
	@mkdir -p $(TEST_RESULTS_DIR)/compat-web-fixtures
	@for tag in $(or $(TAG),$(COMPAT_TAGS)); do \
	  CELLAR_COMPAT_SCRATCH=$(TEST_RESULTS_DIR)/compat-web-fixtures bash tool/compat/web/run_compat_web.sh $$tag test/fixtures/compat/$$tag || exit 1; \
	done

# Writes the committed stores of sealed objects from the code in this tree, by hand,
# with the frozen code before the first tag that has the format. TAG names the
# folder. A store that is there is skipped: until the tag exists, remove the folder
# to write it again, after a change under lib/. The MANIFEST.json names the git tree
# of lib/ that wrote them. The folders' rows in tool/formats.yaml and the
# tag's name in sealedFixtureTags (tool/compat/sealed/sealed_plan.dart) are added
# with it.
compat-sealed-fixtures:
	@test -n "$(TAG)" || { echo "usage: make compat-sealed-fixtures TAG=<tag>" >&2; exit 2; }
	$(DART) run tool/compat/make_sealed_fixtures.dart test/fixtures/compat/$(TAG)
	CELLAR_SEALED_OUT=$(CURDIR)/test/fixtures/compat/$(TAG) $(DART) test $(TIMEOUT) -p $(BROWSER) tool/compat/sealed/web_generate_test.dart
	$(DART) run tool/compat/make_manifest.dart $(TAG)

# The manifest of a tag's committed stores. One that is there only gains rows.
compat-manifest:
	@test -n "$(TAG)" || { echo "usage: make compat-manifest TAG=<tag>" >&2; exit 2; }
	$(DART) run tool/compat/make_manifest.dart $(TAG)

test-compat-long:
	@CELLAR_COMPAT_SEEDS=1..200 $(DART) test $(TIMEOUT) test/runners/native_runner_test.dart -n compat
	@CELLAR_COMPAT_SEEDS=1..200 $(DART) test $(TIMEOUT) $(FILE_SYSTEM_RUNNERS) -n compat
	@CELLAR_COMPAT_SEEDS=1..200 $(DART) test $(TIMEOUT) -p $(BROWSER) test/runners/web_runner_test.dart -n compat

# Every offline test of the tool scripts: each *_test.sh under tool/ that git
# lists (tracked or new), in path order, one at a time; the first failure stops.
test-tools:
	@set -e; for t in $$(git ls-files -co --exclude-standard 'tool/*_test.sh' | sort); do [ -f "$$t" ] || continue; echo "── $$t"; bash "$$t"; done

# The downgrade law against cellar 1.0.0 from pub.dev (tool/downgrade_law.sh
# over test/downgrade_100): needs Dart, the pub registry and Chrome, so it is
# a target of its own rather than a tool test.
test-downgrade:
	@DART="$(DART)" bash tool/downgrade_law.sh

# The folders are derived, never listed: a new test/ folder runs here the
# day it lands. guards/ runs first, through test-guards. The stress runner
# runs in a lane of its own, after the parallel suites: two processes or
# isolates on one real folder slow down beside everything else, and its
# tests' bounds are hang guards sized for it alone. The committed stores have
# one too: beside the other files the disk makes a test there three times as long.
UNIT_TEST_DIRS := $(filter-out test/guards/ test/doc_samples/ test/byob_example/ test/downgrade_100/ test/example/,$(sort $(wildcard test/*/)))

test-unit:
	@echo "=== Unit: VM (batteries + conformance + native suites) ==="
	@mkdir -p $(TEST_RESULTS_DIR)
	$(DART) test $(TIMEOUT) $(UNIT_TEST_DIRS) -p vm --exclude-tags=stress,cross-version,committed-stores --file-reporter json:$(TEST_RESULTS_DIR)/unit.json
	@echo "=== Unit: how long a call holds the isolate, compiled (nothing beside it) ==="
	$(DART) test $(TIMEOUT) test/runners/native_runner_test.dart test/runners/native_file_system_runner_test.dart -p vm -c exe --tags=blocking --concurrency=1 -r expanded --file-reporter json:$(TEST_RESULTS_DIR)/blocking.json
	@echo "=== Unit: the committed stores of the releases (nothing beside them) ==="
	$(DART) test $(TIMEOUT) test/runners/native_committed_stores_runner_test.dart -p vm --concurrency=1 --file-reporter json:$(TEST_RESULTS_DIR)/committed-stores.json
	@echo "=== Unit: stress (one real folder, two writers) ==="
	$(DART) test $(TIMEOUT) test/runners/native_stress_runner_test.dart -p vm --concurrency=1 --file-reporter json:$(TEST_RESULTS_DIR)/stress.json

# The example is the integration surface for a pure-Dart package: its
# output is pinned line by line (every claim the pub.dev Example tab makes is
# proven), and a shipping program is proven to run against the package. Both
# run from test/example, a package of its own, since example/main.dart uses
# cellar_ciphers. test/example/expected_output.txt holds the lines: the test
# reads them, and the built program's output is compared with them.
# example/README.md says why it is built with `dart build cli`. CI runs both on
# Linux, macOS and Windows runners.
test-example:
	@echo "=== Example showcase (pinned output) ==="
	@mkdir -p $(TEST_RESULTS_DIR)
	@$(call WITH_CIPHERS,test/example); \
	cd test/example && $(DART) test $(TIMEOUT) --file-reporter json:$(abspath $(TEST_RESULTS_DIR))/example.json

test-byob:
	@echo "=== Bring-your-own backend: the kit on test/byob_example ==="
	@cd test/byob_example && $(DART) pub get >/dev/null && $(DART) test test/kit_check.dart
	@find test -type d -empty -path '*/.dart_tool/*' -exec rmdir {} + 2>/dev/null || true

# cellar's own suite and the example tour inside a Flutter app on a phone:
# example_flutter/ runs integration_test/suite_test.dart and
# integration_test/tour_test.dart on the one phone that is booted. DEVICE is
# the iOS simulator's UDID, which whuppi/ci's ios-simulator capability exports,
# or else the serial of the Android emulator that adb lists as ready (the
# android-emulator capability exports none, and puts adb on the target's path);
# the target fails when neither is found.
# The suite uses nothing of cellar_ciphers, but pub resolves the whole app, so
# where that package cannot be had it gets an empty one of that name. The tour, which
# uses it, then does not run, and one line says so.
# Both are one command with one report, test-results/device.json: on CI the Android
# row is judged by it.
DEVICE ?= $(or $(IOS_SIMULATOR_UDID),$(shell adb devices 2>/dev/null | awk 'NR > 1 && $$2 == "device" { print $$1; exit }'))

test-device:
	@test -n "$(DEVICE)" || { echo "test-device: no phone is booted; boot an iOS simulator or an Android emulator, or pass DEVICE=<id>"; exit 1; }
	@echo "=== Device: cellar's suite in example_flutter on $(DEVICE) ==="
	@mkdir -p $(TEST_RESULTS_DIR)
	@had=0; DART="$(DART)" bash tool/resolve_cipher_package.sh "the example tour on a phone" example_flutter || had=$$?; \
	case $$had in 0) ;; 3) \
	  trap 'rm -f "$(CURDIR)/example_flutter/pubspec_overrides.yaml"' EXIT; \
	  mkdir -p example_flutter/.dart_tool/no_ciphers; \
	  printf 'name: cellar_ciphers\nenvironment:\n  sdk: ^3.14.0\n' > example_flutter/.dart_tool/no_ciphers/pubspec.yaml; \
	  printf 'dependency_overrides:\n  cellar_ciphers:\n    path: .dart_tool/no_ciphers\n' > example_flutter/pubspec_overrides.yaml ;; \
	*) exit 1 ;; esac; \
	files=integration_test/suite_test.dart; \
	if [ $$had -eq 0 ]; then \
	  files="$$files integration_test/tour_test.dart"; \
	  echo "=== Device: and the example tour ==="; \
	else \
	  echo "=== Device: the example tour does not run. This run says something of cellar's suite only, and nothing of the example ==="; \
	fi; \
	rc=0; cd example_flutter && $(FLUTTER) test $(TIMEOUT) $$files -d $(DEVICE) --file-reporter json:$(abspath $(TEST_RESULTS_DIR))/device.json || rc=$$?; \
	rm -rf build/test; exit $$rc

# The phone app's copy of the tour: a Flutter app cannot import example/main.dart
# (a relative import out of lib/ does not resolve), so the app reads this byte
# copy. test/guards/example_tour_guard_test.dart fails while the two differ.
example-tour:
	@cp example/main.dart example_flutter/lib/tour.dart

verify-example:
	@rm -rf build/example_cli && mkdir -p build
	@$(call WITH_CIPHERS,test/example); \
	case "$$(uname -s)" in MINGW*|MSYS*|CYGWIN*) exe=.exe ;; *) exe= ;; esac; \
	(cd test/example && $(DART) build cli -t bin/tour.dart -o ../../build/example_cli) && \
	"./build/example_cli/bundle/bin/tour$$exe" > build/example_cli/output && \
	tr -d '\r' < build/example_cli/output | diff -u test/example/expected_output.txt - && \
	echo "✓ the built program prints every pinned line (build/example_cli)"

# The browser is a variable: `make test-web BROWSER=firefox` (or safari, on a
# Mac; or iphone-safari, with an iOS simulator booted: dart_test.yaml names
# phone_browser.sh as that browser's program, found on PATH). Chrome is the default and what `make check` runs. A row of the support
# file passes BROWSER as its make argument. What each browser needs on a CI
# machine (Firefox's persistence prompt answered, Safari's automation switched
# on) is set up by the row's `firefox: true` or `safari: true`, never here.
BROWSER ?= chrome

# VARIANT picks the runner: `normal` is every battery as it is; `no-writable-files`
# runs them in a page whose file handles have no `createWritable`, the path
# Safari before 26 takes; `no-blob-put` runs its own battery in a page whose
# `IDBObjectStore.put` refuses a Blob value. Its rows of the support file pass
# it as VARIANT.
VARIANT ?= normal
ifeq ($(VARIANT),normal)
WEB_RUNNER := test/runners/web_runner_test.dart
else ifeq ($(VARIANT),no-writable-files)
WEB_RUNNER := test/runners/web_no_writable_runner_test.dart
else ifeq ($(VARIANT),no-blob-put)
WEB_RUNNER := test/runners/web_no_blob_put_runner_test.dart
else
$(error VARIANT must be normal, no-writable-files or no-blob-put, not $(VARIANT))
endif

# COMPILER picks what the suite compiles to: js (the default, what every row ran
# before) or dart2wasm, which `dart test` builds as WebAssembly (`-c dart2wasm`).
# Its rows of the support file pass it as COMPILER.
COMPILER ?= js
ifeq ($(COMPILER),js)
COMPILER_FLAG :=
else ifeq ($(COMPILER),dart2wasm)
COMPILER_FLAG := -c dart2wasm
else
$(error COMPILER must be js or dart2wasm, not $(COMPILER))
endif

test-web:
	@echo "=== Web: batteries + IndexedDB + Blob in real $(BROWSER), variant $(VARIANT) (dart test) ==="
	@bash tool/disk_free.sh "at the start"
	@mkdir -p $(TEST_RESULTS_DIR)
	@if [ "$(BROWSER)" = "chrome" ] && [ "$$(uname -s)" = "Linux" ] && [ -n "$$CI" ]; then \
	  base="$${CHROME_EXECUTABLE:-$$(command -v google-chrome-stable || command -v google-chrome || command -v chromium)}"; \
	  printf '#!/bin/sh\nexec "%s" --no-sandbox --disable-gpu "$$@"\n' "$$base" > $(TEST_RESULTS_DIR)/chrome-ci; \
	  chmod +x $(TEST_RESULTS_DIR)/chrome-ci; \
	  export CHROME_EXECUTABLE="$$PWD/$(TEST_RESULTS_DIR)/chrome-ci"; \
	fi; \
	CI_ROOT=$$(bash tool/ci_tool.sh --root); \
	rm -f $(TEST_RESULTS_DIR)/web.json; \
	rc=0; env PATH="$$CI_ROOT/tool:$$PATH" $(DART) test $(TIMEOUT) -p $(BROWSER) $(COMPILER_FLAG) $(WEB_RUNNER) --concurrency=1 --file-reporter json:$(TEST_RESULTS_DIR)/web.json || rc=$$?; \
	bash tool/disk_free.sh "at the end"; \
	if [ $$rc -ne 0 ]; then echo "test-web: dart test ended with exit code $$rc"; $(DART) run tool/hung_tests.dart $(TEST_RESULTS_DIR); exit 1; fi; \
	$(DART) "$$CI_ROOT/tool/web_report_check.dart" $(TEST_RESULTS_DIR)/web.json $(BROWSER) || { echo "test-web: the check of the run's report failed"; exit 1; }

# Names every test that started in a run and never finished, from the json
# reporter files of the test targets: a bound that could not fire (a blocked
# isolate) still leaves its name. It also names the test in which a run was cut off:
# its browser went away, or its time ran out. Exits 0 always; it names and does not judge.
test-hung:
	@$(DART) run tool/hung_tests.dart $(TEST_RESULTS_DIR)

# make interface-members  Writes test/guards/interface_members.txt, the members
#                     of every interface an application implements, from the
#                     sources of lib, and prints each line it changed.
#                     test-guards fails while the two differ. When the file may
#                     change is in docs/UPDATING.md, S3c.
interface-members:
	@$(DART) run tool/interface_members.dart

# make needs-write    Writes the generated blocks of README.md and
#                     docs/CAPABILITY_ROADMAP.md from tool/needs.yaml. test-guards fails while they differ.
needs-write:
	@$(DART) run tool/needs.dart

# make seal-vectors   Writes the seal format's test vectors, the JSON files and
#                     their Dart copies. PYTHON names a Python that has the two
#                     packages the script's header asks for.
PYTHON ?= python3
seal-vectors:
	@$(PYTHON) tool/seal_vectors.py

# make archive        The archive that pub would upload, held to a list of its
#                     files with a reason for each and to a size, in
#                     tool/archive.tsv. The release uploads the file this
#                     target checked.
# make archive-write  Writes the size of that list again.
archive:
	@DART="$(DART)" bash tool/ci_tool.sh tool/check_archive.sh
archive-write:
	@DART="$(DART)" bash tool/ci_tool.sh tool/check_archive.sh --write-size

# make test-headroom  Runs each runner file alone and names every test that uses
#                     more than half of its bound. FILES picks the files. The
#                     rule is in docs/UPDATING.md, "The bound of a test".
test-headroom:
	@$(DART) run tool/test_headroom.dart $(FILES)

# make ask-mutation   Runs the ask mutation proof over every ask on a copy of
#                     the tree: each ask's reads in lib/ are replaced with its
#                     default (or the test's other value), its test runs, and
#                     the result is killed or survived. Too slow for every
#                     commit; it runs before a release.
ask-mutation:
	@$(DART) run tool/ask_mutation.dart

# make bench-seal     Prints how fast the seal format's streams run, in MB/s, on
#                     the VM and in Chrome from JavaScript and from WebAssembly,
#                     each a release build. It asserts nothing. CIPHERS is the
#                     folder of the cellar_ciphers package, which has the cipher
#                     and the program that runs a build in headless Chrome;
#                     CHROME_EXECUTABLE is the browser.
CIPHERS ?= ../cellar_ciphers
bench-seal:
	@test -f "$(CIPHERS)/pubspec.yaml" || { echo "bench-seal: no cellar_ciphers in $(CIPHERS); pass CIPHERS=<its folder>"; exit 1; }
	@CIPHERS_AT="$$(cd "$(CIPHERS)" && pwd)"; cd tool/bench/seal_stream && \
	printf 'dependency_overrides:\n  cellar:\n    path: ../../..\n  cellar_ciphers:\n    path: %s\n' "$$CIPHERS_AT" > pubspec_overrides.yaml && \
	$(DART) pub get > /dev/null && \
	$(DART) build cli -t bin/seal_stream.dart -o .dart_tool/bench > /dev/null && \
	echo "=== the VM, ahead of time ===" && .dart_tool/bench/bundle/bin/seal_stream && \
	echo "=== Chrome, JavaScript ===" && $(DART) run "$$CIPHERS_AT/benchmark/run_in_chrome.dart" bin/seal_stream.dart js -O4 && \
	echo "=== Chrome, WebAssembly ===" && $(DART) run "$$CIPHERS_AT/benchmark/run_in_chrome.dart" bin/seal_stream.dart wasm -O2

# ═══════════════════════════════════════════════════════════════════
# § 4 — Clean
# ═══════════════════════════════════════════════════════════════════

clean:
	rm -rf .dart_tool $(TEST_RESULTS_DIR)
