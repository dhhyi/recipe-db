# Ratings runtime

This guide describes the Ratings image's WebAssembly runtime and storage for contributors and operators. For backup and storage-version responsibilities, see the [production operations guide](production-kubernetes.md).

## Runtime and build

The image compiles the Io application and VM into a WASI HTTP component. Spin handles HTTP and SQLite access; Io handles Ratings routes and SQL. A private Nginx proxy closes client connections and forwards requests to Spin on loopback. Nginx limits each request line or header field to one MiB, with four large-header buffers; other network layers may impose stricter limits.

The image build pins Io, the WASI SDK, bindings and Spin. It builds the upstream Io VM without an evaluator patch. Application methods use explicit `return` expressions to avoid duplicate native side effects; see [IoLanguage/io#568: [BUG] Tail-position method call executes the first List append twice](https://github.com/IoLanguage/io/issues/568). The build runs a separate test component against the same VM and SQLite binding to verify this workaround.

The VM still builds from source: the C bridge registers native Io methods for host services, which the official prebuilt Io components do not currently support.

The Ratings project test builds and runs the component in Spin, rather than exercising the obsolete native Io server and addons. Spin handles concurrent requests; the application does not use Io coroutines.

Form and query values that decode to invalid UTF-8 receive a `400` Problem Details response.

## Storage and startup

Spin opens the existing `Ratings(key, userId, value)` SQLite schema directly; the storage version remains 1. `DATA_LOCATION` selects the SQLite file when it ends in `.sqlite`; otherwise it selects a directory containing `db.sqlite`. When unset, the default is `data/db.sqlite`.

The image validates the runtime mode and initializes storage before starting the public listener. Backup mode requires an existing database and Ratings table and never creates either. The service does not manage `storage-version` markers. Initialization failures stop the container instead of reporting readiness. The initialization endpoint is reachable only through loopback and is blocked by the proxy.

Health checks read the Ratings table without changing it, including in backup mode; an unavailable table reports a storage error rather than readiness.
