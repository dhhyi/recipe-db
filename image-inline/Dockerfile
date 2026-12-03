FROM benz0li/ghc-musl:9.6@sha256:9bde8aee4f8a2d77a11acd82dd12b3c7f319d65cda09eaa435faa4cefc0bf4a5 AS builder
WORKDIR /image-inline
COPY image-inline.cabal /image-inline/
RUN cabal update && cabal build --enable-executable-static --only-dependencies
COPY Main.hs /image-inline/
RUN cabal build --enable-executable-static
RUN cp "$(cabal list-bin image-inline)" /image-inline/image-inline

FROM busybox:1.37.0-musl@sha256:f6a95d611e0a8780fabdb2aec43e31275b2720dfefa3e41b16835bfc42454478 AS healthcheck

FROM scratch
WORKDIR /app
COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=builder /image-inline/image-inline /app/image-inline
COPY --from=healthcheck /bin/busybox /bin/busybox
EXPOSE 3000
HEALTHCHECK --start-period=60s --start-interval=10s --interval=60s --timeout=20s --retries=3 \
  CMD ["/bin/busybox", "wget", "-q", "-T", "20", "-Y", "off", "-O", "/dev/null", "http://127.0.0.1:3000/health"]
CMD [ "/app/image-inline" ]
