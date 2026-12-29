// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Public library facade for clutch (`namespace clutch;`).
namespace clutch;

import std;
import goose_core from "github.com/Lemon4ksan/goose-core@v0.1.0";
import toml from "github.com/Lemon4ksan/goose-toml@v0.1.0";
import core.bytes;
import core.path;
import core.hash;
import core.config;
import core.build_sidecar;
import split.scanner;
import split.canon;
import split.spec_canon;
import split.globals_canon;
import split.type_closure;
import split.partition;
import split.emit;
