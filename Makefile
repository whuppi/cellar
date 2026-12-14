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
# The row's machine factor, passed by the row as SLOW=<n>: 1 at a desk.
SLOW ?= 1
TIMEOUT := --timeout=$(SLOW)x
VERBOSE := $(if $(CI),--verbose,)

.PHONY: check hooks support support-write support-lock \
        analyze analyze-floor lint-shell platforms format test-guards \
        test test-unit test-web test-device test-tools test-example verify-example \
        clean

# ═══════════════════════════════════════════════════════════════════
# § 1 — Gate
#
# make check    Full local gate before PR.
# make hooks    Activate the repo's git hooks (commit-msg, pre-commit).
#               Run once after cloning — they stay dormant otherwise.
#               Idempotent.
# ═══════════════════════════════════════════════════════════════════

# support:begin make-check
check: lint-shell analyze analyze-floor platforms test-guards support test-unit test-tools test-example test-web
# support:end make-check

# The support file against what was written from it: the lists of ci.yml and
# full-test.yml, the `check:` line above and docs/SUPPORT.md. `make
# support-write` writes them again after a change of tool/support.yaml.
# `make support-lock` writes tool/support.lock.json again: the makers' tables
# at the pins of tool/versions.env (it downloads them) and the outside calls
# of the seam folders. Run it after a pin moves or a seam file changes.
support:
	@$(DART) pub get > /dev/null
	@$(DART) pub get --directory=tool/support_matrix > /dev/null
	@$(DART) run tool/support_matrix/bin/support_matrix.dart check
support-write:
	@$(DART) pub get > /dev/null
	@$(DART) pub get --directory=tool/support_matrix > /dev/null
	@$(DART) run tool/support_matrix/bin/support_matrix.dart write
support-lock:
	@$(DART) pub get > /dev/null
	@$(DART) pub get --directory=tool/support_matrix > /dev/null
	@DART="$(DART)" bash tool/support_matrix/lock.sh

hooks:
	@git config core.hooksPath .githooks
	@echo "✓ git hooks active (core.hooksPath → .githooks)"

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
# ═══════════════════════════════════════════════════════════════════

# cellar's own Dart: what `format` and `analyze` read. The Dart under tool/ is
# stamped from whuppi/ci, where it is formatted, analyzed and tested: formatting
# it here would make every copy drift, and analyzing it here needs the tool's
# own packages, which a run that only analyzes has not fetched.
FORMAT_DIRS := lib test example

format:
	@$(DART) format $(FORMAT_DIRS)

# analyze_core.sh requires FLUTTER even in a pure-Dart package (it analyzes
# a Flutter example when one exists; ours is one bare file, EXAMPLE_DIR="").
analyze:
	@echo "=== Dart: pub get ==="
	@$(DART) pub get
	@echo "=== Dart: format ==="
	@if [ -n "$$CI" ]; then \
	  $(DART) format --set-exit-if-changed $(FORMAT_DIRS); \
	else \
	  $(DART) format $(FORMAT_DIRS); \
	fi
	@echo "=== Dart: analyze (shared core) ==="
	@DART="$(DART)" FLUTTER="$(FLUTTER)" ANALYZE_DIRS="$(FORMAT_DIRS)" EXAMPLE_DIR="" bash tool/analyze_core.sh

analyze-floor:
	@$(DART) pub get >/dev/null
	@cp pubspec.lock .pubspec.lock.floor-backup; \
	$(DART) pub downgrade >/dev/null && $(DART) analyze --fatal-infos lib; rc=$$?; \
	mv .pubspec.lock.floor-backup pubspec.lock; \
	$(DART) pub get >/dev/null 2>&1 || true; \
	if [ $$rc -eq 0 ]; then echo "✓ floor analyze clean (lockfile restored)"; fi; \
	exit $$rc

platforms:
	@DART="$(DART)" bash tool/platforms_gate.sh

lint-shell:
	@bash tool/lint_shell.sh

# ═══════════════════════════════════════════════════════════════════
# § 2b — Test-suite guards
#
# make test-guards   Mechanical rules over the suite itself:
#                    - the changelog shape and the migration guide: the
#                      newest breaking entry has its section in
#                      docs/MIGRATION.md (floor 2.0.0)
#                    - package:web / dart:js_interop only under
#                      test/platform/web/ or the web runner (the VM
#                      suites must compile without a browser target)
#                    - no dart:ffi anywhere in test/ — FFI stays behind
#                      the FileSystemOs seam; tests drive the seam, not
#                      the syscalls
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
#                    - the five metadata names a layer keeps in a record
#                      written as a string only in
#                      lib/src/core/reserved_metadata.dart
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
#                      in lib/ outside a *_stub.dart — what a backend may
#                      lack is a BackendCapabilities field, never a throw
#                    - no *_test.dart outside test/runners/ and
#                      test/guards/ — suites are batteries, runners are
#                      the entry points
#                    - every battery imported by the native runner and
#                      the web runner; a test/platform/web/ battery is
#                      web-runner only; a test/platform/native/ battery
#                      is native-file-system-runner only; a
#                      test/example/ battery is
#                      example-runner only; a test/stress/ battery is
#                      native-stress-runner only
# ═══════════════════════════════════════════════════════════════════

test-guards:
	@$(DART) test $(TIMEOUT) test/guards -p vm --concurrency=1
	@./tool/check_changelog_shape.sh
	@./tool/check_migration.sh
	@bad=$$(grep -rln "package:web/\|dart:js_interop" test/ --include="*.dart" \
	  | grep -v "^test/runners/web_runner_test.dart" \
	  | grep -v "^test/runners/web_no_writable_runner_test.dart" \
	  | grep -v "^test/platform/web/" || true); \
	if [ -n "$$bad" ]; then \
	  echo "browser-only import outside test/platform/web/ or the web"; \
	  echo "runner — everything else must compile without a browser:"; \
	  echo "$$bad"; exit 1; fi
	@bad=$$(grep -rln "dart:ffi" test/ --include="*.dart" || true); \
	if [ -n "$$bad" ]; then \
	  echo "dart:ffi in a test — FFI stays behind the FileSystemOs seam:"; \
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
	@empty=$$(find lib test -type d -empty); \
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
	  | grep -v "_stub\.dart:" || true); \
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
	@bad=$$(find test -name "*_test.dart" ! -path "test/runners/*" ! -path "test/guards/*"); \
	if [ -n "$$bad" ]; then \
	  echo "Test entry outside test/runners/ and test/guards/ — suites are"; \
	  echo "batteries, runners are the only other *_test.dart entry points:"; \
	  echo "$$bad"; exit 1; fi
	@bad=""; \
	for f in $$(find test -name "*_battery.dart" ! -path "test/example/*" ! -path "test/stress/*"); do \
	  rel=$${f#test/}; \
	  case "$$f" in \
	    test/platform/web/*) \
	      grep -q "$$rel" test/runners/native_batteries.dart && bad="$$bad$$f (web-only battery in native runner)\n"; \
	      grep -q "$$rel" test/runners/native_file_system_runner_test.dart && bad="$$bad$$f (web-only battery in native file system runner)\n"; \
	      grep -q "$$rel" test/runners/web_batteries.dart || bad="$$bad$$f (missing from web runner)\n"; ;; \
	    test/platform/native/*) \
	      grep -q "$$rel" test/runners/native_file_system_runner_test.dart || bad="$$bad$$f (missing from native file system runner)\n"; \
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
	@bad=""; \
	for f in $$(find test/example -name "*_battery.dart"); do \
	  rel=$${f#test/}; \
	  grep -q "$$rel" test/runners/example_runner_test.dart || bad="$$bad$$f (missing from example runner)\n"; \
	  grep -q "$$rel" test/runners/web_batteries.dart && bad="$$bad$$f (vm-only battery in web runner)\n"; \
	done; \
	if [ -n "$$bad" ]; then \
	  echo "example battery/runner violation:"; \
	  printf "$$bad"; exit 1; fi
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
	@bad=$$(grep -rlE "['\"](generation|chunkCount|totalSize|encrypted|originalSize)['\"]" lib/ --include="*.dart" \
	  | grep -v "^lib/src/core/reserved_metadata.dart$$" || true); \
	if [ -n "$$bad" ]; then \
	  echo "a reserved metadata name written as a string outside"; \
	  echo "lib/src/core/reserved_metadata.dart — import the constant:"; \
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
	@echo "✓ test guards clean"

# ═══════════════════════════════════════════════════════════════════
# § 3 — Test
#
# make test        Unit (VM) + the same batteries in Chrome.
# make test-unit   Every battery + conformance + the native-only
#                  suites (real filesystem, OS seam) on the VM.
# make test-web    The SAME batteries in real Chrome, plus the browser-
#                  only suites (IndexedDB, Blob URLs) — `dart test`, NOT
#                  `flutter test --platform chrome` (CanvasKit hang; see
#                  dart_test.yaml).
# ═══════════════════════════════════════════════════════════════════

test: test-unit test-web

# Every offline test of the tool scripts: each *_test.sh under tool/ that git
# lists (tracked or new), in path order, one at a time; the first failure stops.
test-tools:
	@set -e; for t in $$(git ls-files -co --exclude-standard 'tool/*_test.sh' | sort); do [ -f "$$t" ] || continue; echo "── $$t"; bash "$$t"; done

# The folders are derived, never listed: a new test/ folder runs here the
# day it lands. guards/ runs first, through test-guards.
UNIT_TEST_DIRS := $(filter-out test/guards/,$(sort $(wildcard test/*/)))

test-unit:
	@echo "=== Unit: VM (batteries + conformance + native suites) ==="
	@mkdir -p $(TEST_RESULTS_DIR)
	$(DART) test $(TIMEOUT) $(UNIT_TEST_DIRS) -p vm --file-reporter json:$(TEST_RESULTS_DIR)/unit.json

# The example is the integration surface for a pure-Dart package: its
# output is pinned line by line by the example battery (every claim the
# pub.dev Example tab makes is proven), and a shipping binary is proven to
# link against the package (verify tier). CI runs both on Linux, macOS,
# and Windows runners.
test-example:
	@echo "=== Example showcase (pinned output) ==="
	@mkdir -p $(TEST_RESULTS_DIR)
	@$(DART) test $(TIMEOUT) test/runners/example_runner_test.dart --file-reporter json:$(TEST_RESULTS_DIR)/example.json

# cellar's own suite inside a Flutter app on a phone: test_app/ runs
# integration_test/suite_test.dart on the one phone that is booted. DEVICE is
# the iOS simulator's UDID, which whuppi/ci's ios-simulator capability exports,
# or else the serial of the Android emulator that adb lists as ready (the
# android-emulator capability exports none, and puts adb on the target's path);
# the target fails when neither is found.
DEVICE ?= $(or $(IOS_SIMULATOR_UDID),$(shell adb devices 2>/dev/null | awk 'NR > 1 && $$2 == "device" { print $$1; exit }'))

test-device:
	@test -n "$(DEVICE)" || { echo "test-device: no phone is booted; boot an iOS simulator or an Android emulator, or pass DEVICE=<id>"; exit 1; }
	@echo "=== Device: cellar's suite in test_app on $(DEVICE) ==="
	@mkdir -p $(TEST_RESULTS_DIR)
	@cd test_app && $(FLUTTER) test $(TIMEOUT) integration_test/suite_test.dart -d $(DEVICE) --file-reporter json:$(abspath $(TEST_RESULTS_DIR))/device.json

verify-example:
	@mkdir -p build
	@case "$$(uname -s)" in MINGW*|MSYS*|CYGWIN*) out=build/example_cli.exe ;; *) out=build/example_cli ;; esac; \
	$(DART) compile exe example/main.dart -o "$$out" && "./$$out" && \
	echo "✓ compiled release executable runs against cellar ($$out)"

# The browser is a variable: `make test-web BROWSER=firefox` (or safari, on a
# Mac; or iphone-safari, with an iOS simulator booted: dart_test.yaml names
# tool/phone_browser.sh as that browser's program, found on PATH). Chrome is the default and what `make check` runs. A row of the support
# file passes BROWSER as its make argument. What each browser needs on a CI
# machine (Firefox's persistence prompt answered, Safari's automation switched
# on) is set up by the row's `firefox: true` or `safari: true`, never here.
BROWSER ?= chrome

# VARIANT picks the runner: `normal` is every battery as it is; `no-writable-files`
# runs them in a page whose file handles have no `createWritable`, the path
# Safari before 26 takes. Its rows of the support file pass it as VARIANT.
VARIANT ?= normal
ifeq ($(VARIANT),normal)
WEB_RUNNER := test/runners/web_runner_test.dart
else ifeq ($(VARIANT),no-writable-files)
WEB_RUNNER := test/runners/web_no_writable_runner_test.dart
else
$(error VARIANT must be normal or no-writable-files, not $(VARIANT))
endif

test-web:
	@echo "=== Web: batteries + IndexedDB + Blob in real $(BROWSER), variant $(VARIANT) (dart test) ==="
	@mkdir -p $(TEST_RESULTS_DIR)
	@if [ "$(BROWSER)" = "chrome" ] && [ "$$(uname -s)" = "Linux" ] && [ -n "$$CI" ]; then \
	  base="$${CHROME_EXECUTABLE:-$$(command -v google-chrome-stable || command -v google-chrome || command -v chromium)}"; \
	  printf '#!/bin/sh\nexec "%s" --no-sandbox --disable-gpu "$$@"\n' "$$base" > $(TEST_RESULTS_DIR)/chrome-ci; \
	  chmod +x $(TEST_RESULTS_DIR)/chrome-ci; \
	  export CHROME_EXECUTABLE="$$PWD/$(TEST_RESULTS_DIR)/chrome-ci"; \
	fi; \
	rm -f $(TEST_RESULTS_DIR)/web.json; \
	PATH="$$PWD/tool:$$PATH" $(DART) test $(TIMEOUT) -p $(BROWSER) $(WEB_RUNNER) --concurrency=1 --file-reporter json:$(TEST_RESULTS_DIR)/web.json && \
	$(DART) tool/web_report_check.dart $(TEST_RESULTS_DIR)/web.json $(BROWSER)

# Names every test that started in a run and never finished, from the json
# reporter files of the test targets: a bound that could not fire (a blocked
# isolate, a browser that died) still leaves its name. Exits 0 always; it names
# the hang and does not judge it.
test-hung:
	@$(DART) run tool/hung_tests.dart $(TEST_RESULTS_DIR)

# ═══════════════════════════════════════════════════════════════════
# § 4 — Clean
# ═══════════════════════════════════════════════════════════════════

clean:
	rm -rf .dart_tool $(TEST_RESULTS_DIR)
