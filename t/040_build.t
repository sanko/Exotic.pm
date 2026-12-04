use v5.40;
use Test2::V0;
use Archive::Tar ();
use Digest::SHA  qw(sha256_hex);
use File::Path   qw(make_path);
use File::Spec   ();
use File::Temp   qw(tempdir);
#
use blib;
use Exotic::Build   ();
use Exotic::Fetch   ();
use Exotic::Receipt ();
use Exotic::Recipe  ();
use Exotic::Store   ();
#
my sub to_file_uri ($path) {
    ( my $p = $path ) =~ s{\\}{/}g;
    return $p =~ m{\A/} ? "file://$p" : "file:///$p";
}
my sub write_recipe_file ( $dir, $name, $code ) {
    my $p = File::Spec->catfile( $dir, $name );
    open my $fh, '>:raw', $p or die $!;
    print {$fh} $code;
    close $fh;
    return $p;
}
subtest 'archive/binary driver, artifact scanning & store caching' => sub {
    my $tmp      = tempdir( CLEANUP => 1 );
    my $store    = Exotic::Store->new( root         => File::Spec->catdir( $tmp, 'store' ) );
    my $fetch    = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ) );
    my $tar_path = File::Spec->catfile( $tmp, 'mytool-1.2.0.tar.gz' );
    #
    my $tar      = Archive::Tar->new;
    my $bin_name = $^O eq 'MSWin32' ? 'mytool.exe' : 'mytool';
    $tar->add_data( "mytool-1.2.0/bin/$bin_name", "binary-bytes", { mode => 0755 } );
    $tar->write( $tar_path, Archive::Tar::COMPRESS_GZIP );
    my $sha   = $fetch->sha256_file($tar_path);
    my $uri   = to_file_uri($tar_path);
    my $rpath = write_recipe_file( $tmp, 'mytool.pl', <<"PERL" );
use v5.40;
use Exotic::Recipe;

name   'mytool';
kind   'binary';
driver 'archive';

version '1.2.0' => {
    url              => '$uri',
    sha256           => '$sha',
    strip_components => 1,
};

on_test sub (\$ctx) {
    my \$f = File::Spec->catfile(\$ctx->stage_dir, 'bin', '$bin_name');
    die "missing staged binary" unless -f \$f;
};
PERL
    my $recipe  = Exotic::Recipe->load_file($rpath);
    my $res     = $recipe->resolve;
    my $build   = Exotic::Build->new( store => $store, fetch => $fetch );
    my $receipt = $build->build($res);
    ok $receipt isa Exotic::Receipt, 'build returned Receipt';
    is $receipt->kind,         'binary',                                          'receipt kind binary';
    is $receipt->source,       'sandbox',                                         'receipt source sandbox';
    is [ $receipt->bin_dirs ], [ File::Spec->catdir( $receipt->prefix, 'bin' ) ], 'auto-discovered bin_dirs';
    ok -f File::Spec->catfile( $receipt->prefix, 'bin', $bin_name ), 'binary committed to store';

    # Second build must hit store cache
    my $cached = $build->build($res);
    is $cached->digest, $receipt->digest, 'second build returned cached digest';
};
subtest 'header_only driver' => sub {
    my $tmp      = tempdir( CLEANUP => 1 );
    my $store    = Exotic::Store->new( root         => File::Spec->catdir( $tmp, 'store' ) );
    my $fetch    = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ) );
    my $tar_path = File::Spec->catfile( $tmp, 'fmt-11.0.tar.gz' );
    my $tar      = Archive::Tar->new;
    $tar->add_data( 'fmt-11.0/include/fmt/core.h', "// fmt header\n" );
    $tar->write( $tar_path, Archive::Tar::COMPRESS_GZIP );
    my $sha   = $fetch->sha256_file($tar_path);
    my $uri   = to_file_uri($tar_path);
    my $rpath = write_recipe_file( $tmp, 'fmt.pl', <<"PERL" );
use v5.40;
use Exotic::Recipe;

name   'fmt';
kind   'header_only';
driver 'header_only';

version '11.0.0' => {
    url              => '$uri',
    sha256           => '$sha',
    strip_components => 1,
};
PERL
    my $res     = Exotic::Recipe->load_file($rpath)->resolve;
    my $receipt = Exotic::Build->new( store => $store, fetch => $fetch )->build($res);
    is $receipt->kind,             'header_only',                                         'header_only kind';
    is [ $receipt->include_dirs ], [ File::Spec->catdir( $receipt->prefix, 'include' ) ], 'include_dirs scanned';
    ok -f File::Spec->catfile( $receipt->prefix, 'include', 'fmt', 'core.h' ), 'header staged in store';
};
subtest 'custom driver hooks, dependency env injection & test rollback' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root         => File::Spec->catdir( $tmp, 'store' ) );
    my $fetch = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ) );
    my $dep   = Exotic::Receipt->new(
        name              => 'zlib',
        version           => '1.3.1',
        prefix            => File::Spec->catdir( $tmp, 'dep_zlib' ),
        pkgconfig_dirs    => [ File::Spec->catdir( $tmp, 'dep_zlib', 'lib', 'pkgconfig' ) ],
        cmake_prefix_dirs => [ File::Spec->catdir( $tmp, 'dep_zlib' ) ],
        libs              => ['z']
    );
    my $tool
        = Exotic::Receipt->new( name => 'nasm', version => '2.16', kind => 'binary', bin_dirs => [ File::Spec->catdir( $tmp, 'tool_nasm', 'bin' ) ] );
    my @hook_order;
    my $seen_env;
    my $rpath = write_recipe_file( $tmp, 'customlib.pl', <<'PERL' );
use v5.40;
use File::Path qw(make_path);
use File::Spec ();
use Exotic::Recipe;

name   'customlib';
kind   'library';
driver 'custom';
version '1.0.0' => {};

on_prepare   sub ($ctx) { push @main::HOOK_ORDER, 'prepare'; };
on_configure sub ($ctx) { push @main::HOOK_ORDER, 'configure'; $main::SEEN_ENV = $ctx->env; };
on_build     sub ($ctx) { push @main::HOOK_ORDER, 'build'; };
on_install   sub ($ctx) {
    push @main::HOOK_ORDER, 'install';
    my $inc = File::Spec->catdir($ctx->stage_dir, 'include');
    my $lib = File::Spec->catdir($ctx->stage_dir, 'lib');
    make_path($inc, $lib);

    open my $h, '>', File::Spec->catfile($inc, 'custom.h') or die $!;
    print {$h} "int custom(void);\n";
    close $h;

    my $libfile = $ctx->is_windows ? 'custom.lib' : 'libcustom.so';
    open my $l, '>', File::Spec->catfile($lib, $libfile) or die $!;
    print {$l} "stub";
    close $l;
};
on_test sub ($ctx) { push @main::HOOK_ORDER, 'test'; };
PERL
    our @HOOK_ORDER = ();
    our $SEEN_ENV;
    my $res     = Exotic::Recipe->load_file($rpath)->resolve( target => 'linux-x86_64' );
    my $build   = Exotic::Build->new( store => $store, fetch => $fetch );
    my $receipt = $build->build( $res, dep_receipts => [$dep], tool_receipts => [$tool] );
    is \@HOOK_ORDER, [ 'prepare', 'configure', 'build', 'install', 'test' ], 'hooks ran in lifecycle order';
    like $SEEN_ENV->{PATH},              qr/tool_nasm/, 'tool bin_dir injected into PATH';
    like $SEEN_ENV->{PKG_CONFIG_PATH},   qr/dep_zlib/,  'dep pkgconfig_dir injected';
    like $SEEN_ENV->{CMAKE_PREFIX_PATH}, qr/dep_zlib/,  'dep cmake_prefix_dir injected';
    is [ $receipt->libs ],           ['custom'], 'auto-inferred library name from staged libcustom.so';
    is scalar( $receipt->ffi_libs ), 1,          'auto-discovered shared_libs';

    # Failing on_test must abort and keep store clean
    my $fail_path = write_recipe_file( $tmp, 'failpkg.pl', <<'PERL' );
use v5.40;
use Exotic::Recipe;
name 'failpkg';
driver 'custom';
version '0.1.0' => {};
on_install sub ($ctx) {
    open my $fh, '>', File::Spec->catfile($ctx->stage_dir, 'x.txt') or die $!;
    print {$fh} '1';
    close $fh;
};
on_test sub { die "smoke test failed\n" };
PERL
    my $fail_res = Exotic::Recipe->load_file($fail_path)->resolve;
    like dies { $build->build($fail_res) }, qr/smoke test failed/, 'on_test failure aborts build';
    is scalar( $store->list( name => 'failpkg' ) ), 0, 'failed test prevented store commit';
};
subtest 'cmake driver cross-compilation command generation' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root         => File::Spec->catdir( $tmp, 'store' ) );
    my $fetch = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ) );
    my $rpath = write_recipe_file( $tmp, 'cmlib.pl', <<'PERL' );
use v5.40;
use Exotic::Recipe;

name   'cmlib';
kind   'library';
driver 'cmake';

option 'shared' => (type => 'bool', default => true);
version '2.0.0' => { cmake_args => ['-DENABLE_FOO=ON'] };
PERL
my @invocations;
    my $runner = sub ($cmd, $ctx, @) {
        push @invocations, [ $cmd->@* ];
        return true;
    };
    my $dep   = Exotic::Receipt->new( name => 'zlib', version => '1.3.1', prefix => '/store/zlib/1.3.1', cmake_prefix_dirs => ['/store/zlib/1.3.1'] );

    my $host = Exotic::Store->detect_abi;
        my ($cross_target, $exp_proc) = ($host->{os} eq 'linux' && $host->{arch} eq 'arm64')
            ? ('linux-x86_64', 'x86_64')
            : ('linux-arm64',  'arm64');

        my $res   = Exotic::Recipe->load_file($rpath)->resolve(spec => 'cmlib[-shared]', target => $cross_target);
        my $build = Exotic::Build->new(store => $store, fetch => $fetch, jobs => 8, cmd_runner => $runner);
        $build->build($res, dep_receipts => [$dep]);

        is scalar(@invocations), 3, 'cmake ran configure, build, install';
        my ($cfg, $bld, $inst) = @invocations;

        like join(' ', $cfg->@*), qr/-DBUILD_SHARED_LIBS=OFF/,          '-shared propagated to CMake';
        like join(' ', $cfg->@*), qr/-DCMAKE_SYSTEM_NAME=Linux/,        'cross target system name passed';
        like join(' ', $cfg->@*), qr/-DCMAKE_SYSTEM_PROCESSOR=$exp_proc/, 'cross target processor passed';
    like join( ' ', $cfg->@* ),  qr/-DCMAKE_PREFIX_PATH=/,           'dependency CMAKE_PREFIX_PATH passed';
    like join( ' ', $cfg->@* ),  qr/-DENABLE_FOO=ON/,                'recipe cmake_args passed';
    like join( ' ', $bld->@* ),  qr/--parallel 8/,                   'jobs passed to --build';
    like join( ' ', $inst->@* ), qr/--prefix /,                      'staged via cmake --install --prefix';
};
#
done_testing;
