FROM ghcr.io/spinframework/spin@sha256:f5051420e760b1a6e593779405a8a4dc348058fa9cc31d1ca64eb726988cbd40 AS spin
FROM debian:trixie-slim@sha256:f6b08b09a05725f9431502d3b5714f5c4576e82c1a84fa1debe0c24a7e0c3ec4 AS builder

ARG TARGETARCH
RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential ca-certificates curl git python3 \
  && rm -rf /var/lib/apt/lists/*

COPY wasm/install-build-tools.sh /tmp/install-build-tools.sh
RUN sh /tmp/install-build-tools.sh "$TARGETARCH"
COPY --from=spin /usr/local/bin/spin /usr/local/bin/spin

RUN git clone https://github.com/IoLanguage/io.git /opt/io \
  && git -C /opt/io checkout d2a5fb6b189e990424d179ac6b62f3bcdd13c868 \
  && git -C /opt/io submodule update --init --recursive \
  && sed -i 's/-fno-exceptions -O2/-Wno-error=incompatible-pointer-types -fno-exceptions -O2/' /opt/io/Makefile

WORKDIR /app
COPY lib lib
COPY wasm wasm
RUN git -C /opt/io apply /app/wasm/io-tco.patch \
  && WASI_SDK=/opt/wasi-sdk WIT_BINDGEN=/opt/wit-bindgen/wit-bindgen IO_SOURCE=/opt/io \
    WASI_WIT=/opt/wasi-wit/wit sh wasm/build-component.sh \
  && WASI_SDK=/opt/wasi-sdk WIT_BINDGEN=/opt/wit-bindgen/wit-bindgen IO_SOURCE=/opt/io \
    WASI_WIT=/opt/wasi-wit/wit sh wasm/build-component.sh /app/wasm/test-tco.io /tmp/ratings-tco.wasm \
  && python3 wasm/test-tco.py

FROM debian:trixie-slim@sha256:f6b08b09a05725f9431502d3b5714f5c4576e82c1a84fa1debe0c24a7e0c3ec4
RUN apt-get update \
  && apt-get install -y --no-install-recommends nginx python3 \
  && rm -rf /var/lib/apt/lists/*
COPY --from=spin /usr/local/bin/spin /usr/local/bin/spin
COPY --from=builder /app/wasm/ratings.wasm /app/ratings.wasm
COPY wasm/spin.toml /app/spin.toml
COPY nginx.conf /app/nginx.conf
COPY start.py /app/start.py
WORKDIR /app
ENV DATA_LOCATION=/data
ENTRYPOINT ["python3", "/app/start.py"]
EXPOSE 8456
