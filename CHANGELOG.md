# Changelog

## [0.2.4](https://github.com/Lemon4ksan/clutch/compare/v0.2.3...v0.2.4) (2027-01-01)


### Bug Fixes

* **split:** guard TLS declaration prefix slices for zero-BCE ([6e03f3f](https://github.com/Lemon4ksan/clutch/commit/6e03f3f2a4f35a5113441837a9e02d076e3f3b81))

## [0.2.3](https://github.com/Lemon4ksan/clutch/compare/v0.2.2...v0.2.3) (2027-01-01)


### Bug Fixes

* **split:** rewrite `GS_PROGRAM_SHARED GS_TLS` runtime variables to extern declarations for Goose v2026.8 output

## [0.2.2](https://github.com/Lemon4ksan/clutch/compare/v0.2.1...v0.2.2) (2026-12-29)


### Bug Fixes

* **split:** preserve C struct member names during canonical identifier rewrites ([f9bf8d2](https://github.com/Lemon4ksan/clutch/commit/f9bf8d2694e445a7da1239699eb506219230fb7a))

## [0.2.1](https://github.com/Lemon4ksan/clutch/compare/v0.2.0...v0.2.1) (2026-12-29)


### Bug Fixes

* **split:** share shard cache across tests via GS_GL accessors, per-shard includes, and canonical bucketing ([#4](https://github.com/Lemon4ksan/clutch/issues/4)) ([bfa9d61](https://github.com/Lemon4ksan/clutch/commit/bfa9d61eee140ca5a47fe18b32092cf69f7e7561))

## [0.2.0](https://github.com/Lemon4ksan/clutch/compare/v0.1.0...v0.2.0) (2026-12-29)


### Features

* **driver:** add goosew frontend, fix relative -I depth, and migrate to shared goose packages ([#2](https://github.com/Lemon4ksan/clutch/issues/2)) ([b19ac20](https://github.com/Lemon4ksan/clutch/commit/b19ac203ef691096d0252c240a1039890cfb4915))

## 0.1.0 (2026-12-07)


### Features

* add C11 process pool, fs, and COFF/ELF/Mach-O shims ([79a85aa](https://github.com/Lemon4ksan/clutch/commit/79a85aaee12a0d56d17fbe39b882f4caedda40a4))
* add constant canonicalizer, transitive type closure, sticky partitioner, and streaming emitter ([b4655f3](https://github.com/Lemon4ksan/clutch/commit/b4655f3f7db8863cbea8e0f07ec6f4b720fd7cc0))
* add PathRef and PathOverflowArena fallback and fix standalone module imports ([ff6b899](https://github.com/Lemon4ksan/clutch/commit/ff6b8994c93fbe0e6680f86f46e5a03d65582f08))
* **cli:** add build, bloat, export, dll, cache, and doctor commands ([1a47404](https://github.com/Lemon4ksan/clutch/commit/1a474046a3c0d52873ab620a04d323a25636b158))
* **clutch:** add spec_canon, run/init/bloat-diff CLI, -O0 fix, and goose-evolve pass ([e1982b0](https://github.com/Lemon4ksan/clutch/commit/e1982b0846e3c83ad464481b7712a331ed6de8d6))
* **driver:** add argv parser, toolchain discovery, cache, linker, and worker pool ([3e751f6](https://github.com/Lemon4ksan/clutch/commit/3e751f63b1db751160e798ee8fba03ebfdcd4ff6))
* **export,build,driver:** bundle native .build sidecars, add cache auto-prune, and close CLI/toolchain gaps ([2e12213](https://github.com/Lemon4ksan/clutch/commit/2e122134c3041302ecf802dcaa6f0f66157da5b3))
* implement zero-copy Goose C lexical scanner and section parser ([86cc071](https://github.com/Lemon4ksan/clutch/commit/86cc07176e2a81069e73f040fd7ab811e1ab88ae))
* scaffold clutch repo with core bytes, sha256, and toml config ([20455bf](https://github.com/Lemon4ksan/clutch/commit/20455bfb2ce3c76eb2cbd408a2d708492a93db27))


### Bug Fixes

* address whole-branch review findings and prevent _root cache poisoning ([37e92fd](https://github.com/Lemon4ksan/clutch/commit/37e92fd5631d04b558b7d18508eab8fb4ff40aeb))
* **bloat:** use deterministic clutch_common_rt.h include in --from-c for cache hits ([7044299](https://github.com/Lemon4ksan/clutch/commit/7044299d69f791d85662eeb7df5cbb8487abe89b))
* **ci:** match lowercase justfile in paths-filter ([53017bd](https://github.com/Lemon4ksan/clutch/commit/53017bdd9d7b2d9d0ed6eb768e587253eb3e7d09))
* guard extern fn-ptr matching and isolate orphan GS_SIMD blocks ([73433cb](https://github.com/Lemon4ksan/clutch/commit/73433cbb49c7054b78bda66d26f366afe928e7aa))
* isolate parallel shards, self-heal corrupt cache, and quote export paths ([acd8754](https://github.com/Lemon4ksan/clutch/commit/acd875430d61ad0ce91d730919b9b8f5effbedaa))
* normalize POSIX PATH matches and guard copy_file against self-truncation ([2611430](https://github.com/Lemon4ksan/clutch/commit/2611430b3a9601829dafc28f3ad44afaf3ba8d69))
* resolve task 1 review findings in bytes, config, and Justfile ([fb73f6e](https://github.com/Lemon4ksan/clutch/commit/fb73f6e1ec588b4ec179666073748e6205dcd4fe))
* **split,driver:** eliminate GS_ALIGN1 type-graph clique, stabilize shard emission, and harden parallel -c passthrough ([c0278d8](https://github.com/Lemon4ksan/clutch/commit/c0278d88ca32146377ce3d6b57db0e58b374f4d0))
* **split,driver:** support relative package includes, per-shard ext_protos, anonymous enums, and mingw-clang stack flag ([2437cf6](https://github.com/Lemon4ksan/clutch/commit/2437cf6b14da5ed6295bfa07948b7ec457d76a5d))


### Miscellaneous Chores

* **ci:** align G-CRAP baseline with Linux goose-lit v0.1.0 ([b812013](https://github.com/Lemon4ksan/clutch/commit/b812013a2dfce037b9040420223b0c25daa6f3ce))
