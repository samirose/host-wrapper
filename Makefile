.POSIX:

CC = cc
CFLAGS = -Wall -Wextra -O2
CLANG = clang

# Linux image for `make test-linux`.
LINUX_TEST_IMAGE = ghcr.io/nixos/nix

# glibc older than 2.34 needs LDLIBS=-lutil for openpty.
LDLIBS =

TEST_HELPERS = tests/winsize-probe tests/run-on-pty tests/arena-probe tests/str-probe

# Modules for the host-wrapper unity build.
WRAPPER_MODULES = output.c affirm.h arena.c str.c protocol.h request.c audit.c allowlist.c execute.c wrapper.c

# Modules for the host-proxy unity build.
PROXY_MODULES = output.c protocol.h

all: host-wrapper host-proxy

.PHONY: all test test-connect test-linux check-posix fuzz fuzz-minimize fuzz-proxy fuzz-proxy-minimize fuzz-coverage fuzz-proxy-coverage clean

host-wrapper: host-wrapper.c $(WRAPPER_MODULES)
	$(CC) $(CFLAGS) -o $@ host-wrapper.c $(LDLIBS)

host-proxy: host-proxy.c $(PROXY_MODULES)
	$(CC) $(CFLAGS) -o $@ host-proxy.c

host-wrapper-test: host-wrapper.c $(WRAPPER_MODULES)
	$(CC) $(CFLAGS) -fsanitize=address,undefined -o $@ host-wrapper.c $(LDLIBS)

# '.' stands for the '#' of #include: makes disagree on a '#' in a recipe.
build/host-proxy.c: host-proxy.c $(PROXY_MODULES)
	mkdir -p build
	awk '/^.include "/ { f = $$2; gsub(/"/, "", f); while ((getline line < f) > 0) print line; close(f); next } { print }' host-proxy.c > $@.tmp
	! grep -n '^.include "' $@.tmp
	mv $@.tmp $@

# Test the file guests compile, not host-proxy.c, so a broken amalgamation fails here.
host-proxy-test: build/host-proxy.c
	$(CC) $(CFLAGS) -fsanitize=address,undefined -o $@ build/host-proxy.c

tests/winsize-probe: tests/winsize-probe.c
	$(CC) $(CFLAGS) -o $@ tests/winsize-probe.c $(LDLIBS)

tests/run-on-pty: tests/run-on-pty.c
	$(CC) $(CFLAGS) -o $@ tests/run-on-pty.c $(LDLIBS)

tests/arena-probe: tests/arena-probe.c affirm.h arena.c
	$(CC) $(CFLAGS) -fsanitize=address,undefined -o $@ tests/arena-probe.c

tests/str-probe: tests/str-probe.c affirm.h str.c
	$(CC) $(CFLAGS) -fsanitize=address,undefined -o $@ tests/str-probe.c

test: host-wrapper-test host-proxy-test $(TEST_HELPERS)
	HOST_WRAPPER=./host-wrapper-test HOST_PROXY=./host-proxy-test ./test.sh
	./test-connect.sh
	./check-posix.sh

test-connect:
	./test-connect.sh

# Runs the whole suite on Linux, whose PTYs behave differently from Darwin's,
# in a VM under Apple's container CLI. The VM gets only the files git would
# see, so no host binary or ignored artefact reaches it.
test-linux:
	@[ "$$(uname -s)" = Darwin ] || { echo "test-linux: macOS only. Run 'make test'."; exit 1; }
	@command -v container >/dev/null 2>&1 || { echo "test-linux: needs Apple's container CLI."; exit 1; }
	git ls-files -z --cached --others --exclude-standard | \
	    tar -c --no-xattrs --no-mac-metadata --null -T - -f - | \
	    container run --rm -i $(LINUX_TEST_IMAGE) sh -c '\
	        set -e; \
	        mkdir /app && cd /app && tar -xf -; \
	        export NIX_CONFIG="experimental-features = nix-command flakes"; \
	        nix develop --command make test'

check-posix:
	./check-posix.sh

# Needs a clang with libFuzzer.
# Omit unused function warnings, because fuzzing does not target everything.
# Do not inline static functions: their edges would merge into the caller's.
FUZZ_CFLAGS = $(CFLAGS) -Wno-unused-function -fno-inline

host-wrapper-fuzzer: fuzz.c $(WRAPPER_MODULES)
	$(CLANG) $(FUZZ_CFLAGS) -fsanitize=fuzzer,address -o $@ fuzz.c

fuzz: host-wrapper-fuzzer fuzz.dict
	mkdir -p corpus
	./host-wrapper-fuzzer -max_total_time=60 -rss_limit_mb=2048 -max_len=70000 -dict=fuzz.dict corpus

fuzz-minimize: host-wrapper-fuzzer
	mkdir -p corpus_min
	./host-wrapper-fuzzer -merge=1 -max_len=70000 corpus_min corpus
	rm -rf corpus
	mv corpus_min corpus

# host-proxy's response decoder, fed its input in reads of varying size
host-proxy-fuzzer: build/host-proxy.c fuzz-proxy.c
	$(CLANG) $(FUZZ_CFLAGS) -fsanitize=fuzzer,address,undefined -o $@ fuzz-proxy.c

fuzz-proxy: host-proxy-fuzzer
	mkdir -p corpus-proxy
	./host-proxy-fuzzer -max_total_time=60 -rss_limit_mb=2048 -max_len=70000 corpus-proxy

fuzz-proxy-minimize: host-proxy-fuzzer
	mkdir -p corpus-proxy_min
	./host-proxy-fuzzer -merge=1 -max_len=70000 corpus-proxy_min corpus-proxy
	rm -rf corpus-proxy
	mv corpus-proxy_min corpus-proxy

COVERAGE_CFLAGS = $(FUZZ_CFLAGS) -O0 -g -fsanitize=fuzzer -fprofile-instr-generate -fcoverage-mapping

build/coverage/host-wrapper-fuzzer: fuzz.c $(WRAPPER_MODULES)
	mkdir -p build/coverage
	$(CLANG) $(COVERAGE_CFLAGS) -o $@ fuzz.c

build/coverage/host-proxy-fuzzer: build/host-proxy.c fuzz-proxy.c
	mkdir -p build/coverage
	$(CLANG) $(COVERAGE_CFLAGS) -o $@ fuzz-proxy.c

fuzz-coverage: build/coverage/host-wrapper-fuzzer
	CLANG=$(CLANG) ./fuzz-coverage.sh host-wrapper corpus

fuzz-proxy-coverage: build/coverage/host-proxy-fuzzer
	CLANG=$(CLANG) ./fuzz-coverage.sh host-proxy corpus-proxy

clean:
	rm -f host-wrapper host-proxy host-wrapper-fuzzer host-proxy-fuzzer host-wrapper-test host-proxy-test
	rm -f $(TEST_HELPERS)
	rm -rf build corpus_min
	rm -f crash-* leak-* timeout-* oom-*
