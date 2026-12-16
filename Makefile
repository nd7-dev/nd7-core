# The same checks CI runs, split so one kind can run alone.
#
# `test-seams` is on throughout: the `nd7_exec` and `nd7_exec_e2e` tests need
# it, and clippy has to see the code behind it.
#
# The tests cannot run inside an nd7 session. Seatbelt refuses a second
# profile, and `nd7-exec` sees itself already confined and skips the session
# lookup, so every kernel and end-to-end test fails for that one reason.
# `nd7 run` sets `ND7_SESSION`, and the test targets refuse when it is set.

FEATURES := --features test-seams
BENCH_BIN := target/release/examples/bench
BENCH_LOCK := /tmp/nd7-bench.lock
BENCH_BASELINE := bench/baseline.json
BENCH_TMP := /tmp/nd7-bench-current.json

.PHONY: check fmt fmt-fix clippy clippy-fix test unit integration e2e render-test swift-test verify-all bench bench-baseline outside-session install

## Everything CI runs, in CI's order.
check: fmt clippy test

## Formatting, as a check only.
fmt:
	cargo fmt --check

## Reformat in place.
fmt-fix:
	cargo fmt

## Lints over the entire workspace (all crates, binaries and tests), warnings as errors.
clippy:
	cargo clippy --workspace --all-targets $(FEATURES) -- -D warnings

## Apply clippy's mechanical fixes. Read the diff afterwards.
clippy-fix:
	cargo clippy --fix --allow-dirty --workspace --all-targets $(FEATURES)

## Fails with one line when run from inside an nd7 session; see the top.
outside-session:
	@test -z "$$ND7_SESSION" || { \
		echo "make: the tests cannot run inside an nd7 session; use a plain terminal" >&2; \
		exit 1; \
	}

## Every Rust test across the full workspace (nd7-core, nd7-proto, nd7-render, aimd).
test: outside-session
	cargo test --workspace $(FEATURES)

## nd7-render crate tests only (including headless Metal ghostty_parity & golden).
render-test:
	cargo test -p nd7-render

## Native macOS Swift shell test suite (requires build/Nd7Render.xcframework).
swift-test:
	swift test --package-path apps/macos-shell

## Complete verification gate: Rust workspace + Swift macOS shell.
verify-all: check swift-test

## Rerun the renderer benchmark suite under lockf and fail if any gated metric regresses >5%.
bench:
	cargo build -p nd7-render --release --example bench
	lockf -k $(BENCH_LOCK) $(BENCH_BIN) --json $(BENCH_TMP)
	$(BENCH_BIN) compare --max-regression 5 $(BENCH_BASELINE) $(BENCH_TMP)

## Capture a fresh bench/baseline.json under lockf (for kept optimization rounds).
bench-baseline:
	cargo build -p nd7-render --release --example bench
	lockf -k $(BENCH_LOCK) $(BENCH_BIN) --json $(BENCH_BASELINE)

## Unit tests only: the `#[cfg(test)]` modules in the library and binaries.
unit: outside-session
	cargo test $(FEATURES) --lib --bins

## The files under `tests/`, which drive the built binaries.
integration: outside-session
	cargo test $(FEATURES) --test '*'

## The two that run `nd7-exec` and `nd7 run` against a scratch `~/.nd7`.
e2e: outside-session
	cargo test $(FEATURES) --test nd7_exec --test nd7_exec_e2e

## Build a release and put `nd7` and `nd7-exec` in ~/.cargo/bin, as the
## README does. Cargo rebuilds first if the sources changed.
install:
	cargo install --locked --path .
