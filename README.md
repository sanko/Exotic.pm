# NAME

Exotic - Cross-platform package resolver, sandboxed builder, and native dependency engine

# SYNOPSIS

```perl
# In an FFI script (e.g. Affix or FFI::Platypus)
use Exotic qw(ffi_libs env_for);
use Affix;

my ($lib) = ffi_libs('libsdl3@^3.2');
affix $lib, 'SDL_Init', [UInt32] => Int;
affix $lib, 'SDL_Quit', [] => Void;

# In a CPAN distribution's Makefile.PL (XS with static or shared libraries)
use ExtUtils::MakeMaker;
use Exotic qw(xs_args);

WriteMakefile(
    NAME  => 'My::Audio::Binding',
    xs_args('dist::libvorbis[-shared]', static => 1),
);

# Environment management and tool execution
my ($receipt, $full_env, $delta_env) = Exotic->env_for(['cmake@>=3.16', 'ninja']);
system({ %$full_env }, 'cmake', '--version');
```

# DESCRIPTION

`Exotic` resolves native libraries, header-only packages, CLI build tools, and toolchains across local sandboxed
builds, host probes, and external package managers. It gives authors a zero-prerequisite toolchain to locate, build,
lock, and link against C, C++, Rust, Zig, Go, and assembly libraries. Every successful resolution produces an
[Exotic::Receipt](https://metacpan.org/pod/Exotic%3A%3AReceipt) describing the resolved package and its transitive dependency closure (`include_dirs`, `lib_dirs`,
`bin_dirs`, `cflags`, `ldflags` with `rpath`, `shared_libs`, and `static_libs`).

Out of the box, Exotic requires only standard Perl core. It does not assume `cmake`, `pkg-config`, `git`, or a host
C compiler is present until a build recipe explicitly demands it.

# Getting Started...

## FFI Integration (Affix / Platypus)

For FFI libraries, Exotic provides absolute filesystem paths to compiled shared libraries (`.so`, `.dylib`, `.dll`):

```perl
use v5.40;
use Exotic qw(ffi_libs env_for);
use Affix;

# Ensure library and dependencies are available
my ($dll) = ffi_libs('libpng@~1.6');

# Also extract runtime environment deltas if dependent DLLs need to be on PATH (Windows)
my ($receipt, $env, $delta) = env_for('libpng@~1.6');
local %ENV = %$env;

affix $dll, 'png_access_version_number', [] => UInt32;
say 'libpng version: ' . png_access_version_number();
```

## XS Integration with Static Libraries

Building XS extensions that link statically avoids runtime shared library path issues (`LD_LIBRARY_PATH`, missing DLLs
on Windows, or macOS SIP restrictions).

Exotic handles static linking across MSVC, MinGW, GCC, and Clang, and automatically appends any required operating
system system libraries (`syslinks`) and Apple `frameworks`:

```perl
use ExtUtils::MakeMaker;
use Exotic qw[cflags libs];

my $spec = 'libsdl3[-shared]'; # [-shared] enforces static build

WriteMakefile(
    NAME      => 'SDL3::Raw',
    INC       => cflags($spec),
    LIBS      => [ libs($spec, static => 1) ],
    OBJECT    => '$(O_FILES)'
);
```

On Windows, `libs(..., static =` 1)> automatically emits:

```
-lSDL3 -luser32 -lgdi32 -lwinmm -limm32 -lole32 -loleaut32 -lversion -luuid -ladvapi32 -lsetupapi -lshell32
```

On Linux:

```
-lSDL3 -lm -lpthread -ldl
```

On macOS:

```
-lSDL3 -liconv -framework Cocoa -framework Metal -framework IOKit
```

## Bundling Native Recipes in a CPAN Distribution

If your CPAN distribution depends on a native library that might not be installed on user machines, you can bundle an
Exotic recipe directly inside your distribution directory.

Create a directory named `recipes/` or `share/recipes/` in your distribution root:

```perl
my-dist/
├── Makefile.PL
├── lib/
│   └── My/Module.pm
├── recipes/
│   └── l/libvorbis.pl
└── t/
```

In your `Makefile.PL`, resolve your bundled recipe using the `dist::` provider namespace:

```perl
use ExtUtils::MakeMaker;
use Exotic qw(xs_args);

my %xs_opts = xs_args('dist::libvorbis[-shared]', static => 1);

WriteMakefile(
    NAME         => 'My::Module',
    VERSION_FROM => 'lib/My/Module.pm',
    %xs_opts
);
```

The `dist::` prefix ensures Exotic will **only** load recipes bundled inside your distribution's local directory tree,
preventing unexpected downloads from the public recipe registry. If the user already has a compatible version installed
on their OS (and the spec doesn't require an isolated sandbox), Exotic will probe and use the system copy without
compiling anything.

# METHODS

All functions can be called as class methods (`Exotic->cflags(...)`) or imported into your package.

## `install( $spec, %opts )`

Resolves, compiles (if necessary), and installs the given package specification into the sandboxed store.

```perl
my $receipt = Exotic->install('libsdl3@^3.2[+wayland]');
```

- `$spec` _(String | Exotic::Spec)_: Package specification (e.g. `'libpng@~1.6'`).
- `%opts`: Optional resolution parameters:
    - `target =` $triple>: Target triple (e.g. `'linux-x86_64-gnu-static'`).
    - `force =` $bool>: Force re-compilation even if cached in store.
    - `skip_test =` $bool>: Skip `on_test` smoke test suite.
    - `pin =` $bool>: Pin this build as a GC root (default: true).

Returns an [Exotic::Receipt](https://metacpan.org/pod/Exotic%3A%3AReceipt) object.

## `ensure( $spec, %opts )`

Alias for `install`. Ensures the specified package is available and returns its receipt.

## `info( $spec, %opts )`

```perl
my $info = Exotic->info($spec, %opts);
```

Inspects a package without building it, returning metadata such as available versions, description, homepage, options
schema, and dependency requirements.

## test

```perl
my $receipt = Exotic->test($spec, %opts);
```

Runs resolution with `skip_test => false` (defaulting `force => true`) to execute and verify recipe
`on_test` hooks.

## `cflags( $spec, %opts )`

Returns the compiler `include` and definition flags as a single string suitable for `INC` or `CFLAGS`:

```perl
my $inc = Exotic->cflags('libzstd');
# "-I/path/to/store/libzstd/.../include"
```

## `libs( $spec, %opts )`

Returns the linker directory and library flags as a single string suitable for `LIBS` or `LDFLAGS`:

```perl
my $link = Exotic->libs('libzstd', static => 1);
# "-L/path/to/store/libzstd/.../lib -lzstd"
```

Options:

- `static =` 1>: Emit static archives and preserve transitive system link libraries.
- `msvc =` 1>: Emit MSVC-style syntax (`/LIBPATH:... foo.lib`) instead of GCC (`-L... -lfoo`).

## `ffi_libs( $spec, %opts )`

In list context, returns all shared library files provided by the package. In scalar context, returns the primary
shared library path.

```perl
my @paths = Exotic->ffi_libs($spec, %opts);
my $path  = Exotic->ffi_libs($spec, %opts);
my $so    = scalar Exotic->ffi_libs('libsqlite3');
```

Ensures `$spec` is available and returns shared library paths suitable for FFI loading. In list context returns all
shared libraries in the closure; in scalar context returns the primary shared library path.

## `xs_args( $spec, %opts )`

Returns a key-value list suitable for passing directly into [ExtUtils::MakeMaker](https://metacpan.org/pod/ExtUtils%3A%3AMakeMaker)'s `WriteMakefile`:

```perl
WriteMakefile(
    NAME => 'My::XS',
    Exotic->xs_args('dist::libsqlite3', static => 1),
);
```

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

## `lock( $spec, %opts )`

Generates an `exotic.lock` lockfile for reproducible deployments.

```perl
my $lockfile = Exotic->lock(['libsdl3', 'zlib'], file => 'exotic.lock', merge => 1);
```

Plans dependency DAGs without building and writes an [Exotic::Lockfile](https://metacpan.org/pod/Exotic%3A%3ALockfile). Accepts `file` (default `'exotic.lock'`),
`merge`, `no_write`, plus resolver options (`target`, `abi`, `sysroot`, `dist_dir`).

## `install_locked( $file, %opts )`

```perl
my @root_receipts = Exotic->install_locked($file, %opts);
```

Reads `exotic.lock` (default `'exotic.lock'`) and installs all entries matching the target ABI with strict
cryptographic digest verification.

## `env_for( $specs, %opts )`

Calculates the complete merged environment required to run binaries or link against the given package(s).

```perl
my ($combined_receipt, $merged_env, $delta_env) = Exotic->env_for(['cmake', 'ninja']);
```

Returns a 3-element list:

- 1. Combined [Exotic::Receipt](https://metacpan.org/pod/Exotic%3A%3AReceipt) object representing all dependencies.
- 2. Hashref of the complete updated environment (`%ENV` merged with paths).
- 3. Hashref containing only the changed keys (useful for shell exporting).

## providers

```perl
my @status = Exotic->providers(%opts);
```

Returns a list of hashrefs describing registered providers (`id`, `available`, `supported_on_os`, `supported_oses`,
`system_mutating`, `supports_cross`). By default filters to providers supporting the current host OS (or `os` /
`target` in `%opts`); pass `all => true` to include every provider.

# ENVIRONMENT VARIABLES

Exotic's sane defaults can be overridden by setting these environment vars:

- `EXOTIC_STORE`

    Overrides the sandbox store root directory.

    The defaults are `~/.local/share/exotic/store` on Unix and `%LOCALAPPDATA%\exotic\store` on Windows.

- `EXOTIC_CACHE`

    Overrides the cache root directory (downloads and synced Git recipe repos).

    The default is `~/.cache/exotic`).

- `EXOTIC_RECIPES`

    `PATH`-separated (semicolon- or colon-separated) list of local recipe lookup directories checked before remote
    repositories.

    You'd set this if you've customized a recipe and haven't contributed it to the original dev yet.

- `EXOTIC_DIST_DIR`

    Overrides the distribution root directory used for `dist::` recipe lookups.

- `EXOTIC_PROVIDERS`

    Comma-separated list of sandbox fallback providers (default: `recipe,xrepo,vcpkg`).

- `EXOTIC_REPO_URL`, `EXOTIC_REPO_BRANCH`, `EXOTIC_REPO_REV`, `EXOTIC_RAW_URL`

    Overrides the default remote recipe repository URL, branch, pinned commit/tag, or raw HTTPS base URL.

- `EXOTIC_OFFLINE`

    Set to `1` to forbid any network access. Remote network downloads and even git syncing will all fail.

- `EXOTIC_JOBS`

    Number of parallel compilation jobs passed to make, ninja, and cmake (default: `4`).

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
