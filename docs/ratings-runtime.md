# Ratings runtime

This guide describes the Ratings image's WebAssembly runtime and storage for contributors and operators. For backup and storage-version responsibilities, see the [production operations guide](production-kubernetes.md).

## Runtime and build

The image runs the official, unmodified Io WebAssembly command in Spin's WAGI executor. Spin accepts HTTP connections and invokes Io with CGI environment variables, request bytes on standard input, and the response on standard output. Io handles routing, validation, JSON responses, and file storage. No C bridge, VM compilation, Python server, or Nginx proxy is involved.

The image pins Spin and verifies the official Io binary's checksum. Application methods use explicit `return` expressions to avoid duplicate native side effects; see [IoLanguage/io#568: [BUG] Tail-position method call executes the first List append twice](https://github.com/IoLanguage/io/issues/568).

WAGI remains supported in the pinned Spin release but is scheduled for deprecation. Moving to a WASI HTTP handler will require an adapter; the current Io command does not export that interface. Spin controls connection persistence; the service no longer forces `Connection: close`. Internal HTTP/2 work is tracked in [#490: Enforce HTTP/2 on internal GraphQL traffic](https://github.com/dhhyi/recipe-db/issues/490).

Project tests run the actual Io command in Spin. Each request has a separate Io execution; the application does not use Io coroutines or a shared in-memory database.

Form and query values that decode to invalid UTF-8 receive a `400` Problem Details response.

## Storage and startup

Storage version 2 uses one `<hex-encoded-recipe-id>.rating` file per recipe. `DATA_LOCATION` selects the data directory, defaulting to `/data`; it no longer accepts a SQLite filename. Each file contains a decimal count, the unrounded average, then one integer rating and hex-encoded UTF-8 user ID per line:

```text
2
3.5
2	616c696365
5	626f62
```

Updates write a complete temporary file, flush and close it, then use Io's `File.moveTo`. This removes the old destination before renaming: it is **not atomic replacement**. A concurrent read can briefly see no file, concurrent writes can lose acknowledged ratings, and a crash can leave a temporary file or no destination. These best-effort guarantees are intentional for ratings. Flush does not provide `fsync` durability. Temporary files are not treated as ratings. Spin runs with both direct mounts and transient-write permission so completed writes reach the mounted directory.

Startup rejects invalid modes and unmigrated `db.sqlite` storage. Production and testing create a missing directory; backup requires an existing directory. Storage-version validation and offline conversion belong to the release workflow, not the service. The service never changes the `storage-version` marker.

Health checks validate rating files without changing them, including in backup mode. Malformed files or unavailable storage report a storage error rather than readiness. The private maintenance API retains its version-1 JSON request contract; it is available only in backup mode. Testing resets remain testing-only.
