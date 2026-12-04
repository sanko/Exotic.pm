# Exotic.pm

Before I repeat bad ideas from my first attempt, let me set out with a plan.

---

## Overview & Goals

**Exotic** is a cross-ecosystem package resolver, sandboxed build system, and artifact metadata engine written in modern Perl (`v5.40+`). It serves three primary consumers from a single unified resolution model:

1. **CLI:** `exotic install cmake`, `exotic info --cflags libsdl3`, `exotic info --json ninja`, `exotic install xrepo::libsdl3`
2. **FFI** (`Affix`, etc.): Direct resolution of shared library paths (`.so`, `.dylib`, `.dll`) and runtime library dependencies.
3. **XS** (`ExtUtils::MakeMaker`, `Module::Build`): Compiler flags, include paths, link flags (including `rpath`), static/shared archives, and build tools.
4. **One-liners & scripts:** `perl -MExotic -e 'install "ninja"'`

### Initial Goals
* **Zero-prerequisite bootstrap:** Out of the box, Exotic requires only Perl v5.40 core (and SSL...). It does not assume `cmake`, `git`, `pkg-config`, or even a C compiler is installed. Recipes declare only the tools they actually need and Exotic can bootstrap missing build tools (`cmake`, `ninja`, `zig`) into its own sandbox.
* **Sandboxed by default:** Exotic never mutates the host OS implicitly. Unqualified package requests reuse compatible existing system installs or build/install into Exotic's isolated store. System package managers (`apt::`, `brew::`, etc.) only mutate the host when explicitly requested.
* **Lazy resolution:** Rather than treating recipes as standalone auto-executing scripts, Exotic loads recipe definitions purely as metadata and resolves/builds targets on demand when requested (or when missing headers/libraries/binaries are required).

---

## The Core Primitive: Receipts

Every resolution (satisfied by Exotic's sandbox store, a fresh source/binary build, or a read-only probe of the host OS) produces a 'receipt' representing the package and its transitive dependency closure.

### Receipt Schema (`.exotic/receipt.json`)
* **Identity & Provenance:**
  * `name`, `version` (concrete resolved version), `kind` (`library`, `header_only`, `binary`, `toolchain`, `meta`)
  * `source` (`sandbox` | `system`), `provider` (`recipe`, `xrepo`, `apt`, `pkgconfig`, `dist`, etc.)
  * `abi_key`, `digest`, `recipe_hash`, etc.
* **Filesystem Paths:**
  * `prefix`
  * `bin_dirs`, `include_dirs`, `lib_dirs`, `pkgconfig_dirs`, `cmake_prefix_dirs`
* **Compiler & Linker Metadata:**
  * `cflags`, `defines`, `ldflags` (including `rpath` entries for sandboxed shared libs)
  * `libs` (link names, e.g., `SDL3`), `shared_libs` (explicit paths for FFI), `static_libs` (explicit paths)
* **Build Configuration & Graph:**
  * `options` (full resolved key/value map with defaults expanded)
  * `dependencies` (list of resolved dependency digests/identifiers)
  * `env` (environment deltas such as `PATH`, `LD_LIBRARY_PATH`/`DYLD_LIBRARY_PATH`)

### Consumer Projections
  * `exotic info --cflags <spec>` -> `include_dirs` + `cflags`
  * `exotic info --libs <spec>` -> `lib_dirs` + `ldflags` + `libs`
  * `exotic info --json <spec>` -> serialized `Receipt`
  * **FFI** ->`shared_libs` + runtime `env`
  * **XS** -> `INC` / `LIBS` with `rpath` or static archive paths


---

## Package Kinds & Provider Ecosystems

Exotic separates **what an artifact is** (*kind*) from **where it comes from** (*provider*).

### Supported Package Kinds
* **Compiled libraries (static / shared):** Verified via headers + `.a`/`.lib` or `.so`/`.dylib`/`.dll` + ABI compatibility.
* **Header-only libraries:** Verified via headers and `include_dirs` (no compiled binary artifact).
* **CLI binaries / tools:** Verified via executable presence in `bin_dirs` / `PATH` and optional version probe.
* **Toolchains / SDKs / runtimes:** Exposes `bin_dirs` and environment variables (`CC`, `CXX`, sysroots, etc.).
* **Prebuilt binary archives:** Downloaded tarballs/zips verified by SHA-256 and staged without a compiler.
* **Discovery-only probes:** Virtual providers (`pkgconfig::`, `cmake::`) that inspect the host without installing.

### Provider Ecosystems
* **First-party:** `recipe` (Exotic's own recipe repository & native build system)
* **C/C++ managers:** `xrepo`, `vcpkg`, `conan`, `clib`, `conda`
* **System OS managers (explicit opt-in for installs):** `apt`, `pacman` (Arch / MSYS2), `brew`, `dnf`/`yum`, `zypper`, `portage`, `apk`, `pkg`, `winget`/`scoop`
* **Language ecosystems:** `cargo`, `nuget`, `pip`/`uv`, `go`, `npm`, `cpanm`
* **System locators (read-only):** `pkgconfig`, `cmake`

---

## Resolution & Sandboxing Policy

### Explicit Provider (`provider::pkg...`, e.g., `apt::somelib`, `xrepo::libsdl3`)
1. Route directly to the named provider.
2. System-mutating installs (`apt::`, `brew::`, etc.) are permitted **only** when explicitly named.
3. Version constraints are verified before or during installation; if the named provider cannot satisfy the requested version, fail explicitly rather than silently installing an incompatible version.

### Unqualified Spec (`pkg...`, e.g., `libsdl3`, `cmake@>=3.25`)
1. **Check Sandbox Store:** Look up matching concrete versions + `abi_key`/options in Exotic's local store. Return immediately on hit.
2. **Read-Only Host Probe:** Inspect the host OS without mutating it (pure-Perl `.pc` parsing, `PATH` binary version checks, standard library/header dirs, or `cmake`/compiler checks if available):
   * If *no version* is specified, or the host version *satisfies* the constraint (e.g., `>=3.25` matched by `3.30`), synthesize a `system` Receipt and reuse it.
   * Exact pins (e.g., `@3.25.1`) or incompatible host versions fall through to the sandbox.
3. **Sandboxed Build / Install:** Resolve via `recipe` (using Exotic's native build system) or configured sandboxed providers (e.g., `xrepo`, `vcpkg`, `conda`) into Exotic's isolated store.

---

## Spec & Version Grammar

All CLI arguments, recipe prerequisites, lockfiles, and Perl API calls compile into a single `Exotic::Spec` structure.

### Canonical Syntax
```text
spec         := [ provider "::" ] name [ "@" version_expr ] [ "[" option_list "]" ]
provider     := [A-Za-z_][A-Za-z0-9_-]*
name         := [A-Za-z0-9_@][A-Za-z0-9._+:/-]*   # no whitespace, "[", "]", or ","
option_list  := option ( "," option )*
option       := "+" ident | "-" ident | ident "=" ( bare_val | quoted_val )
```

#### Quick Examples
* `7zip`
* `xrepo::libsdl3`
* `xrepo::libsdl3@3.2.0`
* `libsdl3@>=3.0, <4.0[+wayland,-x11,cxxstd=20]`
* `curl@~8.10[ssl=openssl,zlib_dir="/opt/custom zlib"]`
* `vcpkg::zlib:x64-linux@1.3.1`
* `gtk+@^3.24[+x11]`

### Design Rules for Delimiters
* **`provider::` first:** Splits at the first `::` so downstream identifiers (`vcpkg::zlib:x64-linux`, `clib::clibs/bytes`, `conan::openssl/3.2.0`) remain intact in `name`.
* **`@version` before `[options]`:** Prevents `@` inside option values (e.g., `curl[ssl=openssl@3.2]`) from colliding with the package's own version delimiter.
* **Bracketed `[options]`:** Prevents `+` and `-` in package names (`g++`, `gtk+`, `c-ares`) from colliding with feature flags (`+wayland`, `-x11`).

### Version Expressions (`version_expr`)
* **Exact:** `1.2.3`, `=1.2.3`
* **Inequality / Exclusion:** `>`, `>=`, `<`, `<=`, `!=`
* **Ranges:** `^1.2.3` (major-compatible, or minor-compatible for `0.x`), `~1.2.3` (patch-compatible), `1.2.*` / `1.2.x`
* **Special:** `*`, `latest`, `#<git_ref>` (tag/branch/SHA)
* **Combinators:** `,` (logical **AND**, e.g., `>=3.0, <4.0`) and `||` (logical **OR**, e.g., `^1.1 || ^3.0`)
* **Version normalization:** Tolerates non-semver C/C++ strings (`1.1.1w`, `2024.09.1`, `3.2.0-rc1`) and strips OS packaging epochs/revisions (`1:`, `+dfsg`, `-1ubuntu2`) during host comparisons while retaining raw strings for display.

Designed to cover SemVer *and* messy C/C++ version schemes (`1.1.1w`, `2024.09.1`, `3.2.0-rc1`, `1.2.13+dfsg`):

| Form | Meaning | Example |
| :--- | :--- | :--- |
| `1.2.3` or `=1.2.3` | Exact match | `zlib@1.3.1` |
| `!=1.2.4` | Exclude version | `openssl@!=3.0.7` |
| `>`, `>=`, `<`, `<=` | Inequality bounds | `cmake@>=3.25` |
| `^1.2.3` | Compatible release (`>=1.2.3, <2.0.0`, or `<0.3.0` for `0.2.x`) | `libsdl3@^3.2` |
| `~1.2.3` | Patch-level (`>=1.2.3, <1.3.0`) | `curl@~8.10.0` |
| `1.2.*` / `1.2.x` | Wildcard range (`>=1.2.0, <1.3.0`) | `libpng@1.6.x` |
| `*` or `latest` | Any version / newest | `ninja@latest` |
| `#<ref>` | Git tag, branch, or commit SHA (for VCS recipes) | `libsdl3@#main` |
| `expr1, expr2` | Logical **AND** (spaces around `,` optional) | `libsdl3@>=3.0, <4.0` |
| `expr1 \|\| expr2` | Logical **OR** | `openssl@^1.1 \|\| ^3.0` |

*(For system probing: `1.2.13+dfsg-1ubuntu2` from `apt` can strip distro epochs/revisions for range comparisons, while keeping the raw string for display.)*

### Option Tokens (`option_list`)

Comma-separated list of option tokens in a set of brackers (`[ ... ]`):

| Token Form | Normalized Meaning | Example |
| :--- | :--- | :--- |
| `+feat` | Enable boolean / 3-state option (`feat => 1`) | `+wayland`, `+shared` |
| `-feat` | Disable boolean / 3-state option (`feat => 0`) | `-x11`, `-tests` |
| `key=val` | Set string/enum/path/dep option (`key => val`) | `ssl=openssl`, `cxxstd=20` |
| `key="val"` / `key='val'` | Quoted value (when value contains spaces, `,`, or `]`) | `cflags="-O2 -DFOO=1"`, `ssl_dir="opt/my_ssl"` |


### CLI & Perl Ergonomics
Because `[...]` and `<` / `>` trigger globbing and redirection in shells like `zsh` and `bash`:
* **Quoted full spec:** 
  ```sh
   exotic install 'libsdl3@>=3.2[+wayland,-x11]'
   ```
* **CLI flag sugar:** 
  ```sh
  exotic install libsdl3 -v '>=3.2' --with wayland --without x11 --opt cxxstd=20` (or `-o +wayland -o -x11`)
  ``` 
* **Perl API overrides:** 
  ```perl
  Exotic->install('libsdl3@>=3.2', with => ['wayland'], without => ['x11'], opts => { cxxstd => 20 })
  ```

All three produce the exact same `Exotic::Spec` object.

---

## Recipe DSL: Options & Prerequisites

### Option Declarations
Recipes declare supported flags explicitly so typos fail fast and `exotic info` can document them:
* **`bool`:** Strict `true` / `false` (e.g., `shared`, `tests`, `lto`).
* **`tristate`:** `on` / `off` / `auto` for optional features:
  * `on` (`+feat`) -> promotes the optional prerequisite to **required**.
  * `off` (`-feat`) -> disables the feature explicitly even if the dependency exists on the host.
  * `auto` (default) -> probes whether the dependency is already satisfied (sandbox or host); enables if present, disables cleanly if absent.
* **`enum`:** Fixed set of mutually exclusive values (e.g., `ssl => [qw(openssl mbedtls none)]`).
* **`path`:** Explicit filesystem path to headers/libs/prefix for wiring preinstalled or custom-built software.

### Prerequisite Types
* **`requires $spec [, when => ...]`** - Linked/runtime library dependency (propagates `include_dirs`, `lib_dirs`, `libs`, `cflags`, `ldflags` transitively).
* **`requires_tool $spec [, when => ...]`** - Build-time-only executable/toolchain (`cmake`, `ninja`, `nasm`). Prepends `bin_dirs` to build `PATH`; does not leak link flags to downstream consumers.
* **`recommends $spec`** - Soft optional dependency; used/installed if supported on the platform, warns and continues if unavailable.
* **`conflicts $spec`** - Explicitly forbids incompatible dependencies or flag combinations.

### Dependency Graph Unification Rules
* **Build tools (`requires_tool`):** Run as isolated subprocesses; multiple versions or variants may coexist side-by-side within a single build graph.
* **Linked libraries (`requires`):** Cannot safely link two differing ABIs/versions of the same library into one binary. The solver must:
  1. Intersect compatible version constraints and merge compatible options.
  2. Fail loudly with a conflict diagnostic when constraints are irreconcilable (e.g., `+shared` vs `-shared`, or `<1.3` vs `>=1.3`).

---

## Repository & Sandbox Store Layout

### Remote Recipe Repository (`exotic-recipes`)
Recipes live in a dedicated GitHub repository decoupled from the CPAN release cycle:
* **Sharded layout:** `recipes/<shard>/<pkg>.pl` (e.g., `recipes/7/7zip.pl`, `recipes/l/libsdl3.pl`), where `<shard>` is lowercase `[a-z0-9]` (or `_` for non-alphanumeric prefixes, with optional `lib` shard if needed). Path traversal (`..`, `/`, `\`) is rejected.
* **Lookup & sync order:**
  1. Local overrides first: `$ENV{EXOTIC_RECIPES}`, `./recipes` (supports both sharded and flat `<pkg>.pl` for rapid recipe authoring).
  2. Local shallow Git cache: `$XDG_CACHE_HOME/exotic/repos/default` (`git clone --depth=1` on first use; updated via `exotic update` using `git pull --ff-only`).
  3. Optional fallback: Raw HTTPS fetch via core `HTTP::Tiny` (`verify_SSL => 1`) when `git` is unavailable.
* **Security note:** Because recipes are executable Perl, top-level recipe code must remain purely declarative (all side effects inside build/test hooks), all remote transfers require verified HTTPS, and users may pin commits or inspect diffs via `git`.

### Sandboxed Artifact Store
Installed builds are stored under `$XDG_DATA_HOME/exotic/store/` using a fixed-depth, human-tagged digest layout:

```text
store/
  .roots/
    <digest>.json       <-- explicitly pinned roots
  .work/                <-- disposable staging area
  zlib/
    1.3.1/
      linux-x86_64-shared-8f3a9c12/
        .exotic/
          receipt.json
        include/
        lib/
      linux-x86_64-static-19d04e7a/
        .exotic/
          receipt.json
        include/
        lib/
```

* **Concrete version dirs:** Builds always resolve to a concrete exact version (e.g., `1.3.1`), never a range directory.
* **Digest inputs (`SHA-256` over canonicalized JSON):**
  1. Package name, concrete version, and recipe file/source hash
  2. Target ABI (`os`, `arch`, linkage `shared`/`static`, libc/CRT, C++ stdlib ABI)
  3. All resolved options with defaults expanded and keys sorted
  4. Recursive Merkle digests of all linked dependencies (`requires`)
* **Excluded from digest:** Ephemeral build settings (`-j` concurrency, temporary `work/` paths, mirrors, timestamps).
* **Atomic installation:** Builds run in an ephemeral `work/<build_id>/` directory, stage into a temporary prefix (`DESTDIR`), pass verification/test hooks, and move atomically into `store/` with `.exotic/receipt.json`.

---

## Native Build System & Bootstrap Stack

* **Core-Perl runtime primitives:**
  * HTTP downloads: `HTTP::Tiny` (with fallback to OS tools like `curl`/`wget`/`fetch`/PowerShell if `IO::Socket::SSL` is absent on a bare host)
  * Checksums: `Digest::SHA` (SHA-256 required for remote archives)
  * Archives: `Archive::Tar`, `IO::Zlib`, `IO::Uncompress::Bunzip2`, `IO::Uncompress::Unzip` (preserving POSIX permissions, with external `unzip`/`7z` fallback when available)
  * Serialization & probing: `JSON::PP`, pure Perl `.pc` (`pkg-config`) file parser
* **Build Drivers (`Exotic::Build::*`):**
  * `archive` / `binary` (zero-compiler prebuilt installs)
  * `header_only`
  * `cmake`, `meson`, `autotools`, `cargo`, `zig`, `custom`
  * Drivers automatically inject sandboxed dependency paths (`PATH`, `CMAKE_PREFIX_PATH`, `PKG_CONFIG_PATH`, `CFLAGS`, `LDFLAGS`) and handle shared library `rpath` / install-name metadata.
* **Reproducible Lockfiles**
  `Exotic::Lockfile` brings:
  * Cross-target DAG planning via `Exotic::Resolver->plan` (no builds required)
  * Lockfile schema: `schema_version`, `requests`, `entries` (with `recipe_hash`), source URL/checksum, ABI, options, and exact Merkle digests)
  * Multi-target merging (`exotic lock --merge`)
  * Strict verification (`exotic install --locked`, dying on `recipe_hash` tampering)
