# ═══════════════════════════════════════════════════════════════════
# SDK resolution
#
# Uses fvm by default (.fvmrc pins the version). Contributors without
# fvm can override:  make check DART=dart FLUTTER=flutter
# ═══════════════════════════════════════════════════════════════════

DART    ?= fvm dart
FLUTTER ?= fvm flutter
TEST_RESULTS_DIR ?= test-results
TIMEOUT := $(if $(CI),--timeout=30x,)
VERBOSE := $(if $(CI),--verbose,)

.PHONY: check hooks \
        analyze analyze-floor lint-shell platforms format test-guards \
        test test-unit test-web test-web-firefox test-web-safari test-example verify-example \
        clean

# ═══════════════════════════════════════════════════════════════════
# § 1 — Gate
#
# make check    Full local gate before PR.
# make hooks    Activate the repo's git hooks (commit-msg, pre-commit).
#               Run once after cloning — they stay dormant otherwise.
#               Idempotent.
# ═══════════════════════════════════════════════════════════════════

check: lint-shell analyze analyze-floor platforms test-guards test test-example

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

format:
	@$(DART) format lib test tool example

# analyze_core.sh requires FLUTTER even in a pure-Dart package (it analyzes
# a Flutter example when one exists; ours is one bare file, EXAMPLE_DIR="").
analyze:
	@echo "=== Dart: pub get ==="
	@$(DART) pub get
	@echo "=== Dart: format ==="
	@if [ -n "$$CI" ]; then \
	  $(DART) format --set-exit-if-changed lib test tool example; \
	else \
	  $(DART) format lib test tool example; \
	fi
	@echo "=== Dart: analyze (shared core) ==="
	@DART="$(DART)" FLUTTER="$(FLUTTER)" ANALYZE_DIRS="lib test tool example" EXAMPLE_DIR="" bash tool/analyze_core.sh

analyze-floor:
	@$(DART) pub get >/dev/null
	@cp pubspec.lock .pubspec.lock.floor-backup; \
	$(DART) pub downgrade >/dev/null && $(DART) analyze --fatal-infos lib; rc=$$?; \
	mv .pubspec.lock.floor-backup pubspec.lock; \
	$(DART) pub get >/dev/null 2>&1 || true; \
	if [ $$rc -eq 0 ]; then echo "✓ floor analyze clean (lockfile restored)"; fi; \
	exit $$rc

platforms:
	@DART="$(DART)" EXPECTED_PLATFORMS="android ios linux macos windows web" bash tool/platforms_gate.sh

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
	      grep -q "$$rel" test/runners/native_runner_test.dart && bad="$$bad$$f (web-only battery in native runner)\n"; \
	      grep -q "$$rel" test/runners/native_file_system_runner_test.dart && bad="$$bad$$f (web-only battery in native file system runner)\n"; \
	      grep -q "$$rel" test/runners/web_runner_test.dart || bad="$$bad$$f (missing from web runner)\n"; ;; \
	    test/platform/native/*) \
	      grep -q "$$rel" test/runners/native_file_system_runner_test.dart || bad="$$bad$$f (missing from native file system runner)\n"; \
	      grep -q "$$rel" test/runners/native_runner_test.dart && bad="$$bad$$f (vm-only battery in native runner)\n"; \
	      grep -q "$$rel" test/runners/web_runner_test.dart && bad="$$bad$$f (vm-only battery in web runner)\n"; ;; \
	    *) \
	      grep -q "$$rel" test/runners/native_runner_test.dart || bad="$$bad$$f (missing from native runner)\n"; \
	      grep -q "$$rel" test/runners/web_runner_test.dart || bad="$$bad$$f (missing from web runner)\n"; ;; \
	  esac; \
	done; \
	if [ -n "$$bad" ]; then \
	  echo "battery/runner completeness violation:"; \
	  printf "$$bad"; exit 1; fi
	@bad=""; \
	for f in $$(find test/example -name "*_battery.dart"); do \
	  rel=$${f#test/}; \
	  grep -q "$$rel" test/runners/example_runner_test.dart || bad="$$bad$$f (missing from example runner)\n"; \
	  grep -q "$$rel" test/runners/web_runner_test.dart && bad="$$bad$$f (vm-only battery in web runner)\n"; \
	done; \
	if [ -n "$$bad" ]; then \
	  echo "example battery/runner violation:"; \
	  printf "$$bad"; exit 1; fi
	@bad=""; \
	for f in $$(find test/stress -name "*_battery.dart"); do \
	  rel=$${f#test/}; \
	  grep -q "$$rel" test/runners/native_stress_runner_test.dart || bad="$$bad$$f (missing from native stress runner)\n"; \
	  grep -q "$$rel" test/runners/native_runner_test.dart && bad="$$bad$$f (stress battery in native runner)\n"; \
	  grep -q "$$rel" test/runners/web_runner_test.dart && bad="$$bad$$f (vm-only battery in web runner)\n"; \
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

verify-example:
	@mkdir -p build
	@case "$$(uname -s)" in MINGW*|MSYS*|CYGWIN*) out=build/example_cli.exe ;; *) out=build/example_cli ;; esac; \
	$(DART) compile exe example/main.dart -o "$$out" && "./$$out" && \
	echo "✓ compiled release executable runs against cellar ($$out)"

# The browser is a variable: `make test-web BROWSER=firefox`. Chrome is the
# default and what `make check` runs. The matrix runs the other engines
# through the two targets below, since a matrix row names a target.
BROWSER ?= chrome

test-web:
	@echo "=== Web: batteries + IndexedDB + Blob in real $(BROWSER) (dart test) ==="
	@mkdir -p $(TEST_RESULTS_DIR)
	@if [ "$(BROWSER)" = "chrome" ] && [ "$$(uname -s)" = "Linux" ] && [ -n "$$CI" ]; then \
	  base="$${CHROME_EXECUTABLE:-$$(command -v google-chrome-stable || command -v google-chrome || command -v chromium)}"; \
	  printf '#!/bin/sh\nexec "%s" --no-sandbox --disable-gpu "$$@"\n' "$$base" > $(TEST_RESULTS_DIR)/chrome-ci; \
	  chmod +x $(TEST_RESULTS_DIR)/chrome-ci; \
	  export CHROME_EXECUTABLE="$$PWD/$(TEST_RESULTS_DIR)/chrome-ci"; \
	fi; \
	if [ "$(BROWSER)" = "firefox" ] && [ -n "$$CI" ]; then \
	  case "$$(uname -s)" in \
	    Linux)  dir=/etc/firefox/policies ;; \
	    Darwin) dir=/Applications/Firefox.app/Contents/Resources/distribution ;; \
	    *)      dir="$$PROGRAMFILES/Mozilla Firefox/distribution" ;; \
	  esac; \
	  json='{"policies":{"Preferences":{"dom.storageManager.prompt.testing":{"Value":true,"Status":"locked"},"dom.storageManager.prompt.testing.allow":{"Value":true,"Status":"locked"}}}}'; \
	  if [ "$$(uname -s)" = "Linux" ] || [ "$$(uname -s)" = "Darwin" ]; then sudo mkdir -p "$$dir" && echo "$$json" | sudo tee "$$dir/policies.json" >/dev/null; \
	  else mkdir -p "$$dir" && echo "$$json" > "$$dir/policies.json"; fi; \
	  echo "firefox policy written to $$dir"; ls -la "$$dir"; command -v firefox || true; \
	fi; \
	if [ "$(BROWSER)" = "safari" ] && [ -n "$$CI" ]; then \
	  sw_vers; /usr/bin/safaridriver --version; sudo safaridriver --enable; echo "safaridriver --enable: $$?"; \
	  export SAFARI_EXECUTABLE="$$PWD/tool/safaridriver_logged.sh"; \
	fi; \
	$(DART) test $(TIMEOUT) -p $(BROWSER) test/runners/web_runner_test.dart --concurrency=1 --file-reporter json:$(TEST_RESULTS_DIR)/web.json; rc=$$?; \
	if [ "$(BROWSER)" = "safari" ] && [ -n "$$CI" ]; then \
	  echo "--- safaridriver args"; cat /tmp/safaridriver-args.log; \
	  for f in $$(find "$$HOME/Library/Logs/com.apple.WebDriver" -type f 2>/dev/null); do echo "--- $$f"; grep -E "HTTPServer|POST|GET|DELETE|error|Error|session|navigate|url" "$$f" | cut -c1-400 | sed -n 1,60p; done; \
	fi; \
	exit $$rc

test-web-firefox: BROWSER := firefox
test-web-firefox: test-web

test-web-safari: BROWSER := safari
test-web-safari: test-web

# ═══════════════════════════════════════════════════════════════════
# § 4 — Clean
# ═══════════════════════════════════════════════════════════════════

clean:
	rm -rf .dart_tool $(TEST_RESULTS_DIR)
