# Common tasks. Prerequisites: Rust (rustup), Xcode 27, Python 3 for eval scripts.
.PHONY: apple-core test test-core test-apple test-apple-ios app-test app-debug app-run release release-unsigned sparkle-tools appcast publish

DEBUG_APP := build/DerivedData/Build/Products/Debug/Note Taker.app
BINDINGS := stt/apple/SttKit/Sources/SttCoreBindings/stt_core.swift

apple-core:            ## Build SttCoreFFI.xcframework (macOS and iOS) and the Swift bindings
	REQUIRE_IOS=1 ./scripts/build-apple-core.sh

test: test-core test-apple test-apple-ios app-test

test-core:             ## Rust core tests
	cd stt/core && cargo test --workspace --exclude stt-eval

test-apple: apple-core ## Swift package tests
	swift test --package-path stt/apple/SttKit
	swift test --package-path apps/apple/Packages/NoteTakerUI

test-apple-ios: apple-core ## Swift package tests on an iOS simulator (IOS_SIMULATOR=<udid> to pick one)
	./scripts/ios-test.sh stt/apple/SttKit SttKit
	./scripts/ios-test.sh apps/apple/Packages/NoteTakerUI NoteTakerUI

app-test: apple-core   ## macOS app tests (hosted)
	xcodebuild test -project apps/apple/NoteTaker.xcodeproj -scheme NoteTaker-macOS \
	  -destination 'platform=macOS' -derivedDataPath build/DerivedData

# A Debug build for trying things out: ad hoc signed, no Sparkle. It uses the real library, so
# quit the installed app first (LibraryLock). The core is rebuilt only when stt/core changed.
app-debug:             ## Debug build of the macOS app in build/DerivedData
	@if [ ! -f "$(BINDINGS)" ] || [ -n "$$(find stt/core -path stt/core/target -prune -o \
	  \( -name '*.rs' -o -name 'Cargo.toml' -o -name 'Cargo.lock' \) -newer "$(BINDINGS)" -print | head -1)" ]; then \
	  $(MAKE) apple-core; fi
	xcodebuild build -quiet -project apps/apple/NoteTaker.xcodeproj -scheme NoteTaker-macOS \
	  -configuration Debug -destination 'platform=macOS' -derivedDataPath build/DerivedData
	@echo "Built $(DEBUG_APP)"

app-run: app-debug     ## Debug build, then open it
	open "$(DEBUG_APP)"

# Releases (docs/release.md, ADR 0008)
release:               ## Signed, notarized DMG and ZIP in build/release/<version>/
	./scripts/release.sh

release-unsigned:      ## Everything up to signing (no certificate needed)
	./scripts/release.sh --unsigned

sparkle-tools:         ## Print the folder with Sparkle's generate_keys and generate_appcast
	@./scripts/sparkle-tools.sh

appcast:               ## Add build/release/$(VERSION) to the update feed: make appcast VERSION=0.1.0
	./scripts/appcast.sh $(VERSION)

publish:               ## Upload a release to the public releases repository (asks first)
	./scripts/publish.sh $(VERSION)
