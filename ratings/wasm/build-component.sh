#!/bin/sh
set -eu

: "${WASI_SDK:?}"
: "${WIT_BINDGEN:?}"
: "${IO_SOURCE:?}"
: "${WASI_WIT:?}"

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

case $# in
  0)
    source_file=
    output="$root/wasm/ratings.wasm"
    ;;
  1)
    source_file=
    output=$1
    ;;
  2)
    source_file=$1
    output=$2
    ;;
  *)
    echo "Usage: $0 [output-component | io-source output-component]" >&2
    exit 1
    ;;
esac

mkdir -p "$work/wit/deps/spin" "$work/bindings"
cp -a "$WASI_WIT/deps/." "$work/wit/deps/"
cp "$root/wasm/world.wit" "$work/wit/world.wit"
cp "$root/wasm/sqlite.wit" "$work/wit/deps/spin/sqlite.wit"
"$WIT_BINDGEN" c --world app --out-dir "$work/bindings" "$work/wit"

python3 - "$root" "$work/routes.h" "$source_file" << 'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
source = pathlib.Path(sys.argv[3]).read_text() if sys.argv[3] else "\n".join((
    "sqlFailed := false",
    (root / "lib/request.io").read_text(),
    (root / "lib/routes.io").read_text(),
    (root / "lib/spin_db.io").read_text(),
    (root / "lib/spin_http.io").read_text(),
))
pathlib.Path(sys.argv[2]).write_text(
    "static const char routes_source[] = " + json.dumps(source) + ";\n"
)
PY

cd "$IO_SOURCE"
make -j4 component WASI_SDK="$WASI_SDK"
flags="--target=wasm32-wasip2 --sysroot=$WASI_SDK/share/wasi-sysroot -D__wasi__ -DUSE_BUILTIN_NAN -D__STDC_IEC_559__ -D_WASI_EMULATED_PROCESS_CLOCKS -D_WASI_EMULATED_SIGNAL -fno-exceptions -O2 -msimd128"
# The flags contain compiler arguments, not paths or user input.
# shellcheck disable=SC2086
"$WASI_SDK/bin/clang" $flags -I"$work/bindings" -I"$work" \
  -Ilibs/basekit/source -Ilibs/basekit/source/simd_cph/include \
  -Ilibs/garbagecollector/source -Ilibs/iovm/source -Ideps/parson \
  -c "$root/wasm/bridge.c" -o "$work/bridge.o"
# shellcheck disable=SC2086
"$WASI_SDK/bin/clang" $flags -I"$work/bindings" \
  -c "$work/bindings/app.c" -o "$work/app.o"
find build/obj-p2 -name '*.o' ! -path '*/tools/source/main.o' -print | sort > "$work/objects.txt"
# shellcheck disable=SC2046,SC2086
"$WASI_SDK/bin/clang" $flags -mexec-model=reactor -o "$output" \
  "$work/bridge.o" "$work/app.o" "$work/bindings/app_component_type.o" \
  $(cat "$work/objects.txt") -lwasi-emulated-process-clocks -lwasi-emulated-signal -static
