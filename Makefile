.PHONY: build release test coverage clean

build:
	swift build

release:
	swift build -c release

test:
	swift test

coverage:
	swift test --enable-code-coverage
	@BUILD_DIR=$$(swift build --show-bin-path) && \
	TEST_BINARY=$$(find $$BUILD_DIR -name '*.xctest' -type d | head -1) && \
	CODECOV_DIR="$$BUILD_DIR/codecov" && \
	xcrun llvm-cov report \
		"$$TEST_BINARY/Contents/MacOS/$$(basename "$$TEST_BINARY" .xctest)" \
		--instr-profile "$$CODECOV_DIR/default.profdata" \
		--ignore-filename-regex='.build/checkouts|Tests/'

clean:
	swift package clean
