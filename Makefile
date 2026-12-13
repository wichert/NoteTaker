# Common tasks. Prerequisites: Rust (rustup), Xcode 27, Python 3 for eval scripts.
.PHONY: apple-core test test-core test-apple app-test release release-unsigned sparkle-tools appcast publish

apple-core:            ## Build SttCoreFFI.xcframework and the Swift bindings
	./scripts/build-apple-core.sh

test: test-core test-apple app-test

test-core:             ## Rust core tests
	cd stt/core && cargo test --workspace --exclude stt-eval

test-apple: apple-core ## Swift package tests
	swift test --package-path stt/apple/SttKit
	swift test --package-path apps/apple/Packages/NoteTakerUI

app-test: apple-core   ## macOS app tests (hosted)
	xcodebuild test -project apps/apple/NoteTaker.xcodeproj -scheme NoteTaker-macOS \
	  -destination 'platform=macOS' -derivedDataPath build/DerivedData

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
