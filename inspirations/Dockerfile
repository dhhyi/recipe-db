FROM nickblah/lua:5.4-luarocks-trixie@sha256:c9ccaeb9589bb0725f926713a1ad42ca2c877bfa6e1f0a1e6d7efc58d564640c AS builder
RUN apt-get update && apt-get install -y build-essential git libssl-dev m4 \
  libcurl4-openssl-dev libidn2-dev libunistring-dev liburiparser-dev
WORKDIR /build
COPY *.rockspec *.lua *.c /build/
RUN luarocks make --tree lua_modules
RUN luarocks install https://raw.githubusercontent.com/dhhyi/Milua/main/milua-0.1-1.rockspec --tree lua_modules

FROM nickblah/lua:5.4-trixie@sha256:42e801f11377fce163a243e721d867b46f08f54efd4ff736ba1d969e4636a8ca
RUN apt-get update \
  && apt-get install -y \
    busybox \
    libssl3t64 \
    libcurl4t64 \
    libidn2-0 \
    libunistring5 \
    liburiparser1 \
    tini \
  && apt-get clean \
  && rm -rf /var/lib/apt/lists/*
COPY --from=builder /build/lua_modules/share/lua /usr/local/share/lua/
COPY --from=builder /build/lua_modules/lib/lua /usr/local/lib/lua/
EXPOSE 8800
ENV DATA_LOCATION=/data
WORKDIR /app
HEALTHCHECK --start-period=60s --start-interval=10s --interval=60s --timeout=20s --retries=3 \
  CMD ["busybox", "wget", "-q", "-T", "20", "-Y", "off", "-O", "/dev/null", "http://127.0.0.1:8800/health"]

ENTRYPOINT [ "tini", "--" ]
CMD [ "lua", "/usr/local/share/lua/5.4/inspirations_server.lua" ]
