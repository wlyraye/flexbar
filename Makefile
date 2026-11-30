DERIVED := build/DerivedData
APP := $(DERIVED)/Build/Products/Debug/FlexBar.app

.PHONY: gen build release test-core lint verify run install clean

gen:
	xcodegen generate --quiet

build: gen
	xcodebuild -project FlexBar.xcodeproj -scheme FlexBar -configuration Debug \
	  -destination 'platform=macOS,arch=arm64' -derivedDataPath $(DERIVED) -quiet build

release: gen
	scripts/build-release.sh

test-core:
	cd Core && swift test

lint:
	scripts/lint/lazy-chains.sh

# Everything that must pass before a handoff. Run the steps serially even with `make -j`.
verify:
	$(MAKE) build
	$(MAKE) test-core
	$(MAKE) lint

run: build
	-pkill -x FlexBar
	open $(APP)

# Install the Debug build to /Applications; the signature and bundle ID stay the same.
install: build
	-osascript -e 'quit app "FlexBar"'
	-pkill -x FlexBar
	rm -rf /Applications/FlexBar.app
	ditto $(APP) /Applications/FlexBar.app
	open /Applications/FlexBar.app

clean:
	rm -rf build FlexBar.xcodeproj Core/.build
