use v5.40;
use Test2::V0 -no_srand => true;
use experimental 'builtin';
use builtin    qw(is_bool);
use File::Spec ();
use File::Temp qw(tempdir);
#
use blib;
use Exotic::Recipe ();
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
#
done_testing;
