# Ratings

Implemented in [Io](https://iolanguage.org/) using the official WebAssembly binary hosted by [Spin](https://spinframework.dev/) through WAGI, with per-recipe plaintext storage.

Writes are deliberately best effort: concurrent updates to the same recipe can lose ratings. We accept this trade-off to keep storage simple because ratings are non-critical, can be entered again, and have few writers.

Integration testing (in [`ratings-test`](../ratings-test)) in [Karate](https://www.karatelabs.io/).
