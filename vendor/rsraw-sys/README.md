# rsraw-sys with a newer LibRaw

A copy of [rsraw-sys 0.1.1](https://crates.io/crates/rsraw-sys/0.1.1), which has LibRaw 0.21.3. `LibRaw` holds the folders `src`, `libraw` and `internal` and the licenses of [LibRaw 0.22.3](https://github.com/LibRaw/LibRaw/releases/tag/0.22.3) instead, without changes. `build.rs` also compiles the files that are new in it, and `src/bindings.rs` was generated again.

Remove this folder and the entry under `[patch.crates-io]` in `Cargo.toml` once rsraw-sys comes with LibRaw 0.22 or later.
