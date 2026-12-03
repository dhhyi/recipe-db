FROM alpine:3@sha256:be2656061b536c1883c4034790e21d0a09c5aaaf51968b89368a3c0371ea2c9a AS build
ARG TARGETARCH
RUN apk add --no-cache nim nimble gcc musl-dev git
WORKDIR /app
COPY images.nimble /app/
RUN nimble install -d -y
COPY server.nim storage.nim processing.nim /app/
RUN --mount=type=cache,id=images-nim-${TARGETARCH},target=/root/.cache/nim,sharing=locked \
  nimble build -d:release -y --threads:off --passL:"-static" \
  && strip server

FROM busybox:1.37.0-musl@sha256:f6a95d611e0a8780fabdb2aec43e31275b2720dfefa3e41b16835bfc42454478 AS healthcheck

FROM scratch
COPY --from=build /app/server /server
COPY --from=healthcheck /bin/busybox /bin/busybox
ENV PORT=8000 DATA_LOCATION=/data
EXPOSE 8000
HEALTHCHECK --start-period=60s --start-interval=10s --interval=60s --timeout=20s --retries=3 \
  CMD ["/bin/busybox", "sh", "-c", "exec /bin/busybox wget -q -T 20 -Y off -O /dev/null \"http://127.0.0.1:${PORT-8000}/health\""]
ENTRYPOINT ["/server"]
