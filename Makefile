# LocalAgent command contract. Run every command from the repository root. See AGENTS.md.
#
# core/ is the Swift package (inference, storage, tools, view models, the native panels);
# electron/ is the app: the main process, the renderer, and the Swift bridge that links
# the package into the main process as a Node-API module.

SHELL := /bin/bash
.DEFAULT_GOAL := help
NPM_CI := npm ci --include=dev --no-audit --no-fund
# The grep drops MLX shader-compile noise; pipefail keeps the test run's exit status.
SWIFT_TEST := swift test --enable-code-coverage -q 2>&1 | grep -v -e '\.dia' -e '^$$'

.PHONY: help doctor build run install-check test test-headful test-core test-electron test-model test-electron-model lint gallery version version-check publish clean

help:
	@echo "make doctor         check the toolchain and list local models"
	@echo "make build          package LocalAgent.app in electron/build/"
	@echo "make run            build, install as /Applications/LocalAgent.app, and open it"
	@echo "make install-check  is the installed app built from this checkout's code?"
	@echo "make test           Swift tests and the coverage gate, then the Electron tests, with windows hidden"
	@echo "make test-headful   the same suite with visible windows, including native panel, focus, tab and click tests"
	@echo "make test-core      only the Swift package's tests and the coverage gate"
	@echo "make test-electron  only the Electron tests: unit tests, then the packaged app"
	@echo "make test-model     the Swift tests, also those that load a real local model"
	@echo "make test-electron-model  the Electron tests, also generating with a real local model"
	@echo "make lint           format and lint the Swift code, check the Electron scripts, type-check the renderer"
	@echo "make gallery        screenshots of every screen, light and dark (NAME=<scenario> for one)"
	@echo "make version        print the app's version"
	@echo "make version-check  maintainers only, check the release note against origin/main"
	@echo "make publish        maintainers only, prepare a public release (TO=<folder>)"
	@echo "make clean          remove build output"

doctor:
	@scripts/doctor.sh

# Installs the pinned packages, builds the renderer with Vite and the Swift bridge with
# Xcode, and packages electron/build/LocalAgent-darwin-arm64/LocalAgent.app. The first
# build in a new checkout takes a few minutes; the native log is electron/build/native.log.
build:
	@cd electron && $(NPM_CI) && npm run build

# The one way to run the app: build, install as /Applications/LocalAgent.app (quitting
# the copy there first), open it, and say what is installed.
run: build
	@cd electron && npm run install-app

# Exits non-zero, and says so, when the installed app was not built from this checkout's
# current app inputs (scripts/build-stamp.sh).
install-check:
	@bash electron/scripts/install.sh check

test:
	@$(MAKE) test-core
	@$(MAKE) test-electron

# Only this opt-in run takes focus. LOCALAGENT_HEADFUL=1 also works with either half.
test-headful:
	@LOCALAGENT_HEADFUL=1 $(MAKE) test

# Every gated file in core/Sources must be at 100% line coverage. Exclusions, each with a
# reason, are in core/scripts/coverage-exclusions.txt.
test-core:
	@set -o pipefail; cd core && $(SWIFT_TEST)
	@core/scripts/coverage.sh

# Node and renderer unit tests, then the packaged app in a disposable profile.
test-electron: build
	@cd electron && npm test

# Opt-in: tests that need a real model from the Hugging Face cache. Never run by default.
test-model:
	@set -o pipefail; cd core && LOCALAGENT_MODEL_TESTS=1 $(SWIFT_TEST)
	@core/scripts/coverage.sh

test-electron-model: build
	@cd electron && LOCALAGENT_MODEL_TESTS=1 npm test

lint:
	@swift format format --configuration .swift-format --in-place --recursive core/Sources core/Tests core/Package.swift electron/Bridge electron/CLI
	@swift format lint --configuration .swift-format --strict --recursive core/Sources core/Tests core/Package.swift electron/Bridge electron/CLI
	@for f in scripts/*.mjs .agents/skills/*/scripts/*.mjs electron/main/*.{cjs,mjs} electron/scripts/*.{cjs,mjs} electron/scripts/gallery/*.cjs electron/tests/*.{cjs,mjs}; do [ ! -f "$$f" ] || node --check "$$f" || exit 1; done
	@cd electron && { [ -d node_modules ] || $(NPM_CI); } && npm run --silent typecheck

# The renderer's screenshot gallery: every scenario in electron/scripts/gallery, light and
# dark, written to .context/gallery/. NAME=<scenario> draws one.
gallery:
	@cd electron && { [ -d node_modules ] || $(NPM_CI); } && npm run gallery -- $(NAME)

# The app's version and the rule of one new release note per pull request.
version:
	@scripts/version.sh

version-check:
	@scripts/version.sh check

# One commit and one tag in a clone of the public repository, without this history. Pushes
# nothing. scripts/publish.sh explains it.
publish:
	@test -d release-notes || { echo "Publishing is for maintainers in the development repository. See CONTRIBUTING.md." >&2; exit 1; }
	@scripts/publish.sh "$(TO)"

# Build output. A checkout from before 0.23.0 may also hold what the removed SwiftUI edition
# generated in swiftui-appkit/ (its sources went with the commit that removed it): its build
# folders, its Xcode project and Info.plist. Those go too, and the folder once nothing else
# is in it.
LEGACY := swiftui-appkit
clean:
	@rm -rf core/.build electron/build electron/ElectronBridge.xcodeproj
	@rm -rf $(LEGACY)/.build $(LEGACY)/build $(LEGACY)/.swiftpm $(LEGACY)/LocalAgent.xcodeproj $(LEGACY)/App/Info.plist
	@[ ! -d $(LEGACY) ] || find $(LEGACY) -depth \( -type f -name .DS_Store -delete \) -o \( -type d -empty -delete \)
