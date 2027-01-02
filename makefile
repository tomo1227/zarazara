.DEFAULT_GOAL := build

CONFIGURATION ?= Debug
DERIVED_DATA_PATH ?= .build/Xcode
DERIVED_DATA_PATH_MACOS ?= .build/Xcode-macOS
TEST_DESTINATION ?= platform=iOS Simulator,name=iPhone 18 Pro Max,OS=latest

XCODE_FLAGS = -project ZaraZara.xcodeproj -scheme ZaraZara \
	-configuration "$(CONFIGURATION)" -derivedDataPath "$(DERIVED_DATA_PATH)" \
	CODE_SIGNING_ALLOWED=NO
XCODE_FLAGS_MACOS = -project ZaraZara.xcodeproj -scheme ZaraZara-macOS \
	-configuration "$(CONFIGURATION)" -derivedDataPath "$(DERIVED_DATA_PATH_MACOS)" \
	CODE_SIGNING_ALLOWED=NO
SWIFT_PATHS = ZaraZara ZaraZaraTests

.PHONY: build test test-ios build-macos test-macos lint complex format fmt apm_ci apm_audit

build:
	xcodebuild $(XCODE_FLAGS) -destination 'generic/platform=iOS' build

test: test-ios

# StoreKit only serves its test products to a signed app.
test-ios: XCODE_FLAGS := $(filter-out CODE_SIGNING_ALLOWED=NO,$(XCODE_FLAGS)) \
	CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
# The app connects to StoreKit before the tests can register the test products,
# so they only work from the next launch on. A new simulator needs a launch for it.
test-ios:
	xcodebuild $(XCODE_FLAGS) -destination '$(TEST_DESTINATION)' \
		-parallel-testing-enabled NO \
		-only-testing:ZaraZaraTests/ProStoreTests/testStoreKitConfigurationCanBeRegistered test
	xcodebuild $(XCODE_FLAGS) -destination '$(TEST_DESTINATION)' \
		-parallel-testing-enabled NO -test-timeouts-enabled YES \
		-maximum-test-execution-time-allowance 120 \
		-only-testing:ZaraZaraTests test

build-macos:
	xcodebuild $(XCODE_FLAGS_MACOS) -destination 'generic/platform=macOS' build

test-macos:
	xcodebuild $(XCODE_FLAGS_MACOS) -destination 'platform=macOS' \
		-parallel-testing-enabled NO -test-timeouts-enabled YES \
		-maximum-test-execution-time-allowance 120 \
		-only-testing:ZaraZaraTests-macOS test

lint:
	xcrun swift-format lint --strict --recursive $(SWIFT_PATHS)

complex:
	swiftlint lint --config .swiftlint.yml $(SWIFT_PATHS)

fmt format:
	xcrun swift-format format --in-place --recursive $(SWIFT_PATHS)

apm_ci:
	apm install --policy ./apm-policy.yml --frozen

apm_audit:
	apm audit --ci --policy ./apm-policy.yml
