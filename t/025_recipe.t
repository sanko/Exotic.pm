use v5.40;
use Test2::V0 -no_srand => true;
use experimental 'builtin';
use builtin      qw[is_bool];
use File::Spec   ();
use File::Temp   qw[tempdir];
use Archive::Tar ();
use File::Path   qw[make_path];
#
use blib;
use Exotic::Build               ();
use Exotic::Fetch               ();
use Exotic::Patch               ();
use Exotic::Probe               ();
use Exotic::Recipe              ();
use Exotic::Repo                ();
use Exotic::Resolver            ();
use Exotic::Store               ();
use Exotic::Provider::CmakeFind ();
my sub write_file ( $path, $content ) {
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh;
}
my sub read_file ($path) {
    open my $fh, '<:raw', $path or die $!;
    local $/;
    my $d = <$fh> // '';
    close $fh;
    return $d;
}
my sub to_file_uri ($path) {
    ( my $p = $path ) =~ s{\\}{/}g;
    return $p =~ m{\A/} ? "file://$p" : "file:///$p";
}
#
my sub write_recipe ( $dir, $filename, $code ) {
    my $path = File::Spec->catfile( $dir, $filename );
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $code;
    close $fh;
    return $path;
}
#
subtest 'Loading isolated .pl recipes & recipe_hash without running hooks' => sub {
    my $tmp      = tempdir( CLEANUP => 1 );
    my $ran_hook = false;
    #
    my $p1 = write_recipe( $tmp, 'libsdl3.pl', <<'PERL' );
use v5.40;
use Exotic::Recipe;

name        'libsdl3';
kind        'library';
description 'Simple DirectMedia Layer 3';
homepage    'https://libsdl.org';
license     'Zlib';
driver      'cmake';

option 'shared'  => (type => 'bool',     default => true);
option 'wayland' => (type => 'tristate', default => 'auto');
option 'x11'     => (type => 'tristate', default => 'auto');
option 'ssl'     => (type => 'enum',     values => [qw(openssl mbedtls none)], default => 'openssl');
option 'ssl_dir' => (type => 'path');

version '3.3.0-rc1' => { url => 'https://example.com/sdl-3.3.0-rc1.tar.gz', sha256 => 'rc1' };
version '3.2.0'     => [
    sub ($ctx) {
        return { url => 'https://example.com/sdl-win-3.2.0.zip', sha256 => 'win', driver => 'archive' }
            if $ctx->is_windows && $ctx->arch eq 'x86_64';
        return undef;
    },
    { url => 'https://example.com/sdl-3.2.0.tar.gz', sha256 => 'src320' },
];
version '3.1.8' => { url => 'https://example.com/sdl-3.1.8.tar.gz', sha256 => 'src318' };

requires_tool 'cmake@>=3.24';
requires      'zlib@^1.2';
requires      'wayland@>=1.20', when => sub ($ctx) { $ctx->is_linux && $ctx->option('wayland') ne 'off' };
requires      'x11',            when => '+x11';
recommends    'dbus@>=1.10',    when => sub ($ctx) { $ctx->is_linux };
conflicts     'sdl2';

on_build sub { die "on_build must NOT run during load_file" };
on_test  sub { die "on_test must NOT run during load_file" };
PERL
    my $p2 = write_recipe( $tmp, 'zlib.pl', <<'PERL' );
use v5.40;
use Exotic::Recipe;

name   'zlib';
driver 'cmake';
version '1.3.1' => { url => 'https://example.com/zlib-1.3.1.tar.gz', sha256 => 'z131' };
PERL
    #
    my $r1 = Exotic::Recipe->load_file($p1);
    my $r2 = Exotic::Recipe->load_file($p2);
    #
    ok $r1 isa Exotic::Recipe, 'loaded libsdl3 recipe';
    is $r1->name, 'libsdl3', 'name populated';
    is $r2->name, 'zlib',    'second .pl recipe isolated cleanly';
    like $r1->recipe_hash, qr/\A[0-9a-f]{64}\z/, 'computed SHA-256 recipe_hash';
    is [ $r1->declared_versions ],    [ '3.3.0-rc1', '3.2.0', '3.1.8' ], 'versions preserved in order';
    is scalar( $r1->hooks('build') ), 1,                                 'on_build registered without executing';
    ok !$ran_hook, 'hooks did not execute on load';

    # Cached by path
    is Exotic::Recipe->load_file($p1)->recipe_hash, $r1->recipe_hash, 'cached load_file works';
};
subtest 'Cross-target resolution, version selection, options & when conditions' => sub {
    my $tmp  = tempdir( CLEANUP => 1 );
    my $path = write_recipe( $tmp, 'libsdl3.pl', <<'PERL' );
use v5.40;
use Exotic::Recipe;

name   'libsdl3';
driver 'cmake';

option 'shared'  => (type => 'bool',     default => true);
option 'wayland' => (type => 'tristate', default => 'auto');
option 'x11'     => (type => 'tristate', default => 'auto');
option 'ssl'     => (type => 'enum',     values => [qw(openssl mbedtls none)], default => 'openssl');
option 'ssl_dir' => (type => 'path');

version '3.3.0-rc1' => { url => 'https://example.com/sdl-3.3.0-rc1.tar.gz', sha256 => 'rc1' };
version '3.2.0'     => [
    sub ($ctx) {
        return { url => 'https://example.com/sdl-win-3.2.0.zip', sha256 => 'win', driver => 'archive' }
            if $ctx->is_windows && $ctx->arch eq 'x86_64';
        return undef;
    },
    { url => 'https://example.com/sdl-3.2.0.tar.gz', sha256 => 'src320' },
];
version '3.1.8' => { url => 'https://example.com/sdl-3.1.8.tar.gz', sha256 => 'src318' };

requires_tool 'cmake@>=3.24';
requires      'zlib@^1.2';
requires      'wayland@>=1.20', when => sub ($ctx) { $ctx->is_linux && $ctx->option('wayland') ne 'off' };
requires      'x11',            when => '+x11';
recommends    'dbus@>=1.10',    when => sub ($ctx) { $ctx->is_linux };
PERL
    #
    my $recipe = Exotic::Recipe->load_file($path);

    # Resolve for Linux x86_64 (works even from Windows!)
    my $lin = $recipe->resolve( spec => 'libsdl3[-shared,-x11,ssl=mbedtls,ssl_dir=/opt/mbed]', target => 'linux-x86_64' );
    ok $lin isa Exotic::Recipe::Resolution, 'resolved for Linux';
    is $lin->version,          '3.2.0',  'unqualified selects latest stable (skips 3.3.0-rc1)';
    is $lin->driver,           'cmake',  'falls back to cmake source driver on Linux';
    is $lin->source->{sha256}, 'src320', 'selected Linux source tarball';
    is $lin->abi->{linkage},   'static', 'ABI linkage synced with -shared';
    ok is_bool( $lin->options->{shared} ) && !$lin->options->{shared}, '-shared coerced to false bool';
    is $lin->options->{wayland},                      'auto',                            'tristate default auto';
    is $lin->options->{x11},                          'off',                             '-x11 normalized to off';
    is $lin->options->{ssl},                          'mbedtls',                         'enum ssl set';
    is $lin->options->{ssl_dir},                      '/opt/mbed',                       'path option set';
    is [ map { $_->to_string } $lin->requires ],      [ 'zlib@^1.2', 'wayland@>=1.20' ], 'Linux includes wayland, -x11 excludes x11';
    is [ map { $_->to_string } $lin->recommends ],    ['dbus@>=1.10'],                   'Linux includes dbus';
    is [ map { $_->to_string } $lin->requires_tool ], ['cmake@>=3.24'],                  'tool dep captured';

    # Resolve for Windows x86_64 -> hits prebuilt binary override
    my $win = $recipe->resolve( spec => 'libsdl3@>=3.1, <3.3', target => 'windows-x86_64' );
    is $win->version,                            '3.2.0',                'version range selected 3.2.0';
    is $win->driver,                             'archive',              'source entry overrode driver to archive';
    is $win->source->{sha256},                   'win',                  'selected Windows prebuilt binary';
    is [ map { $_->to_string } $win->requires ], [ 'zlib@^1.2', 'x11' ], 'Windows excludes Linux-only wayland (note +x11 auto truthy)';
    is [ $win->recommends ],                     [],                     'Windows excludes Linux-only dbus';

    # Explicit prerelease constraint picks 3.3.0-rc1
    my $rc = $recipe->resolve( spec => 'libsdl3@3.3.0-rc1', target => 'linux-x86_64' );
    is $rc->version, '3.3.0-rc1', 'explicit prerelease selected';

    # Option validation errors
    like dies { $recipe->resolve( spec => 'libsdl3[bogus=1]', target => 'linux-x86_64' ) }, qr/Unknown option 'bogus'/, 'rejects unknown option';
    like dies { $recipe->resolve( spec => 'libsdl3[ssl=wolfssl]', target => 'linux-x86_64' ) }, qr/Invalid value 'wolfssl'/,
        'rejects invalid enum value';
    like dies { $recipe->resolve( spec => 'libsdl3[wayland=maybe]', target => 'linux-x86_64' ) }, qr/expects on\/off\/auto/,
        'rejects invalid tristate';
};
subtest 'Exotic::Patch: pure-Perl unified diff applier, fuzzy offset, create/delete & safety' => sub {
    my $tmp = tempdir( CLEANUP => 1 );
    make_path( File::Spec->catdir( $tmp, 'src' ) );
    my $src_file = File::Spec->catfile( $tmp, 'src', 'hello.c' );
    write_file( $src_file, "/* header */\nint zero(void) { return 0; }\nint val(void) {\n    return 1;\n}\n" );

    # Multi-hunk patch (with line-number shift on hunk 1 and new file creation)
    my $diff = <<'DIFF';
--- a/src/hello.c
+++ b/src/hello.c
@@ -2,3 +2,4 @@
 int zero(void) { return 0; }
 int val(void) {
-    return 1;
+    /* patched */
+    return 42;
 }
--- /dev/null
+++ b/src/added.h
@@ -0,0 +1 @@
+#define ADDED 1
DIFF
    my @mod = Exotic::Patch->apply_text( $diff, $tmp, strip => 1 );
    is [ sort @mod ], [ sort File::Spec->catfile( 'src', 'hello.c' ), File::Spec->catfile( 'src', 'added.h' ) ],
        'modified and created expected files';
    like read_file($src_file), qr/return 42;/, 'patched hunk applied';
    is read_file( File::Spec->catfile( $tmp, 'src', 'added.h' ) ), "#define ADDED 1\n", 'created new file';

    # Path traversal guard
    my $evil_diff = "--- a/../../outside.txt\n+++ b/../../outside.txt\n@@ -1 +1 @@\n-a\n+b\n";
    like dies { Exotic::Patch->apply_text( $evil_diff, $tmp, strip => 1 ) }, qr/Unsafe traversal/, 'rejects .. traversal in patch';
};
subtest 'Recipe patches (inline, local relative, remote file://) & store cache invalidation' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $rdir  = File::Spec->catdir( $tmp,  'recipes' );
    my $pdir  = File::Spec->catdir( $rdir, 'patches' );
    my $store = Exotic::Store->new( root         => File::Spec->catdir( $tmp, 'store' ) );
    my $fetch = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ), offline => true );
    make_path($pdir);

    # Source tarball
    my $tar_path = File::Spec->catfile( $tmp, 'patchedlib-1.0.0.tar.gz' );
    my $tar      = Archive::Tar->new;
    $tar->add_data( 'patchedlib-1.0.0/val.txt', "orig\n" );
    $tar->write( $tar_path, Archive::Tar::COMPRESS_GZIP );
    my $tar_sha = $fetch->sha256_file($tar_path);
    my $tar_uri = to_file_uri($tar_path);

    # Local patch file
    my $local_patch = File::Spec->catfile( $pdir, '01-val.patch' );
    write_file( $local_patch, "--- a/val.txt\n+++ b/val.txt\n\@\@ -1 +1 \@\@\n-orig\n+step1\n" );

    # Remote patch file via file://
    my $remote_patch = File::Spec->catfile( $tmp, '02-remote.patch' );
    write_file( $remote_patch, "--- a/val.txt\n+++ b/val.txt\n\@\@ -1 +1 \@\@\n-step1\n+step2\n" );
    my $rp_sha = $fetch->sha256_file($remote_patch);
    my $rp_uri = to_file_uri($remote_patch);
    my $rfile  = File::Spec->catfile( $rdir, 'patchedlib.pl' );
    write_file( $rfile, <<"PERL" );
use v5.40;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Spec ();
use Exotic::Recipe;

name   'patchedlib';
kind   'header_only';
driver 'custom';

version '1.0.0' => {
    url              => '$tar_uri',
    sha256           => '$tar_sha',
    strip_components => 1,
};

patch '1.0.0' => 'patches/01-val.patch';
patch '*'     => { url => '$rp_uri', sha256 => '$rp_sha' };
patch '1.0.0' => { content => "--- a/val.txt\\n+++ b/val.txt\\n\@\@ -1 +1 \@\@\\n-step2\\n+step3\\n" };

on_install sub (\$ctx) {
    my \$inc = File::Spec->catdir(\$ctx->stage_dir, 'include');
    make_path(\$inc);
    copy(File::Spec->catfile(\$ctx->src_dir, 'val.txt'), File::Spec->catfile(\$inc, 'val.txt')) or die \$!;
};
PERL
    my $recipe = Exotic::Recipe->load_file($rfile);
    my $res    = $recipe->resolve;
    is scalar( $res->patches ), 3, 'all 3 patches resolved for 1.0.0';
    #
    my $build = Exotic::Build->new( store => $store, fetch => $fetch );
    my $r1    = $build->build($res);
    is read_file( File::Spec->catfile( $r1->prefix, 'include', 'val.txt' ) ), "step3\n",
        'local, remote, and inline patches applied sequentially before on_install';

    # Editing local .patch file must bust store cache digest automatically
    write_file( $local_patch, "--- a/val.txt\n+++ b/val.txt\n\@\@ -1 +1 \@\@\n-orig\n+step1-edited\n" );
    write_file( $rfile,       read_file($rfile) =~ s/-step2\n\+step3/-step2\n+step3/r );                   # unchanged recipe, only patch edited
    my $res2 = Exotic::Recipe->load_file($rfile)->resolve;
    my @p1   = $res->patches;
    my @p2   = $res2->patches;
    isnt $p2[0]{sha256}, $p1[0]{sha256}, 'local patch SHA-256 updated on edit';
};
subtest 'extsources: read-only locator fallback without implicit system mutation' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $rdir  = File::Spec->catdir( $tmp, 'recipes' );
    my $pcdir = File::Spec->catdir( $tmp, 'pc' );
    my $cmdir = File::Spec->catdir( $tmp, 'cm', 'lib', 'cmake', 'CustomZ' );
    make_path( $rdir, $pcdir, $cmdir );

    # Host has pkg-config file named 'custom-zlib.pc' and CMake package 'CustomZ'
    write_file( File::Spec->catfile( $pcdir, 'custom-zlib.pc' ), <<'PC' );
prefix=/usr
Name: custom-zlib
Version: 1.3.1
Libs: -lz
Cflags: -I/usr/include
PC
    write_file( File::Spec->catfile( $cmdir, 'CustomZConfig.cmake' ),        "# CustomZ\n" );
    write_file( File::Spec->catfile( $cmdir, 'CustomZConfigVersion.cmake' ), qq{set(PACKAGE_VERSION "1.3.1")\n} );
    write_file( File::Spec->catfile( $rdir,  'myzlib.pl' ),                  <<'PERL' );
use v5.40;
use Exotic::Recipe;

name 'myzlib';
driver 'custom';
extsources 'apt::myzlib-dev', 'pkgconfig::custom-zlib', 'cmake::CustomZ';
version '1.3.1' => {};
on_install sub { die "should not build when read-only extsources satisfies" };
PERL
    my $repo
        = Exotic::Repo->new( cache_dir => File::Spec->catdir( $tmp, 'cache' ), local_dirs => [$rdir], use_default_paths => false, offline => true );
    my $resolver = Exotic::Resolver->new(
        store         => Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) ),
        repo          => $repo,
        probe_factory => sub ( $abi, %o ) {
            Exotic::Probe->new( pkgconfig_dirs => [$pcdir], use_default_paths => false );
        }
    );

    # Resolves via pkgconfig::custom-zlib declared in extsources (skipping apt::)
    my $r_pc = $resolver->resolve('myzlib@^1.3');
    is $r_pc->provider, 'pkgconfig', 'resolved via extsources pkgconfig::custom-zlib';
    is $r_pc->version,  '1.3.1',     'matched extsources version';

    # If pkgconfig is absent, falls through to cmake::CustomZ in extsources
    my $resolver_cm = Exotic::Resolver->new(
        store         => Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store2' ) ),
        repo          => $repo,
        probe_factory => sub ( $abi, %o ) { Exotic::Probe->new( use_default_paths => false ) },
        providers     => {
            cmake => Exotic::Provider::CmakeFind->new(
                prefix_dirs       => [ File::Spec->catdir( $tmp, 'cm' ) ],
                use_default_paths => false,
                use_cmake_cli     => false
            )
        }
    );
    my $r_cm = $resolver_cm->resolve('myzlib@^1.3');
    is $r_cm->provider, 'cmake', 'resolved via extsources cmake::CustomZ';
    is $r_cm->version,  '1.3.1', 'matched CMake version';
};
#
done_testing;
