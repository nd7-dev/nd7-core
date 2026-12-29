#!/usr/bin/env bash
# Build and package portable Linux (glibc >= 2.28) release tarballs for Aim Roam
# remote hosts:
#   build/release-<version>/aim-<version>-linux-x86_64.tar.gz
#   build/release-<version>/aim-<version>-linux-aarch64.tar.gz
# and update build/release-<version>/SHA256SUMS.txt.
#
# Each tarball contains `aimd` (persistent daemon) and `aim` (CLI) at archive root.
#
# Requirements:
#   - On macOS (cross-compile): `zig`, `cargo-zigbuild`, and rustup targets
#     `x86_64-unknown-linux-gnu` / `aarch64-unknown-linux-gnu`.
#   - On Linux: `cargo-zigbuild` (preferred for glibc 2.28 portability) or native `cargo`.
#
# Usage:
#   ./scripts/build-linux-release.sh [--arch all|x86_64|aarch64] [--glibc 2.28] [--out-dir DIR]
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

ARCH_MODE="all"
GLIBC_VER="2.28"
OUT_DIR=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch) ARCH_MODE="$2"; shift 2 ;;
        --glibc) GLIBC_VER="$2"; shift 2 ;;
        --out-dir) OUT_DIR="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,18p' "$0"
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

VERSION="$(awk -F'"' '/^version *= *"/ { print $2; exit }' "$ROOT_DIR/Cargo.toml")"
test -n "$VERSION" || { echo "ERROR: failed to read version from Cargo.toml" >&2; exit 1; }

if [[ -z "$OUT_DIR" ]]; then
    OUT_DIR="$ROOT_DIR/build/release-$VERSION"
fi
mkdir -p "$OUT_DIR"

ARCHES=()
case "$ARCH_MODE" in
    all) ARCHES=(x86_64 aarch64) ;;
    x86_64|amd64) ARCHES=(x86_64) ;;
    aarch64|arm64) ARCHES=(aarch64) ;;
    *) echo "ERROR: invalid --arch '$ARCH_MODE' (expected all, x86_64, or aarch64)" >&2; exit 2 ;;
esac

USE_ZIGBUILD=0
if command -v cargo-zigbuild >/dev/null 2>&1 && command -v zig >/dev/null 2>&1; then
    USE_ZIGBUILD=1
elif [[ "$(uname -s)" != "Linux" ]]; then
    echo "ERROR: cross-compiling Linux binaries from $(uname -s) requires cargo-zigbuild and zig." >&2
    echo "Install with: brew install zig && cargo install cargo-zigbuild" >&2
    exit 1
fi

sha256_file() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        sha256sum "$1" | awk '{print $1}'
    fi
}

update_checksum_entry() {
    local sums_file="$1"
    local filename="$2"
    local digest="$3"
    local tmp="${sums_file}.tmp.$$"
    if [[ -f "$sums_file" ]]; then
        awk -v f="$filename" '$2 != f { print }' "$sums_file" > "$tmp"
    else
        : > "$tmp"
    fi
    printf '%s  %s\n' "$digest" "$filename" >> "$tmp"
    mv "$tmp" "$sums_file"
}

SUMS_FILE="$OUT_DIR/SHA256SUMS.txt"

for arch in "${ARCHES[@]}"; do
    TRIPLE="${arch}-unknown-linux-gnu"
    if command -v rustup >/dev/null 2>&1; then
        if ! rustup target list --installed | grep -qx "$TRIPLE"; then
            echo "==> Installing rustup target $TRIPLE..."
            rustup target add "$TRIPLE"
        fi
    fi

    if [[ "$USE_ZIGBUILD" -eq 1 ]]; then
        BUILD_TARGET="${TRIPLE}.${GLIBC_VER}"
        echo "==> Building aimd + aim for $BUILD_TARGET (via cargo-zigbuild)..."
        if [[ "$arch" == "aarch64" ]]; then
            # Older cargo-zigbuild releases forward rustc's built-in
            # `-Wl,--fix-cortex-a53-843419` flag, which newer Zig `cc` rejects.
            ZIG_WRAP="$(mktemp "${TMPDIR:-/tmp}/aim-zig-aarch64-linker.XXXXXX.sh")"
            cat > "$ZIG_WRAP" <<WRAP
#!/usr/bin/env bash
args=()
for a in "\$@"; do
    case "\$a" in
        -Wl,--fix-cortex-a53-843419|--fix-cortex-a53-843419) continue ;;
        *) args+=("\$a") ;;
    esac
done
exec zig cc -target aarch64-linux-gnu.${GLIBC_VER} "\${args[@]}"
WRAP
            chmod +x "$ZIG_WRAP"
            CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER="$ZIG_WRAP" \
                cargo zigbuild --release --target "$BUILD_TARGET" -p aimd --bin aimd
            CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER="$ZIG_WRAP" \
                cargo zigbuild --release --target "$BUILD_TARGET" --bin aim
            rm -f "$ZIG_WRAP"
        else
            cargo zigbuild --release --target "$BUILD_TARGET" -p aimd --bin aimd
            cargo zigbuild --release --target "$BUILD_TARGET" --bin aim
        fi
    else
        HOST_ARCH="$(uname -m)"
        if [[ "$HOST_ARCH" != "$arch" ]]; then
            echo "ERROR: cannot natively build $arch on Linux $HOST_ARCH without cargo-zigbuild." >&2
            exit 1
        fi
        echo "==> Building aimd + aim for $TRIPLE (native cargo)..."
        cargo build --release --target "$TRIPLE" -p aimd --bin aimd
        cargo build --release --target "$TRIPLE" --bin aim
    fi

    BIN_DIR="$ROOT_DIR/target/$TRIPLE/release"
    test -x "$BIN_DIR/aimd" || { echo "ERROR: missing $BIN_DIR/aimd" >&2; exit 1; }
    test -x "$BIN_DIR/aim" || { echo "ERROR: missing $BIN_DIR/aim" >&2; exit 1; }

    STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aim-linux-${arch}.XXXXXX")"
    cp "$BIN_DIR/aimd" "$STAGE_DIR/aimd"
    cp "$BIN_DIR/aim" "$STAGE_DIR/aim"
    chmod 0755 "$STAGE_DIR/aimd" "$STAGE_DIR/aim"

    ARCHIVE_NAME="aim-${VERSION}-linux-${arch}.tar.gz"
    ARCHIVE_PATH="$OUT_DIR/$ARCHIVE_NAME"
    # COPYFILE_DISABLE prevents macOS AppleDouble (._*) entries in tarballs.
    COPYFILE_DISABLE=1 tar -C "$STAGE_DIR" -czf "$ARCHIVE_PATH" aimd aim
    rm -rf "$STAGE_DIR"

    DIGEST="$(sha256_file "$ARCHIVE_PATH")"
    update_checksum_entry "$SUMS_FILE" "$ARCHIVE_NAME" "$DIGEST"
    echo "==> Packaged $ARCHIVE_PATH ($DIGEST)"
done

echo "==> Release directory contents:"
ls -lh "$OUT_DIR"
cat "$SUMS_FILE"
