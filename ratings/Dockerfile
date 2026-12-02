FROM ghcr.io/spinframework/spin@sha256:f5051420e760b1a6e593779405a8a4dc348058fa9cc31d1ca64eb726988cbd40 AS spin
FROM debian:trixie-slim@sha256:f6b08b09a05725f9431502d3b5714f5c4576e82c1a84fa1debe0c24a7e0c3ec4
COPY --from=spin /usr/local/bin/spin /usr/local/bin/spin
ADD --chmod=644 --checksum=sha256:4b8a1c54fcb97a8ea3534ada815a25459c42073f30aa226bce87a621fd8046aa https://github.com/IoLanguage/io/releases/download/2026.11.30/io_static.wasm /opt/io.wasm
WORKDIR /app
COPY lib lib
COPY main.io spin.toml start.sh ./
ENV DATA_LOCATION=/data
ENTRYPOINT ["sh", "/app/start.sh"]
EXPOSE 8456
