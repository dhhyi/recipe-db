FROM rust:1-slim-trixie@sha256:b8e062b1c3a80183df83d9ba187cadd2b5ab84bc78d453dbfeb2fccd5f982247 AS chef

RUN apt-get update && apt-get -y install --no-install-recommends musl-tools && apt-get clean && rm -rf /var/lib/apt/lists/*
RUN rust_target=$(rustc -vV | sed -n 's/^host: \(.*\)-unknown-linux-gnu$/\1-unknown-linux-musl/p') \
  && test -n "$rust_target" \
  && printf '%s\n' "$rust_target" > /rust-target \
  && rustup target add "$rust_target"
RUN --mount=type=cache,id=graphql-cargo-registry,target=/usr/local/cargo/registry,sharing=locked \
  cargo install cargo-chef --locked

WORKDIR /app

FROM chef AS planner
COPY Cargo.toml Cargo.lock ./
COPY src src
RUN cargo chef prepare --recipe-path recipe.json

FROM chef AS builder
COPY --from=planner /app/recipe.json recipe.json
RUN --mount=type=cache,id=graphql-cargo-registry,target=/usr/local/cargo/registry,sharing=locked \
  rust_target=$(cat /rust-target) \
  && cargo chef cook --release --target "$rust_target" --recipe-path recipe.json
COPY Cargo.toml Cargo.lock ./
COPY src src
RUN --mount=type=cache,id=graphql-cargo-registry,target=/usr/local/cargo/registry,sharing=locked \
  rust_target=$(cat /rust-target) \
  && cargo build --release --target "$rust_target" \
  && mkdir -p /app/output \
  && cp "target/$rust_target/release/graphql" /app/output/graphql

FROM busybox:1.37.0-musl@sha256:f6a95d611e0a8780fabdb2aec43e31275b2720dfefa3e41b16835bfc42454478 AS healthcheck

FROM scratch

# scratch has no /tmp - async-graphql needs one to spool multipart file uploads to disk
COPY --from=builder --chmod=1777 /tmp /tmp
COPY --from=builder /app/output/graphql /app/graphql
COPY --from=healthcheck /bin/busybox /bin/busybox

EXPOSE 4000
HEALTHCHECK --start-period=60s --start-interval=10s --interval=60s --timeout=20s --retries=3 \
  CMD ["/bin/busybox", "wget", "-q", "-T", "20", "-Y", "off", "-O", "/dev/null", "http://127.0.0.1:4000/health"]
ENTRYPOINT ["/app/graphql"]
