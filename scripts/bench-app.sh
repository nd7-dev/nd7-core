#!/usr/bin/env bash
# Build the macOS test app and run every end-to-end benchmark it has.
#
# Each mode prints a human-readable block and one JSON line, so a baseline doc can
# quote the numbers without anyone retyping them. Every command is echoed before it
# runs.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT_DIR/apps/macos-shell/.build/release/Nd7App"
DATA_DIR="$ROOT_DIR/build/bench-data"
RESULT_DIR="$ROOT_DIR/build/bench-results"
LATENCY_SAMPLES=200
SCROLL_RUNS=3
STARTUP_RUNS=5
COLD=0
BUILD=1

while [[ $# -gt 0 ]]; do
    case "$1" in
        --latency) LATENCY_SAMPLES="$2"; shift 2 ;;
        --scroll-runs) SCROLL_RUNS="$2"; shift 2 ;;
        --startup-runs) STARTUP_RUNS="$2"; shift 2 ;;
        --data-dir) DATA_DIR="$2"; shift 2 ;;
        --skip-build) BUILD=0; shift ;;
        --cold) COLD=1; shift ;;
        -h|--help)
            cat <<'USAGE'
Usage: scripts/bench-app.sh [options]
  --latency N        keystroke samples (default 200)
  --scroll-runs N    runs per scroll file (default 3; a single run is too noisy)
  --startup-runs N   startup runs per condition (default 5)
  --data-dir DIR     where the scroll test files live (default build/bench-data)
  --skip-build       use the release binary already built
  --cold             also measure cold start, which DELETES the Metal shader
                     caches this binary writes. macOS keys those caches by GPU and
                     compiler version, not by executable, so every Metal app on
                     this account shares them and will recompile its shaders once.
USAGE
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

mkdir -p "$RESULT_DIR"

run() {
    echo "+ $*"
    "$@"
}

# Run one benchmark mode, showing its output and keeping a copy to read numbers from.
run_app() {
    local out="$1"; shift
    echo "+ $APP $*"
    "$APP" "$@" | tee "$out"
}

json_number() {  # json_number <file> <key>
    grep -o "\"$2\":[0-9.]*" "$1" | head -1 | cut -d: -f2
}

median() {
    sort -g | awk '
        { v[NR] = $1 }
        END {
            if (NR == 0) { print "nan"; exit }
            if (NR % 2) printf "%.3f\n", v[(NR + 1) / 2]
            else printf "%.3f\n", (v[NR / 2] + v[NR / 2 + 1]) / 2
        }'
}

dir_bytes() { du -sk "$1" | awk '{print $1 * 1024}'; }

echo "=== 1. Build (release) ==="
if [[ "$BUILD" -eq 1 ]]; then
    run "$ROOT_DIR/scripts/build-macos-xcframework.sh" --release
    run swift build -c release --package-path "$ROOT_DIR/apps/macos-shell"
else
    echo "(skipped)"
fi
test -x "$APP" || { echo "missing $APP" >&2; exit 1; }

echo
echo "=== 2. Scroll test files ==="
if [[ -f "$DATA_DIR/ascii-50mb.txt" && -f "$DATA_DIR/sgr-20mb.txt" && -f "$DATA_DIR/mixed-20mb.txt" ]]; then
    echo "(already generated in $DATA_DIR)"
else
    run "$ROOT_DIR/scripts/gen-bench-files.sh" "$DATA_DIR"
fi

echo
echo "=== 3. Keystroke latency ==="
run_app "$RESULT_DIR/latency.txt" --bench-latency "$LATENCY_SAMPLES"

echo
# Throughput is dominated by how the kernel happens to chunk the PTY output, which
# swings by more than an order of magnitude between runs, so take the median.
echo "=== 4. Scroll throughput ==="
for name in ascii-50mb sgr-20mb mixed-20mb; do
    rates=()
    for i in $(seq 1 "$SCROLL_RUNS"); do
        run_app "$RESULT_DIR/scroll-$name-$i.txt" --bench-scroll "$DATA_DIR/$name.txt"
        rates+=("$(json_number "$RESULT_DIR/scroll-$name-$i.txt" bytes_per_s)")
    done
    echo "{\"mode\":\"scroll_summary\",\"file\":\"$name\",\"runs\":$SCROLL_RUNS,\"median_bytes_per_s\":$(printf '%s\n' "${rates[@]}" | median)}"
done

echo
echo "=== 5. Startup and memory ==="
warm_ms=()
for i in $(seq 1 "$STARTUP_RUNS"); do
    run_app "$RESULT_DIR/startup-warm-$i.txt" --bench-startup
    warm_ms+=("$(json_number "$RESULT_DIR/startup-warm-$i.txt" startup_to_first_frame_ms)")
done
warm_median="$(printf '%s\n' "${warm_ms[@]}" | median)"

cold_median="null"
if [[ "$COLD" -eq 1 ]]; then
    # macOS has no per-executable Metal cache: the compiled-library and compiled-function
    # caches are keyed by compiler and GPU version and shared by every Metal process on
    # the account. The closest thing to "this binary's cache" is the set of entries a run
    # of this binary touches, so find those and delete only them.
    cache_root="$(getconf DARWIN_USER_CACHE_DIR)com.apple.metal"
    marker="$RESULT_DIR/.cache-probe"
    cold_ms=()
    for i in $(seq 1 "$STARTUP_RUNS"); do
        touch "$marker"
        "$APP" --bench-startup >/dev/null
        while IFS= read -r entry; do
            echo "+ rm -rf $entry"
            rm -rf "$entry"
        done < <(find "$cache_root" -mindepth 1 -maxdepth 1 -type d -newer "$marker")
        run_app "$RESULT_DIR/startup-cold-$i.txt" --bench-startup
        cold_ms+=("$(json_number "$RESULT_DIR/startup-cold-$i.txt" startup_to_first_frame_ms)")
    done
    rm -f "$marker"
    cold_median="$(printf '%s\n' "${cold_ms[@]}" | median)"
else
    echo "(cold runs skipped; pass --cold to clear the Metal shader cache and measure them)"
fi
echo "{\"mode\":\"startup_summary\",\"runs\":$STARTUP_RUNS,\"warm_median_ms\":$warm_median,\"cold_median_ms\":$cold_median}"

echo
echo "=== 6. Binary sizes ==="
lib="$ROOT_DIR/build/macos-lib/libnd7_render.a"
xcf="$ROOT_DIR/build/Nd7Render.xcframework"
run ls -l "$lib" "$APP"
run du -sh "$xcf"
echo "{\"mode\":\"sizes\",\"static_lib_bytes\":$(stat -f%z "$lib"),\"xcframework_bytes\":$(dir_bytes "$xcf"),\"executable_bytes\":$(stat -f%z "$APP")}"
