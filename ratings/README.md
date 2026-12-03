# Ratings

Implemented in [Io](https://iolanguage.org/) using the official WebAssembly binary run by [Wasmtime](https://wasmtime.dev/), with Apache CGI handling HTTP and closing each HTTP/1 connection. Ratings use per-recipe plaintext storage.

The CGI launcher serializes mutations with a lock on the data directory before Io reads or changes storage. Reads run concurrently without that lock. Io writes a same-filesystem staging file; the launcher atomically replaces the recipe file before returning success, so readers see complete old or new versions and concurrent writes retain every user's rating. All writers sharing storage must use the launcher and the same directory inode on a filesystem supporting `flock`. Flush/close and atomic replacement do not guarantee power-loss durability; collection reads and multi-file resets are not transactions. Each request starts Wasmtime and Io, so process startup limits throughput.

Integration testing (in [`ratings-test`](../ratings-test)) in [Karate](https://www.karatelabs.io/).
