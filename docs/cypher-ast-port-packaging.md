# cypher_ast_port packaging (Rust port binary)

## Current state (M5a spike)

- `tools/cypher_ast_port/` is a standalone Rust binary (`cypher_ast_port`) that speaks a 4-byte big-endian framed JSON protocol over stdin/stdout (see `src/main.rs`).
- Elixir uses it as a **Port executable** (spawned with `Port.open({:spawn_executable, ...}, packet: 4)`), not a NIF.
- The application starts a long-lived `StreamingGraph.Cypher.Parser.DecypherPort` that runs `target/debug/cypher_ast_port`; build it first with `cargo build --manifest-path tools/cypher_ast_port/Cargo.toml` (CI does this in an explicit step before `mix ci`). The M5a golden-fixture spike test (`test/streaming_graph/cypher/decypher_port_spike_test.exs`) builds its own copy on demand.
- Toolchain follows stable via `tools/cypher_ast_port/rust-toolchain.toml` (minimal profile plus `rustfmt`), so CI can use the ubuntu-24.04 runner's preinstalled toolchain; parser dep is pinned (`decypher = "=0.6.1"`).

This is fine for a spike, but not a user-facing packaging strategy.

## Constraints

- **Not a NIF.** `rustler_precompiled` solves NIF loading (`:erlang.load_nif`) and is the wrong abstraction for a Port binary.
- **Runtime dependency is an executable path**, not a dynamically loaded BEAM module.
- Users installing as a Mix dep (`mix deps.get`) may not have a Rust toolchain; CI/release builders usually do.
- The binary must match the host OS/arch and be executable from `priv/` (or a resolved path) inside the compiled dep.
- Worktrees should not each pay a full Rust compile / duplicate `target/` cost when possible (see caching issue).

## Options considered

| Option | How it works | Pros | Cons / fit |
| --- | --- | --- | --- |
| **A. Build from source at compile time (`elixir_make`/Mix compiler)** | Add a Mix compiler (e.g. `elixir_make` driving a Makefile that runs `cargo build --release`) and place the binary in `priv/cypher_ast_port`. | Simple; no release asset plumbing; works for dev/CI; matches source exactly. | Requires Rust toolchain for every consumer/build; slow cold builds; cross-compilation still manual. |
| **B. Prebuilt binaries downloaded at compile/install time (esbuild/tailwind pattern)** | Publish per-target binaries as GitHub Release assets; Mix task downloads the matching asset to `priv/` with checksum verification; fall back to local build when `CYPHER_AST_PORT_BUILD=1` or no prebuild matches. | No Rust required for common targets; fast consumer builds; proven Elixir pattern for external executables. | Must own release pipeline, target matrix, checksums, and glibc/musl policy; supply-chain/signing surface to manage. |
| **C. `rustler_precompiled`-style NIF packaging** | Use `rustler_precompiled` to fetch/load precompiled artifacts. | Good for NIFs. | **Wrong fit**: this is a Port executable, not a NIF. Could only be reused as inspiration, not directly. |
| **D. Bundle source + `cargo` at runtime / lazy build** | Build on first use. | No compile-time hook. | Surprising latency/failures in production; bad UX; hard to diagnose. |
| **E. Require system-installed binary (`PATH` / env var)** | User installs binary separately. | Minimal packaging code. | Poor DX; version skew; not acceptable as default. |

## Recommendation (M5b+)

Use a **hybrid "prebuilt download, build-from-source fallback"** model, modeled on the Phoenix `esbuild`/`tailwind` executable pattern (not `rustler_precompiled`):

1. **Ship source in the Hex package** (`tools/cypher_ast_port/src`, `Cargo.toml`, `Cargo.lock`, `rust-toolchain.toml`, build script/Makefile) so source builds are always possible.
2. **On `mix compile` (or a dedicated `mix cypher_ast_port.install`)**, resolve the executable in this order:
   - explicit path override (`config :streaming_graph, cypher_ast_port_path: ...` / env var) for dev/custom builds;
   - already-installed matching version in `priv/bin/` (or `_build/...`);
   - prebuilt download for the current target + version + checksum;
   - local `cargo build --release` fallback when Rust is available (`CYPHER_AST_PORT_BUILD=1` or no prebuild).
3. **Store the binary under the app priv dir** (e.g. `priv/bin/cypher_ast_port` or `priv/native/cypher_ast_port`) and resolve via `:code.priv_dir(:streaming_graph)`; never hardcode `tools/.../target/debug`.
4. **Pin version/checksum metadata** in the Elixir module/config (like esbuild's version) so the expected binary is explicit.
5. **Release assets**: GitHub Actions builds target matrix on tag/release, uploads binaries + SHA256 sums; naming includes app version + target triple (e.g. `cypher_ast_port-v0.1.0-x86_64-unknown-linux-gnu`).
6. **Dev/test default**: allow local build path for contributors (`CYPHER_AST_PORT_BUILD=1` or `mix cypher_ast_port.build`) so tests do not depend on release assets. Keep the current test behavior as a dev-only fallback until the install task exists.
7. **Licensing/SBOM note**: prebuilt distribution must carry/retain required Rust dependency notices (decypher is `EUPL-1.2 OR MIT OR Apache-2.0` and this repo uses the MIT option; verify transitive licenses before publishing binaries).

## Why not NIF/precompiled-NIF

A Port gives isolation (parser crash cannot take down the BEAM) and keeps the Rust dependency boundary simple. That is a good fit for an AST parser. Switching to `rustler`/NIF would change failure isolation and would then make `rustler_precompiled` relevant; until then, executable-distribution patterns apply.

## Worktree / caching concern

Building `tools/cypher_ast_port/target/` inside each worktree duplicates Rust compilation artifacts and wastes disk/time. The preferred fix is to avoid per-worktree debug builds entirely by using a resolved prebuilt/release binary in `priv/` (or a shared cache). For local source builds, support an explicit target/cache dir override (e.g. `CARGO_TARGET_DIR` / `MIX_CYPHER_AST_PORT_TARGET_DIR`) or a shared sccache/cargo-home; do not hard-link binaries across worktrees as the primary mechanism because it is brittle across cleanup and platforms. Track the concrete implementation choice in [#79](https://github.com/MegaJ/streaming-graph/issues/79).

## Suggested implementation slices

- [ ] Add `mix cypher_ast_port.build/install` task + config/path resolver (dev path first).
- [ ] Move runtime lookup to `priv/` (or configured path); remove test-only `cargo build` assumption.
- [ ] Add release workflow for prebuilt binaries + checksums.
- [ ] Add download+checksum verification path.
- [ ] Document supported targets and Rust-source build fallback.
