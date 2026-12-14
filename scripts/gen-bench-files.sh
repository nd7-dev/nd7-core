#!/usr/bin/env bash
# Generate the deterministic files `Nd7Terminal --bench-scroll` reads.
#
# Same bytes on every machine and every run, so scroll numbers taken weeks apart
# compare. Nothing here is random; every line is a function of its index.
set -euo pipefail

# Byte-oriented awk, so `length()` counts bytes and the output does not shift with locale.
export LC_ALL=C

if [[ $# -ne 1 || "$1" == "-h" || "$1" == "--help" ]]; then
    echo "Usage: $0 <output-directory>"
    echo "Writes ascii-50mb.txt, sgr-20mb.txt and mixed-20mb.txt."
    exit 2
fi

OUT_DIR="$1"
mkdir -p "$OUT_DIR"

# 50 MB of plain ASCII prose: the baseline, no escape sequences, no wide cells.
gen_ascii() {
    awk -v target="$((50 * 1024 * 1024))" '
    BEGIN {
        n = split("the quick brown fox jumps over lazy dog pack my box with five dozen liquor jugs how vexingly daft zebras jump", w, " ")
        bytes = 0
        for (i = 0; bytes < target; i++) {
            line = sprintf("%07d", i)
            words = 6 + (i % 7)
            for (j = 0; j < words; j++) line = line " " w[((i * 7 + j * 13) % n) + 1]
            print line
            bytes += length(line) + 1
        }
    }'
}

# 20 MB of syntax-coloured source: the colour changes several times per line, so the
# terminal rebuilds attributes instead of merging long runs.
gen_sgr() {
    awk -v target="$((20 * 1024 * 1024))" '
    BEGIN {
        e = sprintf("%c", 27)
        kw = e "[38;5;141m"; fn = e "[38;5;117m"; ty = e "[38;5;215m"
        num = e "[38;5;150m"; str = e "[38;5;180m"; cmt = e "[38;5;243m"; off = e "[0m"
        n = split("parse render encode decode commit flush resize scroll select paint", w, " ")
        bytes = 0
        for (i = 0; bytes < target; i++) {
            name = w[(i % n) + 1] "_" (i % 997)
            if (i % 11 == 0)
                line = "    " cmt "// " name " handles row " (i % 65536) off
            else
                line = "    " kw "pub fn " fn name off "(" kw "self" off ", row: " ty "u32" off \
                       ") -> " ty "Result" off "<" ty "u32" off "> { " kw "let" off " n = " \
                       num (i % 4096) off "; " str "\"" name "\"" off "; " kw "Ok" off "(n) }"
            print line
            bytes += length(line) + 1
        }
    }'
}

# 20 MB of mixed scripts: Arabic and Hebrew (RTL), CJK (wide cells), and emoji
# sequences including ZWJ joins, skin-tone modifiers and flags.
gen_mixed() {
    awk -v target="$((20 * 1024 * 1024))" '
    BEGIN {
        n = split("مرحبا بالعالم|שלום עולם|你好世界|こんにちは世界|안녕하세요 세계|👩‍💻👨‍🚀🧑‍🔬|👋🏽👍🏿✋🏻|🇯🇵🇸🇦🇮🇱🇩🇪|漢字かな交じり文|الخط العربي جميل", s, "|")
        bytes = 0
        for (i = 0; bytes < target; i++) {
            line = sprintf("%06d", i)
            for (j = 0; j < 4; j++) line = line " " s[((i * 3 + j * 7) % n) + 1]
            print line
            bytes += length(line) + 1
        }
    }'
}

echo "==> $OUT_DIR/ascii-50mb.txt"
gen_ascii >"$OUT_DIR/ascii-50mb.txt"
echo "==> $OUT_DIR/sgr-20mb.txt"
gen_sgr >"$OUT_DIR/sgr-20mb.txt"
echo "==> $OUT_DIR/mixed-20mb.txt"
gen_mixed >"$OUT_DIR/mixed-20mb.txt"

echo "==> Done:"
ls -l "$OUT_DIR/ascii-50mb.txt" "$OUT_DIR/sgr-20mb.txt" "$OUT_DIR/mixed-20mb.txt"
