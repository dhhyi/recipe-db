#!/bin/sh
set -eu

tools_dir=${TOOLS_DIR:-/opt}
downloads=$(mktemp -d)
trap 'rm -rf "$downloads"' EXIT

case "$1" in
  amd64)
    sdk_arch=x86_64
    sdk_sha=b761e3a0721dbae9c09a0059e5fdb2bf917d1b4a8a7b430fb3b5aafb0984b2c4
    wit_arch=x86_64
    wit_sha=bf4efe883ab70d34a4740253911dda20caf895d58a003af58369506b04684cbe
    ;;
  arm64)
    sdk_arch=arm64
    sdk_sha=f7e243dff54d60bcc576e94d6166b69f410f2500ae4a9ceef34315be10e77971
    wit_arch=aarch64
    wit_sha=1f9b4fb9f3af15374e2a2d026f6a1fcd8b48f37655f59f48a32cb421e169cbe4
    ;;
  *)
    echo "Unsupported build architecture: $1" >&2
    exit 1
    ;;
esac

curl -fsSL "https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-34/wasi-sdk-34.0-${sdk_arch}-linux.tar.gz" -o "$downloads/sdk.tar.gz"
echo "$sdk_sha  $downloads/sdk.tar.gz" | sha256sum -c -
mkdir "$tools_dir/wasi-sdk"
tar -xzf "$downloads/sdk.tar.gz" -C "$tools_dir/wasi-sdk" --strip-components=1
curl -fsSL "https://github.com/bytecodealliance/wit-bindgen/releases/download/v0.63.0/wit-bindgen-0.63.0-${wit_arch}-linux.tar.gz" -o "$downloads/wit-bindgen.tar.gz"
echo "$wit_sha  $downloads/wit-bindgen.tar.gz" | sha256sum -c -
mkdir "$tools_dir/wit-bindgen"
tar -xzf "$downloads/wit-bindgen.tar.gz" -C "$tools_dir/wit-bindgen" --strip-components=1
curl -fsSL "https://codeload.github.com/sunfishcode/hello-wasi-http/tar.gz/58e24f6d258f08cdca1b5ad2a0a2a72dd4c14f7c" -o "$downloads/wit.tar.gz"
echo "7e7acb88819aff443cdede84fd9f4ae06518389804d391f5a322d17da131cc03  $downloads/wit.tar.gz" | sha256sum -c -
mkdir "$tools_dir/wasi-wit"
tar -xzf "$downloads/wit.tar.gz" -C "$tools_dir/wasi-wit" --strip-components=1
