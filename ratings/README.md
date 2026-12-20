---
publish: true
eleventyNavigation:
  key: ratings
  parent: "Projects: Backend"
---

# `ratings`

Implemented in [Io](https://iolanguage.org/) using the official WebAssembly binary run by [Wasmtime](https://wasmtime.dev/), with Apache CGI serving application requests over h2c with connection reuse. The HTTP/1 control listener closes each connection. Ratings use per-recipe plaintext storage. Root startup transfers ownership of rating files to Apache's unprivileged user without changing storage markers.

The CGI launcher serializes mutations with a lock on the data directory before Io reads or changes storage. Reads run concurrently without that lock, but can queue when Apache's shared worker pool is saturated. Io writes a same-filesystem staging file; the launcher atomically replaces the recipe file before returning success, so readers see complete old or new versions and concurrent writes retain every user's rating. All writers sharing storage must use the launcher and the same directory inode on a filesystem supporting `flock`. The guest inherits the lock so it cannot mutate storage without serialization if its launcher is killed. Flush/close and atomic replacement do not guarantee power-loss durability; collection reads and multi-file resets are not transactions. Each request starts Wasmtime and Io, so process startup limits throughput.

Integration testing (in the [`ratings-test` suite](../ratings-test/README.md)) in [Karate](https://www.karatelabs.io/).

## Related documents

- [Project overview](../docs/projects.md)
