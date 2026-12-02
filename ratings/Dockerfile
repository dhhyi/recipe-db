FROM ghcr.io/spinframework/spin@sha256:b563143250f447487e04ec325f36217d6f0dab9ac3ab1013060feddfd9e5f5c5
COPY --from=busybox:1.37.0-musl@sha256:f6a95d611e0a8780fabdb2aec43e31275b2720dfefa3e41b16835bfc42454478 /bin/busybox /bin/busybox
ADD --chmod=644 --checksum=sha256:4b8a1c54fcb97a8ea3534ada815a25459c42073f30aa226bce87a621fd8046aa https://github.com/IoLanguage/io/releases/download/2026.11.30/io_static.wasm /opt/io.wasm
WORKDIR /app
COPY lib lib
COPY main.io spin.toml start.sh ./
ENV DATA_LOCATION=/data
ENTRYPOINT ["/bin/busybox", "sh", "/app/start.sh"]
EXPOSE 8456
