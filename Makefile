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
	CODECOV_DIR="$$BUILD_DIR/codecov" && \
	PROFDATA="$$CODECOV_DIR/default.profdata" && \
	if [ "$$(uname -s)" = "Darwin" ]; then \
		LLVM_COV="xcrun llvm-cov"; \
		OBJECTS=$$(find "$$BUILD_DIR" -maxdepth 2 -name '*.xctest' -type d | while read -r bundle; do \
			name=$$(basename "$$bundle" .xctest); \
			bin="$$bundle/Contents/MacOS/$$name"; \
			if [ -x "$$bin" ]; then printf ' -object %s' "$$bin"; fi; \
		done); \
	else \
		LLVM_COV="llvm-cov"; \
		OBJECTS=$$(find "$$BUILD_DIR" -maxdepth 2 -name '*.xctest' -type f -perm /111 | while read -r bin; do \
			printf ' -object %s' "$$bin"; \
		done); \
	fi && \
	FIRST_BIN=$$(printf '%s' "$$OBJECTS" | awk '{print $$2}') && \
	REST_OBJECTS=$$(printf '%s' "$$OBJECTS" | sed 's/^ -object [^ ]*//') && \
	$$LLVM_COV report "$$FIRST_BIN" $$REST_OBJECTS \
		--instr-profile "$$PROFDATA" \
		--ignore-filename-regex='.build/checkouts|Tests/'

clean:
	swift package clean
