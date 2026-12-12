# Common tasks. Prerequisites: Rust (rustup), Xcode 27, Python 3 for eval scripts.
.PHONY: apple-core test test-core test-apple app-test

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
