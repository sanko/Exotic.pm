# Exotic.pm

Before I repeat bad ideas from my first attempt, let me set out with a plan.

---

## Overview & Goals

**Exotic** is a cross-ecosystem package resolver, sandboxed build system, and artifact metadata engine written in modern Perl (`v5.40+`). It serves four primary consumers from a single unified resolution model:

1. **CLI:** `exotic install cmake`, `exotic info --cflags libsdl3`, `exotic info --json ninja`, `exotic install xrepo::libsdl3`, `exotic exec ninja -- --version`, `exotic env libsdl3`
2. **FFI** (`Affix`, `FFI::Platypus`, etc.): Direct resolution of shared library paths (`.so`, `.dylib`, `.dll`) and runtime library dependencies.
3. **XS** (`ExtUtils::MakeMaker`, `Module::Build`): Compiler flags, include paths, link flags (including `rpath`), static/shared archives, and build tools.
4. **One-liners & scripts:** `perl -MExotic -e 'install "ninja"'`

### Initial Goals
* **Zero-prerequisite bootstrap:** Out of the box, Exotic requires only Perl v5.40 core (with OS fallback if `IO::Socket::SSL` is absent). It does not assume `cmake`, `git`, `pkg-config`, or even a C compiler is installed. Recipes declare only the tools they actually need and Exotic can bootstrap missing build tools (`cmake`, `ninja`, `zig`) into its own sandbox.
* **Sandboxed by default:** Exotic never mutates the host OS implicitly. Unqualified package requests reuse compatible existing system installs or build/install into Exotic's isolated store. System-mutating package managers (`apt::`, `brew::`, `dnf::`, `pacman::`, `apk::`, `zypper::`) only mutate the host when explicitly requested.
* **Lazy resolution:** Rather than treating recipes as standalone auto-executing scripts, Exotic loads recipe definitions purely as metadata and resolves/builds targets on demand when requested (or when missing headers/libraries/binaries are required).
* **Cross-target aware:** Recipes, lockfiles, and sysroot probes can be evaluated for foreign OS/architecture targets (e.g., inspecting or locking `linux-arm64` from a Windows host) without leaking host binaries or libraries into cross-target lookups.

---

## The Core Primitive: Receipts

Every resolution (satisfied by Exotic's sandbox store, a fresh source/binary build, or a read-only probe of the host OS) produces a **Receipt** (`Exotic::Receipt`) representing the package and its transitive dependency closure.

### Receipt Schema (`.exotic/receipt.json`)
* **Identity & Provenance:**
  * `schema_version`, `name`, `version` (concrete resolved version), `kind` (`library`, `header_only`, `binary`, `toolchain`, `meta`)
  * `source` (`sandbox` | `system`), `provider` (`recipe`, `dist`, `xrepo`, `apt`, `pkgconfig`, `github`, etc.)
  * `abi_key`, `digest`, `recipe_hash`, `commit` (resolved Git SHA when built from VCS)
* **Filesystem Paths:**
  * `prefix`
  * `bin_dirs`, `include_dirs`, `lib_dirs`, `pkgconfig_dirs`, `cmake_prefix_dirs`
* **Compiler & Linker Metadata:**
  * `cflags`, `defines`, `ldflags` (including `rpath` entries for sandboxed POSIX shared libs)
  * `libs` (link names, e.g., `SDL3`), `shared_libs` (explicit paths for FFI), `static_libs` (explicit paths)
* **Build Configuration & Graph:**
  * `options` (full resolved key/value map with defaults expanded)
  * `dependencies` (list of resolved dependency digests/identifiers)
  * `env` (environment deltas such as `PATH`, `LD_LIBRARY_PATH`/`DYLD_LIBRARY_PATH`)

### Consumer Projections
* `exotic info --cflags <spec>` → `include_dirs` + `defines` + `cflags`
* `exotic info --libs <spec>` → `lib_dirs` + `ldflags` + `libs`
* `exotic info --ffi <spec>` → `shared_libs`
* `exotic info --bin <spec>` → `bin_dirs`
* `exotic info --json <spec>` → serialized `Receipt` / metadata
* **FFI (`Affix`)** → `shared_libs` + runtime `env`
* **XS** → `INC` / `LIBS` with `rpath` or static archive paths (`Exotic->xs_args(...)`)

---

## Package Kinds & Provider Ecosystems

Exotic separates **what an artifact is** (*kind*) from **where it comes from** (*provider*).

### Supported Package Kinds
* **Compiled libraries (static / shared):** Verified via headers + `.a`/`.lib`/`.dll.a` or `.so`/`.dylib`/`.dll` + ABI compatibility.
* **Header-only libraries:** Verified via headers and `include_dirs` (no compiled binary artifact).
* **CLI binaries / tools:** Verified via executable presence in `bin_dirs` / `PATH` and optional version probe.
* **Toolchains / SDKs / runtimes:** Exposes `bin_dirs` and environment variables (`CC`, `CXX`, sysroots, etc.).
* **Prebuilt binary archives:** Downloaded tarballs/zips verified by SHA-256 and staged without a compiler.
* **Discovery-only probes:** Virtual providers (`pkgconfig::`, `cmake::`, `alien::`, `system::`) that inspect the host/sysroot without installing.

### Provider Ecosystems

**Implemented:**
* **First-party:** `recipe` (Exotic's recipe repository & native build system), `dist` (recipes bundled inside the current distribution's `recipes/` or `share/recipes/`)
* **C/C++ & release managers (sandboxed):** `xrepo`, `vcpkg`, `conan`, `conda` (`micromamba`/`mamba`), `github` (direct GitHub Release asset scoring/install), `scoop` (Windows user-space)
* **System OS managers (explicit opt-in for host installs):** `apt`, `pacman` (Arch / MSYS2), `brew`, `dnf`/`yum`, `apk`, `zypper`
* **Read-only locators:** `pkgconfig`, `cmake` (`*Config.cmake` + `--find-package`), `alien` (`Alien::*` CPAN bridge), `system` (`PATH` / `.pc` / file probe)

**Planned / Extensible:**
* `cargo::` (as a provider alongside the `cargo` build driver), `nuget`, `pip`/`uv`, `go`, `npm`/`bun`, `winget`, `pkg` (FreeBSD), `nix`

`Exotic->providers` / `exotic providers` filters providers by the active target/host OS by default (pass `--all` / `all => true` to inspect all registered providers).

---

## Resolution & Sandboxing Policy

### Explicit Provider (`provider::pkg...`, e.g., `apt::somelib`, `xrepo::libsdl3`, `dist::zlib`)
1. **`dist::`** resolves strictly from the extracted/active distribution's bundled `recipes/` (`--dist-dir`, `EXOTIC_DIST_DIR`, CWD, or caller ancestor) and never falls back externally.
2. **`pkgconfig::`, `cmake::`, `alien::`, `system::`** perform read-only discovery (never install/mutate).
3. **`xrepo::`, `vcpkg::`, `conda::`, `conan::`, `scoop::`, `github::`, `apt::`, `brew::`, `pacman::`, `dnf::`, `apk::`, `zypper::`** route directly to that provider.
4. System-mutating installs (`apt::`, `brew::`, `dnf::`, `pacman::`, `apk::`, `zypper::`) are permitted **only** when explicitly named and targeting the host OS.
5. Version constraints are verified before or during installation; if the named provider cannot satisfy the requested version, fail explicitly rather than silently installing an incompatible version.

### Unqualified Spec (`pkg...`, e.g., `libsdl3`, `cmake@>=3.25`)
1. **Check Sandbox Store:** Look up matching concrete versions + `abi_key`/options in Exotic's local store. Return immediately on hit.
2. **Read-Only Host / Sysroot Probe:** Inspect the host OS (or configured `sysroot` when cross-targeting) without mutating it (pure-Perl `.pc` parsing, `PATH` binary version checks, standard library/header dirs):
   * If *no version* is specified, or the host version *satisfies* the constraint (e.g., `>=3.25` matched by `3.30`), synthesize a `system` Receipt and reuse it.
   * Exact pins (e.g., `@3.25.1`) or incompatible host versions fall through to the sandbox.
3. **Sandboxed Build / Install:** Resolve via `recipe` (using Exotic's native build system) or configured non-mutating sandboxed providers (e.g., `xrepo`, `vcpkg`) into Exotic's isolated store.

---

## Spec & Version Grammar

All CLI arguments, recipe prerequisites, lockfiles, and Perl API calls compile into a single `Exotic::Spec` structure.

### Canonical Syntax

```text
Spec         ::= [ Provider "::" ] PackageName [ "/" ComponentList ] [ "@" VersionExpr ] [ "[" OptionList "]" ]
Provider     ::= [A-Za-z_][A-Za-z0-9_-]*
PackageName  ::= [A-Za-z0-9_@][A-Za-z0-9._+:/-]*
ComponentList::= ComponentName ( ( "," | "+" ) ComponentName )*
ComponentName::= [A-Za-z0-9._+-]+
VersionExpr  ::= VersionTerm ( ( "," | "||" ) VersionTerm )*
VersionTerm  ::= [ Comparator ] VersionStr | "#" GitRef | "*" | "latest"
Comparator   ::= "=" | "!=" | ">=" | "<=" | ">" | "<" | "^" | "~"
OptionList   ::= OptionItem ( "," OptionItem )*
OptionItem   ::= "+" OptionKey | "-" OptionKey | OptionKey "=" ( BareValue | QuotedValue )
```

#### Quick Examples

* `7zip`
* `dist::zlib`
* `github::BurntSushi/ripgrep@^14.0`
* `xrepo::libsdl3@3.2.0`
* `libsdl3@>=3.0, <4.0[+wayland,-x11,cxxstd=20]`
* `curl@~8.10[ssl=openssl,zlib_dir="/opt/custom zlib"]`
* `vcpkg::zlib:x64-linux@1.3.1`
* `gtk+@^3.24[+x11]`

### Design Rules for Delimiters
* **`provider::` first:** Splits at the first `::` so downstream identifiers (`vcpkg::zlib:x64-linux`, `github::owner/repo`, `alien::Foo::Bar`) remain intact in `name`.
* **`@version` before `[options]`:** Prevents `@` inside option values (e.g., `curl[ssl=openssl@3.2]`) from colliding with the package's own version delimiter.
* **Bracketed `[options]`:** Prevents `+` and `-` in package names (`g++`, `gtk+`, `c-ares`) from colliding with feature flags (`+wayland`, `-x11`).

### Version Expressions (`version_expr`)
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

*(For system probing: `1.2.13+dfsg-1ubuntu2` from `apt` strips distro epochs/revisions for range comparisons while keeping the raw string for display.)*

### Option Tokens (`option_list`)
Comma-separated list of option tokens inside brackets (`[ ... ]`):

| Token Form | Normalized Meaning | Example |
| :--- | :--- | :--- |
| `+feat` | Enable boolean / 3-state option (`feat => true`) | `+wayland`, `+shared` |
| `-feat` | Disable boolean / 3-state option (`feat => false`) | `-x11`, `-tests` |
| `key=val` | Set string/enum/path/dep option (`key => val`) | `ssl=openssl`, `cxxstd=20` |
| `key="val"` / `key='val'` | Quoted value (when value contains spaces, `,`, or `]`) | `cflags="-O2 -DFOO=1"`, `ssl_dir="/opt/my_ssl"` |

### CLI & Perl Ergonomics
Because `[...]` and `<` / `>` trigger globbing and redirection in shells like `zsh` and `bash`:
* **Quoted full spec:**
  ```sh
  exotic install 'libsdl3@>=3.2[+wayland,-x11]'
  ```
* **CLI flag sugar:**
  ```sh
  exotic install libsdl3 -v '>=3.2' --with wayland --without x11 --opt cxxstd=20
  # or:
  exotic install libsdl3 -o +wayland -o -x11 -o cxxstd=20
  ```
* **Perl API overrides:**
  ```perl
  Exotic->install('libsdl3@>=3.2', with => ['wayland'], without => ['x11'], opts => { cxxstd => 20 });
  ```

All three produce the exact same `Exotic::Spec` object.

---

## Recipe DSL: Options & Prerequisites

### Option Declarations
Recipes declare supported flags explicitly so typos fail fast and `exotic info` can document them:
* **`bool`:** Strict `true` / `false` (e.g., `shared`, `tests`, `lto`).
* **`tristate`:** `on` / `off` / `auto` for optional features:
  * `on` (`+feat`) → promotes the optional prerequisite to **required**.
  * `off` (`-feat`) → disables the feature explicitly even if the dependency exists on the host.
  * `auto` (default) → probes whether the dependency is already satisfied (sandbox or host); enables if present, disables cleanly if absent.
* **`enum`:** Fixed set of mutually exclusive values (e.g., `ssl => [qw(openssl mbedtls none)]`).
* **`path`:** Explicit filesystem path to headers/libs/prefix for wiring preinstalled or custom-built software.
* **`string`:** Freeform configuration values (e.g., `cxxstd`, `build_type`).

### Source Declarations & GitHub Sugar
* `version $ver => \%src | \&coderef | \@candidates` — supports static source descriptors, target-aware callbacks (`sub ($ctx) { ... }`), or fallback chains (e.g., prebuilt binary first, source tarball fallback).
* `github 'owner/repo'` + `github_release` / `github_archive` (or `release => ...` / `tag => ...` keys) expand GitHub release/tag archive URLs and default `homepage` and `git_url`.
* `git_url` / `git+https://` / `#ref` clone shallow Git sources (including recursive submodules and commit SHA fallback) via `Exotic::Fetch`.

### Prerequisite Types
* **`requires $spec [, when => ...]`** — Linked/runtime library dependency (resolved for **target ABI**; propagates `include_dirs`, `lib_dirs`, `libs`, `cflags`, `ldflags` transitively).
* **`requires_tool $spec [, when => ...]`** — Build-time-only executable/toolchain (`cmake`, `ninja`, `nasm`; resolved for **host ABI**). Prepends `bin_dirs` to build `PATH`; does not leak link flags to downstream consumers.
* **`recommends $spec`** — Soft optional dependency; used/installed if supported on the platform, warns and continues if unavailable.
* **`conflicts $spec`** — Explicitly forbids incompatible dependencies or flag combinations.

### Dependency Graph Unification Rules
* **Build tools (`requires_tool`):** Run as isolated subprocesses on the host; multiple versions or variants may coexist side-by-side within a single build graph.
* **Linked libraries (`requires`):** Cannot safely link two differing ABIs/versions of the same library into one binary. The solver:
  1. Intersects compatible version constraints and merges compatible options.
  2. Fails loudly with a conflict diagnostic when constraints are irreconcilable (e.g., `+shared` vs `-shared`, or `<1.3` vs `>=1.3`).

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

### Sandboxed Artifact Store & Garbage Collection
Installed builds are stored under `$XDG_DATA_HOME/exotic/store/` (or `%LOCALAPPDATA%\exotic\store` on Windows) using a fixed-depth, human-tagged digest layout:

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
* **Atomic installation:** Builds run in `.work/`, stage into an isolated staging dir, pass verification/`on_test` hooks, and move atomically into `store/` with `.exotic/receipt.json`.
* **Garbage Collection (`exotic gc` / `exotic remove`):**
  * Top-level user installs are registered in `.roots/` (transient `requires` and `requires_tool` builds remain unpinned).
  * `exotic gc` performs reachability mark-and-sweep from `.roots/` (plus optional `--keep-latest` or `--lock exotic.lock` roots), removing unreachable slots and `.work/`, with `--dry-run` byte accounting.

---

## Native Build System, Lockfiles & Bootstrap Stack

* **Core-Perl runtime primitives:**
  * HTTP downloads: `HTTP::Tiny` (with fallback to OS tools like `curl`/`wget`/`fetch`/PowerShell if `IO::Socket::SSL` is absent on a bare host)
  * Checksums: `Digest::SHA` (SHA-256 verification)
  * Archives: `Archive::Tar`, `IO::Zlib`, `IO::Uncompress::Bunzip2`, `IO::Uncompress::Unzip` (with external `tar`/`7z` fallback for `.tar.xz`/`.7z`)
  * Git sources: `Exotic::Fetch::checkout_git` (shallow clones, commit SHA fallback, recursive submodules)
  * Serialization & probing: `JSON::PP` (`core_bools`), pure-Perl `.pc` (`pkg-config`) and `*Config.cmake` parsers
* **Build Drivers (`Exotic::Build`):**
  * `archive` / `binary` (zero-compiler prebuilt installs)
  * `header_only`
  * `cmake`, `meson`, `autotools`, `make`, `cargo`, `zig`, `custom`
  * Drivers automatically inject sandboxed dependency paths (`PATH`, `CMAKE_PREFIX_PATH`, `PKG_CONFIG_PATH`), handle Windows CMake generator/MinGW `.dll.a` import libs, un-nest `DESTDIR` installs, and configure shared library `rpath` metadata.
* **Reproducible Lockfiles (`Exotic::Lockfile`):**
  * Cross-target DAG planning via `Exotic::Resolver->plan` (no builds required)
  * Lockfile schema: `schema_version`, `requests`, `entries` (with `recipe_hash`, source URL/checksum, ABI, coerced options, and exact Merkle digests)
  * Multi-target merging (`exotic lock --merge`)
  * Strict verification (`exotic install --locked`, failing on `recipe_hash` tampering unless `--no-strict`)
  * Lock-driven store pruning (`exotic gc --lock exotic.lock`)
