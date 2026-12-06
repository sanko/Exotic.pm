use v5.40;
use Test2::V0 -no_srand => true;
use Cwd        qw(getcwd);
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempdir);
#
use blib;
use Exotic           ();
use Exotic::Build    ();
use Exotic::CLI      ();
use Exotic::Fetch    ();
use Exotic::Probe    ();
use Exotic::Repo     ();
use Exotic::Resolver ();
use Exotic::Store    ();
my sub write_file ( $path, $content ) {
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh;
}
subtest 'dist:: bundled recipe resolution, isolation & CWD discovery' => sub {
    my $tmp      = tempdir( CLEANUP => 1 );
    my $dist_dir = File::Spec->catdir( $tmp,      'MyApp-1.00' );
    my $dist_rec = File::Spec->catdir( $dist_dir, 'recipes', 'z' );
    my $sys_pc   = File::Spec->catdir( $tmp,      'sys_pc' );
    make_path( $dist_rec, $sys_pc );

    # Host system has zlib 1.3.1, which dist::zlib must ignore in favor of the dist's bundled recipe
    write_file( File::Spec->catfile( $sys_pc, 'zlib.pc' ), <<'PC' );
prefix=/usr
Name: zlib
Version: 1.3.1
Libs: -L${prefix}/lib -lz
Cflags: -I${prefix}/include
PC

    # Dist bundles a custom zlib 1.2.13 recipe
    write_file( File::Spec->catfile( $dist_rec, 'zlib.pl' ), <<'PERL' );
use v5.40;
use File::Path qw(make_path);
use File::Spec ();
use Exotic::Recipe;

name 'zlib';
kind 'library';
driver 'custom';
version '1.2.13' => {};
on_install sub ($ctx) {
    my $inc = File::Spec->catdir($ctx->stage_dir, 'include');
    make_path($inc);
    open my $fh, '>', File::Spec->catfile($inc, 'zlib.h') or die $!;
    print {$fh} "#define DIST_ZLIB 1\n";
    close $fh;
    $ctx->set_meta(libs => ['z']);
};
PERL
    #
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    my $repo  = Exotic::Repo->new( cache_dir => File::Spec->catdir( $tmp, 'cache' ), local_dirs => [], use_default_paths => false, offline => true );
    my $build = Exotic::Build->new( store => $store, fetch => Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ) ) );
    my $resolver = Exotic::Resolver->new(
        store         => $store,
        repo          => $repo,
        build         => $build,
        probe_factory => sub ( $abi, %o ) {
            Exotic::Probe->new( pkgconfig_dirs => [$sys_pc], use_default_paths => false );
        }
    );

    # 1. Explicit dist_dir
    my $info = $resolver->info( 'dist::zlib', dist_dir => $dist_dir );
    is $info->{provider}, 'dist',   'info marks provider as dist';
    is $info->{version},  '1.2.13', 'info reads bundled dist recipe version';
    #
    my $r = $resolver->resolve( 'dist::zlib', dist_dir => $dist_dir );
    is $r->provider, 'dist',    'receipt provider is dist';
    is $r->source,   'sandbox', 'built into sandbox';
    is $r->version,  '1.2.13',  'ignored host zlib 1.3.1 in favor of bundled recipe';
    ok -f File::Spec->catfile( $r->prefix, 'include', 'zlib.h' ), 'bundled recipe artifact staged';

    # 2. Missing dist:: package must NOT fall back to host or remote repo
    like dies { $resolver->resolve( 'dist::nonexistent', dist_dir => $dist_dir ) }, qr/Bundled dist recipe 'nonexistent' not found/,
        'dist:: does not fall back externally';

    # 3. CWD discovery inside extracted dist (via CLI --dist-dir and chdir)
    my $orig_cwd = getcwd();
    chdir $dist_dir or die $!;
    Exotic->set_resolver($resolver);
    my $cwd_info = Exotic->info('dist::zlib');
    is $cwd_info->{version}, '1.2.13', 'discovered dist::zlib from extracted dist CWD';
    Exotic->reset_resolver;
    chdir $orig_cwd or die $!;
};
subtest 'Starter recipes in ./recipes evaluate across Windows and Linux targets' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    my $repo  = Exotic::Repo->new(
        cache_dir         => File::Spec->catdir( $tmp, 'cache' ),
        local_dirs        => ['./recipes'],
        use_default_paths => false,
        offline           => true
    );
    my $resolver = Exotic::Resolver->new(
        store         => $store,
        repo          => $repo,
        build         => Exotic::Build->new( store => $store ),
        probe_factory => sub ( $abi, %o ) { Exotic::Probe->new( use_default_paths => false ) }
    );
    #
    my $n_win = $resolver->info( 'recipe::ninja', target => 'windows-x86_64' );
    is $n_win->{version}, '1.12.1',  'ninja version';
    is $n_win->{driver},  'archive', 'ninja uses prebuilt archive on windows-x86_64';
    like $n_win->{source}{url}, qr/ninja-win\.zip/, 'ninja windows archive URL';
    #
    my $n_lin_arm = $resolver->info( 'recipe::ninja', target => 'linux-arm64' );
    is $n_lin_arm->{driver},        'cmake',          'ninja falls back to cmake on linux-arm64';
    is $n_lin_arm->{requires_tool}, ['cmake@>=3.15'], 'cmake source fallback pulls cmake tool';
    #
    my $fmt_hdr = $resolver->info( 'recipe::fmt[+header_only]', target => 'linux-x86_64' );
    is $fmt_hdr->{driver},        'header_only', 'fmt[+header_only] selects header_only driver';
    is $fmt_hdr->{requires_tool}, [],            'fmt[+header_only] needs zero build tools';
    #
    my $zlib_info = $resolver->info( 'recipe::zlib', target => 'linux-x86_64' );
    is $zlib_info->{version}, '1.3.1', 'zlib version';
    #
    my $sdl_info = $resolver->info( 'recipe::libsdl3', target => 'linux-x86_64' );
    is $sdl_info->{version},       '3.4.20',         'libsdl3 version';
    is $sdl_info->{requires_tool}, ['cmake@>=3.16'], 'libsdl3 on linux uses cmake tool';
    my $sdl_win = $resolver->info( 'recipe::libsdl3', target => 'windows-x86_64' );
    is $sdl_win->{requires_tool}, [ 'cmake@>=3.16', 'ninja' ], 'libsdl3 on windows adds ninja tool';
    #
    my $cm_win = $resolver->info( 'recipe::cmake', target => 'windows-x86_64' );
    is $cm_win->{version}, '4.5.1',   'cmake version';
    is $cm_win->{driver},  'archive', 'cmake uses prebuilt archive on windows-x86_64';
    like $cm_win->{source}{url}, qr/cmake-4\.5\.1-windows-x86_64\.zip/, 'cmake windows zip URL';
    #
    my $cm_mac = $resolver->info( 'recipe::cmake', target => 'darwin-arm64' );
    is $cm_mac->{source}{subdir}, 'CMake.app/Contents', 'macOS bundle subdir set';
    #
    my $cm_bsd = $resolver->info( 'recipe::cmake', target => 'freebsd-x86_64' );
    is $cm_bsd->{driver},        'custom', 'FreeBSD falls back to bootstrap source build';
    is $cm_bsd->{requires_tool}, ['make'], 'source fallback pulls make tool';
};
done_testing;
