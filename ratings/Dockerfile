FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
RUN apt-get update && apt-get install -y --no-install-recommends apache2 python3 ca-certificates curl xz-utils \
  && rm -rf /var/lib/apt/lists/*
RUN sh -c 'case "$(dpkg --print-architecture)" in \
      amd64) arch=x86_64; checksum=a18020674fac4107f329bc9ed720ea9c88e4b30a61e8a527787bcce051123d32 ;; \
      arm64) arch=aarch64; checksum=a263f34aefad1b24ba4d9ca635ddfea415f4acfe3f3f1bb6d4525c34fc6a7397 ;; \
      *) echo "Unsupported Wasmtime architecture" >&2; exit 1 ;; \
    esac \
    && curl -fsSL "https://github.com/bytecodealliance/wasmtime/releases/download/v51.0.0/wasmtime-v51.0.0-${arch}-linux.tar.xz" -o /tmp/wasmtime.tar.xz \
    && echo "$checksum  /tmp/wasmtime.tar.xz" | sha256sum -c - \
    && tar -xJf /tmp/wasmtime.tar.xz -C /tmp \
    && cp "/tmp/wasmtime-v51.0.0-${arch}-linux/wasmtime" /usr/local/bin/wasmtime \
    && rm -r /tmp/wasmtime.tar.xz "/tmp/wasmtime-v51.0.0-${arch}-linux"'
ADD --chmod=644 --checksum=sha256:4b8a1c54fcb97a8ea3534ada815a25459c42073f30aa226bce87a621fd8046aa https://github.com/IoLanguage/io/releases/download/2026.11.30/io_static.wasm /opt/io.wasm
RUN wasmtime compile --target "$(uname -m)-unknown-linux-gnu" -O opt-level=2 -o /opt/io.cwasm /opt/io.wasm
WORKDIR /app
COPY lib lib
COPY main.io apache.conf request.cgi start.py ./
RUN chmod 755 request.cgi
ENV DATA_LOCATION=/data
STOPSIGNAL SIGTERM
ENTRYPOINT ["/usr/bin/python3", "/app/start.py"]
EXPOSE 8456 8457
HEALTHCHECK --start-period=60s --start-interval=10s --interval=60s --timeout=20s --retries=3 \
  CMD ["sh", "-c", "listen=${LISTEN-0.0.0.0:8456}; case \"$listen\" in *:*) host=${listen%:*}; port=${listen##*:};; *) host=127.0.0.1; port=$listen;; esac; case \"$host\" in 0.0.0.0|'*') host=127.0.0.1;; '[::]') host='[::1]';; esac; exec curl --fail --silent --show-error --max-time 20 --noproxy '*' --output /dev/null \"http://$host:$port/health\""]
