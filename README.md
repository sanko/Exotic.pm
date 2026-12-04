# NAME

Exotic - Cross-ecosystem native package resolver, sandboxed builder, and FFI/XS helper

# SYNOPSIS

```perl
# One-liner usage
perl -MExotic -e 'install "ninja"'
perl -MExotic -e 'say cflags("fmt[+header_only]")'

# Programmatic API (class methods)
use v5.40;
use Exotic ();

my $receipt = Exotic->ensure('libsdl3@^3.2[+shared,-x11]');
say $receipt->version;
say for $receipt->ffi_libs;

# FFI consumer (FFI::Platypus / Affix)
use Exotic qw(ffi_libs);
my $sdl_so = ffi_libs('libsdl3@^3.2');

# XS Makefile.PL consumer
use Exotic qw(xs_args);
use ExtUtils::MakeMaker;
WriteMakefile(
    NAME => 'My::XS::Wrapper',
    xs_args('zlib@^1.3'),
);

# Non-mutating metadata lookup (including cross-target from any host)
my $info = Exotic->info('libsdl3', target => 'linux-x86_64');
```

# DESCRIPTION

**Exotic** resolves native libraries, header-only packages, CLI build tools, and toolchains across local sandboxed
builds, host probes, and external package managers. It requires only Perl v5.40+ core modules out of the box—no
external package manager, C compiler, CMake, or `pkg-config` binary is required to initialize or run zero-tool
recipes.

Every successful resolution produces an [Exotic::Receipt](https://metacpan.org/pod/Exotic%3A%3AReceipt) describing the resolved package and its transitive
dependency closure (`include_dirs`, `lib_dirs`, `bin_dirs`, `cflags`, `ldflags` with `rpath`, `shared_libs`, and
`static_libs`).

# SPEC SYNTAX

Package requests follow a canonical grammar parsed by [Exotic::Spec](https://metacpan.org/pod/Exotic%3A%3ASpec):

```
[provider "::"] name ["@" version_expr] ["[" option_list "]"]
```

Examples:

```
7zip
recipe::ninja@1.12.1
dist::zlib
xrepo::libsdl3@^3.2
fmt[+header_only]
libsdl3@>=3.0, <4.0[+wayland,-x11,cxxstd=20]
vcpkg::zlib:x64-linux@1.3.1
```

- **Provider prefixes**
    - `recipe::` — Forces resolution from Exotic recipes into the sandbox store.
    - `dist::` — Resolves a recipe bundled inside the current distribution's `recipes/` directory (or `--dist-dir` / `EXOTIC_DIST_DIR`).
    - `pkgconfig::`, `system::` — Read-only host or sysroot probes (never install).
    - `xrepo::`, `vcpkg::` — Sandboxed third-party package managers.
    - `apt::`, `brew::` — System OS package managers (only invoked when explicitly requested).
- **Version expressions**

    Supports exact versions (`1.3.1`, `=1.3.1`), inequalities (`>=`, `<=`, `>`, `<`, `!=`), SemVer
    ranges (`^1.2.3`, `~1.2.3`, `1.6.x`), `latest` / `*`, Git refs (`#main`), comma-separated AND clauses, and `||`
    OR branches. See [Exotic::Version](https://metacpan.org/pod/Exotic%3A%3AVersion).

- **Options**

    Inside `[...]`: `+flag` enables a boolean/tristate option, `-flag` disables it, and `key=val` (or `key="quoted
    val"`) sets string, enum, or path options.

# RESOLUTION POLICY

For unqualified specs (no `provider::` prefix), Exotic follows a strict four-step pipeline:

- 1. **Sandbox store lookup**

    Checks Exotic's content-addressed store ([Exotic::Store](https://metacpan.org/pod/Exotic%3A%3AStore)) for an already-built slot matching the package, version
    constraint, target ABI, and options.

- 2. **Read-only host / sysroot probe**

    Searches existing host installs (or the configured `sysroot` when targeting a foreign OS/architecture) via pure-Perl
    `.pc` parsing and `PATH` binary version checks ([Exotic::Probe](https://metacpan.org/pod/Exotic%3A%3AProbe)). If no version was requested, or the existing
    install satisfies the version constraint, it is reused without modifying the host.

- 3. **Sandboxed recipe build**

    Loads the recipe via [Exotic::Repo](https://metacpan.org/pod/Exotic%3A%3ARepo), plans and unifies the dependency DAG (resolving `requires_tool` against the host
    ABI and `requires` against the target ABI), builds into an isolated staging directory via [Exotic::Build](https://metacpan.org/pod/Exotic%3A%3ABuild), and
    commits atomically to the store.

- 4. **Sandboxed fallback providers**

    If no recipe exists, queries configured non-mutating providers (such as `xrepo` or `vcpkg`). Host-mutating system
    managers like `apt` and `brew` are never invoked implicitly.

# EXPORTS

`use Exotic;` exports all functions below into the caller's namespace. You may pass an explicit import list (`use
Exotic qw(install cflags);`) or suppress exports completely (`use Exotic ();`).

Exported functions:

```
install  ensure  info  test  search  list  update  providers
cflags   libs    ffi_libs    xs_args lock  install_locked
```

All exported functions delegate directly to the corresponding `Exotic` class method.

# CLASS METHODS

## install

```perl
my $receipt = Exotic->install($spec, %opts);
```

Resolves and (if necessary) builds or installs `$spec`, returning an [Exotic::Receipt](https://metacpan.org/pod/Exotic%3A%3AReceipt) covering the package and its
transitive dependencies.

Common options in `%opts`:

- `target` — Target triple (e.g., `'linux-x86_64'`, `'windows-x86_64'`, `'darwin-arm64'`).
- `abi` — Explicit ABI hashref (as returned by `Exotic::Store->detect_abi`).
- `sysroot` — Sysroot directory for cross-target probing and builds.
- `dist_dir` — Explicit root directory for resolving `dist::` recipes.
- `version` — Version constraint override (merged with any `@version` in `$spec`).
- `with`, `without` — Arrayrefs of feature names to enable or disable.
- `opts` — Hashref of key/value option overrides.
- `force` — Boolean; rebuild even if already cached in the store.
- `skip_test` — Boolean; skip running recipe `on_test` hooks.

## ensure

```perl
my $receipt = Exotic->ensure($spec, %opts);
```

Semantic alias for `install`.

## info

```perl
my $info = Exotic->info($spec, %opts);
```

Performs a non-mutating metadata lookup for `$spec` (honoring `target`, `sysroot`, `dist_dir`, and option
overrides) without downloading or building anything. Returns a hashref describing the package, version, options,
prerequisites, and installed status (with `receipt` populated if already installed or probed).

## test

```perl
my $receipt = Exotic->test($spec, %opts);
```

Runs resolution with `skip_test => false` (defaulting `force => true`) to execute and verify recipe
`on_test` hooks.

## cflags

```perl
my $flags = Exotic->cflags($spec, %opts);
```

Ensures `$spec` is available and returns a compiler flag string (`-I... -D...`). Accepts formatting options `msvc`
(boolean).

## libs

```perl
my $flags = Exotic->libs($spec, %opts);
```

Ensures `$spec` is available and returns a linker flag string (`-L... -Wl,-rpath,... -l...`). Accepts formatting
options `msvc`, `static`, `rpath`, and `os`.

## ffi\_libs

```perl
my @paths = Exotic->ffi_libs($spec, %opts);
my $path  = Exotic->ffi_libs($spec, %opts);
```

Ensures `$spec` is available and returns shared library paths suitable for FFI loading. In list context returns all
shared libraries in the closure; in scalar context returns the primary shared library path.

## xs\_args

```perl
my %eumm_args = Exotic->xs_args($spec, %opts);
```

Ensures `$spec` is available and returns `(INC => ..., LIBS => [...])` suitable for passing directly to
["WriteMakefile" in ExtUtils::MakeMaker](https://metacpan.org/pod/ExtUtils%3A%3AMakeMaker#WriteMakefile).

## search

```perl
my @names = Exotic->search($pattern, %opts);
```

Searches available local and cached repository recipes by substring or `Regexp` without executing recipe files.

## list

```perl
my @receipts = Exotic->list(%filter);
```

Returns all [Exotic::Receipt](https://metacpan.org/pod/Exotic%3A%3AReceipt) objects installed in the local sandbox store, optionally filtered by `name`,
`version`, or `abi_key`.

## update

```perl
my @dirs = Exotic->update(%opts);
```

Clones or fast-forward pulls configured remote recipe Git repositories.

## providers

```perl
my @status = Exotic->providers;
```

Returns a list of hashrefs describing known providers (`id`, `available`, `system_mutating`, `supports_cross`).

## resolver / set\_resolver / reset\_resolver

```perl
my $resolver = Exotic->resolver;
Exotic->set_resolver($custom_resolver);
Exotic->reset_resolver;
```

Accesses or swaps the process-wide default [Exotic::Resolver](https://metacpan.org/pod/Exotic%3A%3AResolver) instance (useful for custom stores, isolated testing, or
custom repository configurations).

## lock

```perl
my $lock = Exotic->lock(\@specs, %opts);
```

Plans dependency DAGs without building and writes an [Exotic::Lockfile](https://metacpan.org/pod/Exotic%3A%3ALockfile). Accepts `file` (default `'exotic.lock'`),
`merge`, `no_write`, plus resolver options (`target`, `abi`, `sysroot`, `dist_dir`).

## install\_locked

```perl
my @root_receipts = Exotic->install_locked($file, %opts);
```

Reads `exotic.lock` (default `'exotic.lock'`) and installs all entries matching the target ABI, verifying
`recipe_hash` and resulting store digests when `strict => true` (the default).

## env\_for

```perl
my ($receipt, $merged_env, $delta_env) = Exotic->env_for(\@specs, %opts);
```

Ensures `@specs`, combines their receipts, and returns the combined [Exotic::Receipt](https://metacpan.org/pod/Exotic%3A%3AReceipt), full merged environment
hashref, and changed-keys-only delta hashref.

## providers

```perl
my @status = Exotic->providers(%opts);
```

Returns a list of hashrefs describing registered providers (`id`, `available`, `supported_on_os`, `supported_oses`,
`system_mutating`, `supports_cross`). By default filters to providers supporting the current host OS (or `os` /
`target` in `%opts`); pass `all => true` to include every provider.

# ENVIRONMENT

- `EXOTIC_STORE`

    Overrides the sandbox store root directory.

- `EXOTIC_CACHE`

    Overrides the cache root directory (downloads and synced Git recipe repos).

- `EXOTIC_RECIPES`

    `PATH`-separated list of local recipe override directories checked before remote repositories.

- `EXOTIC_DIST_DIR`

    Overrides the distribution root directory used for `dist::` recipe lookups.

- `EXOTIC_PROVIDERS`

    Comma-separated list of sandbox fallback providers (default: `recipe,xrepo,vcpkg`).

- `EXOTIC_REPO_URL`, `EXOTIC_REPO_BRANCH`, `EXOTIC_REPO_REV`, `EXOTIC_RAW_URL`

    Overrides the default remote recipe repository URL, branch, pinned commit/tag, or raw HTTPS base URL.

- `EXOTIC_OFFLINE`

    When truthy, disables remote network downloads and Git syncing.

- `EXOTIC_JOBS`

    Default parallel build job count (default: `4`).

# SEE ALSO

[Exotic::Spec](https://metacpan.org/pod/Exotic%3A%3ASpec), [Exotic::Version](https://metacpan.org/pod/Exotic%3A%3AVersion), [Exotic::Receipt](https://metacpan.org/pod/Exotic%3A%3AReceipt), [Exotic::Store](https://metacpan.org/pod/Exotic%3A%3AStore), [Exotic::Probe](https://metacpan.org/pod/Exotic%3A%3AProbe), [Exotic::Recipe](https://metacpan.org/pod/Exotic%3A%3ARecipe),
[Exotic::Repo](https://metacpan.org/pod/Exotic%3A%3ARepo), [Exotic::Fetch](https://metacpan.org/pod/Exotic%3A%3AFetch), [Exotic::Build](https://metacpan.org/pod/Exotic%3A%3ABuild), [Exotic::Resolver](https://metacpan.org/pod/Exotic%3A%3AResolver), [Exotic::CLI](https://metacpan.org/pod/Exotic%3A%3ACLI)

# LICENSE

This software is Copyright (c) 2026 by Sanko Robinson.

This is free software, licensed under:

```
The Artistic License 2.0 (GPL Compatible)
```

See the `LICENSE` file for full text.

# AUTHOR

Sanko Robinson - &lt;https://github.com/sanko>
