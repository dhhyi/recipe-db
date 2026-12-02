#!/bin/sh
set -eu

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

case "$(uname -m)" in
  x86_64) arch=amd64 ;;
  aarch64) arch=arm64 ;;
  *)
    echo "Unsupported build architecture" >&2
    exit 1
    ;;
esac

mkdir "$work/tools"
TOOLS_DIR="$work/tools" sh wasm/install-build-tools.sh "$arch"
cp -R /opt/io "$work/io"
git -C "$work/io" apply "$PWD/wasm/io-tco.patch"
sed -i 's/-fno-exceptions -O2/-Wno-error=incompatible-pointer-types -fno-exceptions -O2/' "$work/io/Makefile"
export WASI_SDK="$work/tools/wasi-sdk"
export WIT_BINDGEN="$work/tools/wit-bindgen/wit-bindgen"
export WASI_WIT="$work/tools/wasi-wit/wit"
export IO_SOURCE="$work/io"

sh wasm/build-component.sh "$work/ratings.wasm"
sh wasm/build-component.sh "$PWD/wasm/test-tco.io" "$work/tco.wasm"
OTEL_EXPORTER_OTLP_ENDPOINT=unix:///dev/otel-grpc.sock \
  OTEL_EXPORTER_OTLP_PROTOCOL=grpc python3 wasm/test-tco.py "$work/tco.wasm"
python3 tests/runtime.py "$work/ratings.wasm"
