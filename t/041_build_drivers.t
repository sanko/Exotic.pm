use v5.40;
use Test2::V0;
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempdir);
#
use blib;
use Exotic::Build  ();
use Exotic::Fetch  ();
use Exotic::Recipe ();
use Exotic::Store  ();
#
my $HOST = Exotic::Store->detect_abi;
my ( $CROSS_TARGET, $EXP_GNU, $EXP_ZIG, $EXP_RUST )
    = ( $HOST->{os} eq 'linux' && $HOST->{arch} eq 'arm64' ) ?
    ( 'linux-x86_64', 'x86_64-linux-gnu', 'x86_64-linux-gnu', 'x86_64-unknown-linux-gnu' ) :
    ( 'linux-arm64', 'aarch64-linux-gnu', 'aarch64-linux-gnu', 'aarch64-unknown-linux-gnu' );
#
my sub write_file ( $path, $content ) {
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh;
}
my sub destdir_path ( $stage_dir, $prefix, @subdirs ) {
    my $rel = $prefix;
    $rel =~ s{\A[A-Za-z]:}{} if $^O eq 'MSWin32';
    $rel =~ s{\A[\\/]+}{};
    return File::Spec->catdir( $stage_dir, $rel, @subdirs );
}
subtest 'autotools build driver: configure flags, host triple, and DESTDIR unnesting' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root         => File::Spec->catdir( $tmp, 'store' ) );
    my $fetch = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ), offline => true );
    #
    my $rpath = File::Spec->catfile( $tmp, 'autolib.pl' );
    write_file( $rpath, <<'PERL' );
use v5.40; use Exotic::Recipe;
name   'autolib';
kind   'library';
driver 'autotools';
option 'shared' => (type => 'bool', default => true);
version '1.0.0' => {
    configure_args => ['--enable-fast-math'],
};
PERL
    #
    my @commands;
    my $runner = sub ( $cmd, $ctx, %opts ) {
        push @commands, { cmd => [ $cmd->@* ], dir => $opts{dir} };

        # Simulate autotools installing into DESTDIR/prefix
        if ( $cmd->[1] && $cmd->[1] eq 'install' ) {
            my $nested_inc = destdir_path( $ctx->stage_dir, $ctx->prefix, 'include' );
            my $nested_lib = destdir_path( $ctx->stage_dir, $ctx->prefix, 'lib' );
            make_path( $nested_inc, $nested_lib );
            write_file( File::Spec->catfile( $nested_inc, 'autolib.h' ),    "#define AUTOLIB 1\n" );
            write_file( File::Spec->catfile( $nested_lib, 'libautolib.a' ), "stub" );
        }
        return true;
    };
    #
    my $recipe  = Exotic::Recipe->load_file($rpath);
    my $res     = $recipe->resolve( spec => 'autolib[-shared]', target => $CROSS_TARGET );
    my $build   = Exotic::Build->new( store => $store, fetch => $fetch, cmd_runner => $runner, jobs => 6 );
    my $receipt = $build->build($res);
    #
    is scalar(@commands), 3, 'autotools ran configure, make, and make install';
    my ( $cfg, $bld, $inst ) = @commands;
    #
    like join( ' ', $cfg->{cmd}->@* ), qr/--disable-shared --enable-static/, '-shared mapped to autotools flags';
    like join( ' ', $cfg->{cmd}->@* ), qr/--host=\Q$EXP_GNU\E/,              'cross target mapped to GNU host triple';
    like join( ' ', $cfg->{cmd}->@* ), qr/--enable-fast-math/,               'recipe configure_args forwarded';
    #
    like join( ' ', $bld->{cmd}->@* ),  qr/-j6/,      'jobs passed to make';
    like join( ' ', $inst->{cmd}->@* ), qr/DESTDIR=/, 'make install passed DESTDIR';
    #
    is [ $receipt->libs ], ['autolib'], 'receipt inferred autolib library';
    ok -f File::Spec->catfile( $receipt->prefix, 'include', 'autolib.h' ), 'header staged into final store slot';
};
subtest 'make driver: make_args, install_args, and custom targets' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root         => File::Spec->catdir( $tmp, 'store' ) );
    my $fetch = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ), offline => true );
    #
    my $rpath = File::Spec->catfile( $tmp, 'simplemake.pl' );
    write_file( $rpath, <<'PERL' );
use v5.40; use Exotic::Recipe;
name   'simplemake';
kind   'library';
driver 'make';
version '0.8.0' => {
    make_args    => ['CC=clang', 'MYFLAG=1'],
    install_args => ['install-shared'],
};
PERL
    #
    my @commands;
    my $runner = sub ( $cmd, $ctx, %opts ) {
        push @commands, { cmd => [ $cmd->@* ], dir => $opts{dir} };
        if ( grep { $_ eq 'install-shared' } $cmd->@* ) {
            my $lib = File::Spec->catdir( $ctx->stage_dir, 'lib' );
            make_path($lib);
            write_file( File::Spec->catfile( $lib, 'libsimplemake.so' ), "stub" );
        }
        return true;
    };
    my $res     = Exotic::Recipe->load_file($rpath)->resolve( target => 'linux-x86_64' );
    my $build   = Exotic::Build->new( store => $store, fetch => $fetch, cmd_runner => $runner, jobs => 2 );
    my $receipt = $build->build($res);
    #
    is scalar(@commands), 2, 'make ran build and install';
    my ( $bld, $inst ) = @commands;
    #
    like join( ' ', $bld->{cmd}->@* ),  qr/CC=clang MYFLAG=1/,      'custom make_args passed';
    like join( ' ', $inst->{cmd}->@* ), qr/install install-shared/, 'custom install target passed';
    is [ $receipt->libs ], ['simplemake'], 'scanned staged library';
};
subtest 'meson driver: setup, cross-file generation, compile, and install' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root         => File::Spec->catdir( $tmp, 'store' ) );
    my $fetch = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ), offline => true );
    #
    my $rpath = File::Spec->catfile( $tmp, 'mesonlib.pl' );
    write_file( $rpath, <<'PERL' );
use v5.40; use Exotic::Recipe;
name   'mesonlib';
kind   'library';
driver 'meson';
option 'shared' => (type => 'bool', default => true);
version '2.5.0' => {
    meson_args => ['-Dtests=false'],
};
PERL
    #
    my @commands;
    my $runner = sub ( $cmd, $ctx, %opts ) {
        push @commands, { cmd => [ $cmd->@* ] };
        if ( $cmd->[1] && $cmd->[1] eq 'install' ) {
            my $nested_lib = destdir_path( $ctx->stage_dir, $ctx->prefix, 'lib' );
            make_path($nested_lib);
            write_file( File::Spec->catfile( $nested_lib, 'libmesonlib.so' ), "stub" );
        }
        return true;
    };
    #
    my $res     = Exotic::Recipe->load_file($rpath)->resolve( spec => 'mesonlib[+shared]', target => $CROSS_TARGET );
    my $build   = Exotic::Build->new( store => $store, fetch => $fetch, cmd_runner => $runner, jobs => 4 );
    my $receipt = $build->build($res);
    #
    is scalar(@commands), 3, 'meson ran setup, compile, install';
    my ( $setup, $compile, $inst ) = @commands;
    #
    like join( ' ', $setup->{cmd}->@* ), qr/--default-library=shared/,    'linkage flag passed';
    like join( ' ', $setup->{cmd}->@* ), qr/--cross-file=.*exotic-cross/, 'auto-generated cross-file for cross target';
    like join( ' ', $setup->{cmd}->@* ), qr/-Dtests=false/,               'recipe meson_args passed';
    #
    like join( ' ', $compile->{cmd}->@* ), qr/compile.*-j 4/,      'jobs passed to compile';
    like join( ' ', $inst->{cmd}->@* ),    qr/install.*--destdir/, '--destdir passed to install';
    #
    is [ $receipt->libs ], ['mesonlib'], 'unnested and discovered mesonlib';
};
subtest 'zig driver: zig build, -Dtarget, -Doptimize' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root         => File::Spec->catdir( $tmp, 'store' ) );
    my $fetch = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ), offline => true );
    #
    my $rpath = File::Spec->catfile( $tmp, 'ziglib.pl' );
    write_file( $rpath, <<'PERL' );
use v5.40; use Exotic::Recipe;
name   'ziglib';
kind   'library';
driver 'zig';
version '0.2.0' => {
    zig_args => ['-Dcustom_feature=true'],
};
PERL
    #
    my @commands;
    my $runner = sub ( $cmd, $ctx, %opts ) {
        push @commands, { cmd => [ $cmd->@* ], dir => $opts{dir} };
        my $lib = File::Spec->catdir( $ctx->stage_dir, 'lib' );
        make_path($lib);
        write_file( File::Spec->catfile( $lib, 'libziglib.a' ), "stub" );
        return true;
    };
    #
    my $res     = Exotic::Recipe->load_file($rpath)->resolve( target => $CROSS_TARGET );
    my $build   = Exotic::Build->new( store => $store, fetch => $fetch, cmd_runner => $runner );
    my $receipt = $build->build($res);
    #
    is scalar(@commands), 1, 'zig build ran once';
    my $cmd_str = join( ' ', $commands[0]{cmd}->@* );
    #
    like $cmd_str, qr/build --prefix/,         'zig build --prefix used';
    like $cmd_str, qr/-Doptimize=ReleaseFast/, 'default optimize mode passed';
    like $cmd_str, qr/-Dtarget=\Q$EXP_ZIG\E/,  'target mapped to zig target triple';
    like $cmd_str, qr/-Dcustom_feature=true/,  'custom zig_args forwarded';
    is [ $receipt->libs ], ['ziglib'], 'discovered static ziglib';
};
subtest 'cargo driver: binary CLI vs C-ABI library crate' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root         => File::Spec->catdir( $tmp, 'store' ) );
    my $fetch = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ), offline => true );

    # Binary tool
    my $r_bin = File::Spec->catfile( $tmp, 'ripgrep.pl' );
    write_file( $r_bin, <<'PERL' );
use v5.40; use Exotic::Recipe;
name   'ripgrep';
kind   'binary';
driver 'cargo';
version '14.1.0' => { cargo_args => ['--features', 'pcre2'] };
PERL
    #
    my @commands;
    my $runner = sub ( $cmd, $ctx, %opts ) {
        push @commands, { cmd => [ $cmd->@* ] };
        if ( $cmd->[1] eq 'install' ) {
            my $bin = File::Spec->catdir( $ctx->stage_dir, 'bin' );
            make_path($bin);
            write_file( File::Spec->catfile( $bin, 'rg' ), "#!/bin/sh\n" );
        }
        elsif ( $cmd->[1] eq 'cinstall' ) {
            my $nested = destdir_path( $ctx->stage_dir, $ctx->prefix, 'lib' );
            make_path($nested);
            write_file( File::Spec->catfile( $nested, 'libresvg.so' ), "stub" );
        }
        return true;
    };
    #
    my $res_bin = Exotic::Recipe->load_file($r_bin)->resolve( target => $CROSS_TARGET );
    my $build   = Exotic::Build->new( store => $store, fetch => $fetch, cmd_runner => $runner );
    my $rec_bin = $build->build($res_bin);
    #
    is scalar(@commands), 1, 'cargo install ran';
    my $bin_str = join( ' ', $commands[0]{cmd}->@* );
    like $bin_str, qr/install --path .* --root/, 'cargo install --path --root used';
    like $bin_str, qr/--target \Q$EXP_RUST\E/,   'cross target mapped to Rust triple';
    like $bin_str, qr/--features pcre2/,         'cargo_args passed';
    ok -f File::Spec->catfile( $rec_bin->prefix, 'bin', 'rg' ), 'binary discovered and staged';

    # C-ABI library with cargo-c
    @commands = ();
    my $r_lib = File::Spec->catfile( $tmp, 'resvg.pl' );
    write_file( $r_lib, <<'PERL' );
use v5.40; use Exotic::Recipe;
name   'resvg';
kind   'library';
driver 'cargo';
version '0.40.0' => { cargo_c => 1 };
PERL
    #
    my $res_lib = Exotic::Recipe->load_file($r_lib)->resolve( target => 'linux-x86_64' );
    my $rec_lib = $build->build($res_lib);
    #
    is scalar(@commands), 1, 'cargo cinstall ran';
    like join( ' ', $commands[0]{cmd}->@* ), qr/cinstall --destdir=/, 'cargo cinstall used';
    is [ $rec_lib->libs ], ['resvg'], 'discovered libresvg';
};
#
done_testing;
