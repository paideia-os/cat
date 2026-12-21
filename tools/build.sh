#!/usr/bin/env bash
# Per-repo build script. Runs paideia-as build over every .pdx source.
#
# Resolves paideia-as via (in order):
#   1. $PAIDEIA_AS env var
#   2. paideia-os checkout sibling to this repo: ../paideia-os/tools/paideia-as/target/release/paideia-as
#   3. $HOME/Development/PaideiaOS/tools/paideia-as/target/release/paideia-as
#   4. paideia-as on $PATH (must be >= 0.21.0)
#
# Requires paideia-as >= 0.21.0. The 0.9.0 shipped in $PATH by default does not
# accept the syntax used in this repo.

set -euo pipefail
cd "$(dirname "$0")/.."

MIN_VERSION="0.21.0"

resolve_paideia_as() {
    if [ -n "${PAIDEIA_AS:-}" ] && [ -x "$PAIDEIA_AS" ]; then
        echo "$PAIDEIA_AS"; return
    fi
    for cand in \
        "../paideia-os/tools/paideia-as/target/release/paideia-as" \
        "$HOME/Development/PaideiaOS/tools/paideia-as/target/release/paideia-as"
    do
        if [ -x "$cand" ]; then
            echo "$cand"; return
        fi
    done
    if command -v paideia-as >/dev/null 2>&1; then
        command -v paideia-as; return
    fi
    return 1
}

# KernelIface, the kernel interface pipe_emit names: $PAIDEIA_KERNEL_IFACE, the paideia-os checkout holding
# this repository, a sibling checkout, then the checkout the resolved paideia-as belongs to
# (<checkout>/tools/paideia-as/target/release/paideia-as). No per-user path is assumed.
resolve_kernel_iface() {
    rel="tools/user/kernel-iface/src/kernel_iface.pdx"
    if [ -n "${PAIDEIA_KERNEL_IFACE:-}" ]; then
        [ -f "$PAIDEIA_KERNEL_IFACE" ] && { echo "$PAIDEIA_KERNEL_IFACE"; return; }
        return 1
    fi
    super="$(git rev-parse --show-superproject-working-tree 2>/dev/null || true)"
    pa_root="$(cd "$(dirname "$PA")/../../../.." 2>/dev/null && pwd || true)"
    for root in ${super:+"$super"} "../paideia-os" ${pa_root:+"$pa_root"}; do
        if [ -f "$root/$rel" ]; then
            echo "$root/$rel"; return
        fi
    done
    return 1
}

version_ge() {
    # $1 = have, $2 = want ; returns 0 if have >= want
    printf '%s\n%s\n' "$2" "$1" | sort -V -C
}

PA="$(resolve_paideia_as || true)"
if [ -z "$PA" ]; then
    echo "[build] FAIL: paideia-as not found. Set PAIDEIA_AS or clone paideia-os as a sibling." >&2
    exit 2
fi
VER="$("$PA" --version | awk '{print $2}')"
if ! version_ge "$VER" "$MIN_VERSION"; then
    echo "[build] FAIL: paideia-as $VER is too old, need >= $MIN_VERSION (found $PA)" >&2
    exit 2
fi
echo "[build] paideia-as $VER at $PA"

BUILD_DIR="build-out"
mkdir -p "$BUILD_DIR"

FAIL=0
COUNT=0
SRC_OBJECTS=()
for pdx in src/*.pdx; do
    [ -f "$pdx" ] || continue
    COUNT=$((COUNT + 1))
    obj="$BUILD_DIR/$(basename "$pdx" .pdx).o"
    if ! "$PA" build --emit elf64 "$pdx" -o "$obj" 2>&1; then
        FAIL=$((FAIL + 1))
    else
        SRC_OBJECTS+=("$obj")
    fi
done

if [ -d tests ]; then
    for pdx in tests/*.pdx; do
        [ -f "$pdx" ] || continue
        COUNT=$((COUNT + 1))
        obj="$BUILD_DIR/tests-$(basename "$pdx" .pdx).o"
        if ! "$PA" build --emit elf64 "$pdx" -o "$obj" 2>&1; then
            FAIL=$((FAIL + 1))
        fi
    done
fi

KIF="$(resolve_kernel_iface || true)"
if [ -z "$KIF" ]; then
    echo "[build] FAIL: kernel_iface.pdx not found. Set PAIDEIA_KERNEL_IFACE=<path>/tools/user/kernel-iface/src/kernel_iface.pdx," >&2
    echo "[build]       or build from a paideia-os checkout (as its submodule, or a sibling ../paideia-os)." >&2
    exit 2
fi
mkdir -p "$BUILD_DIR/kernel-iface"
COUNT=$((COUNT + 1))
if ! "$PA" build --emit elf64 "$KIF" -o "$BUILD_DIR/kernel-iface/kernel_iface.o" 2>&1; then
    FAIL=$((FAIL + 1))
fi

echo "[build] $COUNT source(s), $FAIL failure(s)"
[ "$FAIL" -eq 0 ] || exit 1

# ---- Link cat.elf from the assembled src/ objects (ENH-001, #17) ----------
# cat is a multi-module binary (ArgvDispatch/FileRead/TtySink/Render/
# AuditStub/FileSchema/PipeOut/RawByteChunk/StdinSource/Entry) -- unlike
# the monorepo's self-contained src/user/cat.pdx, every object above must
# link together against one linker script. Mirrors the monorepo build-
# user.sh convention: `ld -nostdlib --warn-common --fatal-warnings -T
# <script> -o <elf> <objects...>`. tests/*.o are deliberately excluded --
# they are fixtures, not part of the shipped binary.
CAT_LINK_SCRIPT="src/cat.ld"
if [ ! -f "$CAT_LINK_SCRIPT" ]; then
    echo "[build] FAIL: linker script missing: $CAT_LINK_SCRIPT" >&2
    exit 1
fi

# --gc-sections keeps only the KernelIface constants cat names.
echo "[link] ld -T $CAT_LINK_SCRIPT -> $BUILD_DIR/cat.elf"
if ! ld -nostdlib --warn-common --fatal-warnings --gc-sections \
    -T "$CAT_LINK_SCRIPT" \
    -o "$BUILD_DIR/cat.elf" \
    "${SRC_OBJECTS[@]}" "$BUILD_DIR/kernel-iface/kernel_iface.o"; then
    echo "[link] FAIL" >&2
    exit 1
fi

echo "[build] OK"
echo "[build] linked: $BUILD_DIR/cat.elf"
