use v5.40;
use Test2::V0 -no_srand => true;
use File::Basename qw(dirname);
use File::Path     qw(make_path);
use File::Spec     ();
use File::Temp     qw[tempdir];
use JSON::PP qw[decode_json];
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

#
my sub write_file ( $path, $content ) {
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh;
}
my sub setup_temp_env () {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $rdir  = File::Spec->catdir( $tmp, 'recipes' );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    my $cache = File::Spec->catdir( $tmp, 'cache' );
    make_path( File::Spec->catdir( $rdir, '7' ), File::Spec->catdir( $rdir, 'l' ) );
    write_file( File::Spec->catfile( $rdir, '7', '7zip.pl' ), <<'PERL' );
use v5.40;
use File::Path qw(make_path);
use File::Spec ();
use Exotic::Recipe;

name '7zip';
kind 'binary';
driver 'custom';
description '7-Zip archiver';
homepage 'https://7-zip.org';
version '24.08' => {};
on_install sub ($ctx) {
    my $bin = File::Spec->catdir($ctx->stage_dir, 'bin');
    make_path($bin);
    my $exe = $ctx->is_windows ? '7z.exe' : '7z';
    open my $fh, '>', File::Spec->catfile($bin, $exe) or die $!;
    print {$fh} '7z-stub';
    close $fh;
};
on_test sub ($ctx) {
    my $exe = $ctx->is_windows ? '7z.exe' : '7z';
    die "missing 7z" unless -f File::Spec->catfile($ctx->stage_dir, 'bin', $exe);
};
PERL
    write_file( File::Spec->catfile( $rdir, 'l', 'libsdl3.pl' ), <<'PERL' );
use v5.40;
use File::Path qw(make_path);
use File::Spec ();
use Exotic::Recipe;

name 'libsdl3';
kind 'library';
driver 'custom';
description 'SDL3 library';
option 'shared'  => (type => 'bool', default => true);
option 'wayland' => (type => 'bool', default => false);
option 'x11'     => (type => 'bool', default => true);
option 'cxxstd'  => (type => 'string', default => '17');
version '3.2.0' => {};
on_install sub ($ctx) {
    my $inc = File::Spec->catdir($ctx->stage_dir, 'include');
    my $lib = File::Spec->catdir($ctx->stage_dir, 'lib');
    make_path($inc, $lib);
    open my $h, '>', File::Spec->catfile($inc, 'SDL.h') or die $!;
    print {$h} "/* sdl */\n";
    close $h;
    my $so = $ctx->is_windows ? 'SDL3.dll' : ($ctx->is_darwin ? 'libSDL3.dylib' : 'libSDL3.so');
    open my $l, '>', File::Spec->catfile($lib, $so) or die $!;
    print {$l} 'stub';
    close $l;
    $ctx->set_meta(libs => ['SDL3']);
};
PERL
    my $repo     = Exotic::Repo->new( cache_dir => $cache, local_dirs => [$rdir], use_default_paths => false, offline => true );
    my $build    = Exotic::Build->new( store => $store, fetch => Exotic::Fetch->new( download_dir => File::Spec->catdir( $cache, 'dl' ) ) );
    my $resolver = Exotic::Resolver->new(
        store         => $store,
        repo          => $repo,
        build         => $build,
        probe_factory => sub ( $abi, %o ) { Exotic::Probe->new( use_default_paths => false ) }
    );
    return ( $tmp, $rdir, $store, $cache, $resolver );
}
subtest 'Exotic Perl facade & exported DSL functions' => sub {
    my ( $tmp, $rdir, $store, $cache, $resolver ) = setup_temp_env();
    Exotic->set_resolver($resolver);
    my $info = Exotic->info( 'libsdl3', target => 'linux-x86_64' );
    is $info->{version}, '3.2.0', 'info resolved version';
    is $info->{abi}{os}, 'linux', 'info evaluated target linux';
    ok !$info->{installed}, 'not installed yet';
    {

        package MyConsumer;
        use v5.40;
        use Exotic qw(install cflags libs ffi_libs xs_args search);

        sub check () {
            my $r   = install('libsdl3');
            my $cf  = cflags('libsdl3');
            my $lf  = libs('libsdl3');
            my $ffi = ffi_libs('libsdl3');
            my %xs  = xs_args('libsdl3');
            my @hit = search('sdl');
            return ( $r, $cf, $lf, $ffi, \%xs, \@hit );
        }
    }
    my ( $r, $cf, $lf, $ffi, $xs, $hit ) = MyConsumer::check();
    ok $r isa Exotic::Receipt, 'exported install() returned Receipt';
    like $cf,        qr/-I/,     'exported cflags() returned -I flag';
    like $lf,        qr/-lSDL3/, 'exported libs() returned -lSDL3';
    like $ffi,       qr/SDL3/,   'exported scalar ffi_libs() returned primary shared lib';
    like $xs->{INC}, qr/-I/,     'exported xs_args() returned INC';
    is $hit, ['libsdl3'], 'exported search() found libsdl3';
    Exotic->reset_resolver;
};
subtest 'Exotic::CLI subcommands & flag formatting' => sub {
    my ( $tmp, $rdir, $store, $cache, $resolver ) = setup_temp_env();
    Exotic->set_resolver($resolver);
    my sub run_cli (@argv) {
        my ( $out_buf, $err_buf ) = ( '', '' );
        open my $ofh, '>', \$out_buf or die $!;
        open my $efh, '>', \$err_buf or die $!;
        my $rc = Exotic::CLI->new( out => $ofh, err => $efh )->run(@argv);
        close $ofh;
        close $efh;
        return ( $rc, $out_buf, $err_buf );
    }
    my ( $rc1, $o1, $e1 ) = run_cli( 'info', '--target', 'linux-x86_64', 'libsdl3' );
    is $rc1, 0, "info exited 0 ($e1)";
    like $o1, qr/version:\s+3\.2\.0/,     'info printed version';
    like $o1, qr/target:\s+linux-x86_64/, 'info printed target';

    # --cflags on uninstalled recipe refuses without mutating
    my ( $rc_un, $o_un, $e_un ) = run_cli( 'info', '--cflags', 'libsdl3' );
    is $rc_un, 1, 'info --cflags on uninstalled recipe exits 1';
    like $e_un, qr/not installed yet/, 'clear message before install';

    # install with CLI option sugar (-o +wayland -o -x11 -o cxxstd=20)
    my ( $rc2, $o2, $e2 ) = run_cli( 'install', 'libsdl3', '-o', '+wayland', '-o', '-x11', '-o', 'cxxstd=20' );
    is $rc2, 0, "install exited 0 ($e2)";
    like $o2, qr/\[recipe\] libsdl3\@3\.2\.0/, 'install printed summary';
    my ( $rc3, $o3, $e3 ) = run_cli( 'info', '--cflags', '--libs', 'libsdl3' );
    is $rc3, 0, "info --cflags --libs exited 0 after install ($e3)";
    like $o3, qr/-I.*-lSDL3/, 'printed combined cflags and libs';
    my ( $rc4, $o4, $e4 ) = run_cli( 'list', '--verbose' );
    is $rc4, 0, "list exited 0 ($e4)";
    like $o4, qr/libsdl3\s+3\.2\.0.*(?:\+wayland|wayland=1)/, 'list --verbose showed resolved flags';
    my ( $rc5, $o5 ) = run_cli( 'search', '7z' );
    is $rc5,      0,      'search exited 0';
    is trim($o5), '7zip', 'search output';
    my ( $rc6, $o6, $e6 ) = run_cli('providers');
    is $rc6, 0, "providers exited 0 ($e6)";
    like $o6, qr/recipe\s+available/, 'providers listed recipe';
    my ( $rc7, $o7, $e7 ) = run_cli( 'test', '7zip' );
    is $rc7, 0, "test command ran 7zip on_test ($e7)";
    like $o7, qr/\[ok\] 7zip\@24\.08 tested/, 'test output';
    Exotic->reset_resolver;
};
subtest 'Real subprocess: perl -MExotic one-liner & bin/exotic' => sub {
    my ( $tmp, $rdir, $store, $cache ) = setup_temp_env();
    my $lib_dir = dirname( $INC{'Exotic.pm'} );
    my $bin_cli = File::Spec->catfile( dirname($lib_dir), 'bin', 'exotic' );
    local $ENV{EXOTIC_RECIPES} = $rdir;
    local $ENV{EXOTIC_STORE}   = $store->root;
    local $ENV{EXOTIC_CACHE}   = $cache;
    local $ENV{EXOTIC_OFFLINE} = '1';

    # Use q(...) inside -e so Windows CreateProcess argument joining doesn't strip '"'
    open my $p1, '-|', $^X, "-I$lib_dir", '-MExotic', '-e', 'my $r = install q(7zip); print $r->name, q(@), $r->version' or die $!;
    my $out1 = do { local $/; <$p1> };
    close $p1;
    is $? >> 8, 0,            'perl -MExotic install exited 0';
    is $out1,   '7zip@24.08', 'perl -MExotic one-liner installed 7zip';
    if ( -f $bin_cli ) {
        open my $p2, '-|', $^X, "-I$lib_dir", $bin_cli, 'info', '--json', '7zip' or die $!;
        my $out2 = do { local $/; <$p2> };
        close $p2;
        is $? >> 8, 0, 'bin/exotic info --json exited 0';
        like $out2, qr/"name"\s*:\s*"7zip"/, 'bin/exotic emitted JSON';
    }
};








subtest 'xrepo flags mapping: -p, -a, -m, -k, -f in CLI' => sub {
    require JSON::PP;
    my $tmp   = tempdir(CLEANUP => 1);
    my $rdir  = File::Spec->catdir($tmp, 'recipes');
    my $store = Exotic::Store->new(root => File::Spec->catdir($tmp, 'store'));
    make_path($rdir);

    write_file(File::Spec->catfile($rdir, 'mytool.pl'), <<'PERL');
use v5.40;
use File::Path qw(make_path);
use File::Spec ();
use Exotic::Recipe;

name   'mytool';
kind   'library';
driver 'custom';
option 'shared' => (type => 'bool',   default => true);
option 'foo'    => (type => 'string', default => '0');
option 'bar'    => (type => 'bool',   default => false);
version '1.0.0' => {};

on_install sub ($ctx) {
    my $inc = File::Spec->catdir($ctx->stage_dir, 'include');
    my $lib = File::Spec->catdir($ctx->stage_dir, 'lib');
    make_path($inc, $lib);

    open my $fh1, '>', File::Spec->catfile($inc, 'mytool.h') or die $!;
    print {$fh1} "int mytool(void);\n";
    close $fh1;

    my $lib_file = ($ctx->linkage eq 'shared')
        ? ($ctx->is_windows ? 'mytool.dll' : 'libmytool.so')
        : ($ctx->is_windows ? 'mytool.lib' : 'libmytool.a');

    open my $fh2, '>', File::Spec->catfile($lib, $lib_file) or die $!;
    print {$fh2} 'stub';
    close $fh2;

    $ctx->set_meta(libs => ['mytool']);
};
PERL

    my $repo = Exotic::Repo->new(
        cache_dir         => File::Spec->catdir($tmp, 'cache'),
        local_dirs        => [$rdir],
        use_default_paths => false,
        offline           => true,
    );
    my $resolver = Exotic::Resolver->new(
        store         => $store,
        repo          => $repo,
        build         => Exotic::Build->new(store => $store, fetch => Exotic::Fetch->new(download_dir => $tmp)),
        probe_factory => sub ($abi, %o) { Exotic::Probe->new(use_default_paths => false) },
    );
    Exotic->set_resolver($resolver);

    my sub run_cli (@argv) {
        my ($out, $err) = ('', '');
        open my $ofh, '>', \$out or die $!;
        open my $efh, '>', \$err or die $!;
        my $rc = Exotic::CLI->new(out => $ofh, err => $efh)->run(@argv);
        close $ofh;
        close $efh;
        return ($rc, $out, $err);
    }

    my @shared_flags = ('-p', 'linux', '-a', 'arm64', '-m', 'debug', '-k', 'static', '-f', 'foo=bar,+bar');

    # Test xrepo flags: -p linux -a arm64 -m debug -k static -f "foo=bar,+bar"
    my ($rc1, $o1, $e1) = run_cli('install', 'mytool', @shared_flags);
    is $rc1, 0, "install with xrepo flags exited 0 ($e1)";
    like $o1, qr/mytool\@1\.0\.0/, 'installed package';

    my @installed = $store->list(name => 'mytool');
    is scalar(@installed), 1, 'built 1 slot';
    my $r = $installed[0];
    is $r->abi_key,               'linux-arm64-static', 'mapped -p linux -a arm64 -k static to abi_key';
    is $r->options->{build_type}, 'Debug',              'mapped -m debug to build_type=Debug';
    is $r->options->{foo},        'bar',                'mapped -f foo=bar';
    ok $r->options->{bar},                              'mapped -f +bar to boolean true';

    # Test fetch command with --json (matching xrepo fetch format)
    my ($rc_f, $o_f, $e_f) = run_cli('fetch', '--json', 'mytool', @shared_flags);
    is $rc_f, 0, "exotic fetch --json exited 0 ($e_f)";
    my $fjson = JSON::PP::decode_json($o_f);
    ok exists $fjson->{includedirs} && ref($fjson->{includedirs}) eq 'ARRAY', 'fetch JSON has includedirs';
    ok exists $fjson->{linkdirs}    && ref($fjson->{linkdirs})    eq 'ARRAY', 'fetch JSON has linkdirs';
    is $fjson->{links}, ['mytool'], 'fetch JSON has links';

    # Test fetch --cflags
    my ($rc_c, $o_c, $e_c) = run_cli('fetch', '--cflags', 'mytool', @shared_flags);
    is $rc_c, 0, "exotic fetch --cflags exited 0 ($e_c)";
    like $o_c, qr/-I.*include/, 'fetch printed cflags';

    # Test exotic export and exotic import
    my $export_tar = File::Spec->catfile($tmp, 'mytool-export.tar.gz');
    my ($rc_exp, $o_exp, $e_exp) = run_cli('export', '-o', $export_tar, 'mytool', @shared_flags);
    is $rc_exp, 0, "exotic export exited 0 ($e_exp)";
    ok -f $export_tar, 'export created .tar.gz bundle';

    # Remove from store (fetch/export reused the same slot without creating a second one)
    $store->remove($r);
    is scalar($store->list(name => 'mytool')), 0, 'mytool removed from store';

    # Import back into store from bundle
    my ($rc_imp, $o_imp, $e_imp) = run_cli('import', '-i', $export_tar);
    is $rc_imp, 0, "exotic import exited 0 ($e_imp)";
    like $o_imp, qr/Imported mytool\@1\.0\.0/, 'import output confirmed';

    my @restored = $store->list(name => 'mytool');
    is scalar(@restored), 1, 'mytool restored in store';
    ok -f File::Spec->catfile($restored[0]->prefix, 'include', 'mytool.h'), 'restored header';

    # Test xrepo clean alias
    my ($rc_cl, $o_cl, $e_cl) = run_cli('clean', '--work');
    is $rc_cl, 0, "clean alias for gc exited 0 ($e_cl)";

    Exotic->reset_resolver;
};


subtest 'xrepo flags mapping: -p, -a, -m, -k, -f in CLI' => sub {
    require JSON::PP;
    my $tmp   = tempdir(CLEANUP => 1);
    my $rdir  = File::Spec->catdir($tmp, 'recipes');
    my $store = Exotic::Store->new(root => File::Spec->catdir($tmp, 'store'));
    make_path($rdir);

    write_file(File::Spec->catfile($rdir, 'mytool.pl'), <<'PERL');
use v5.40;
use File::Path qw(make_path);
use File::Spec ();
use Exotic::Recipe;

name   'mytool';
kind   'library';
driver 'custom';
option 'shared' => (type => 'bool',   default => true);
option 'foo'    => (type => 'string', default => '0');
option 'bar'    => (type => 'bool',   default => false);
version '1.0.0' => {};

on_install sub ($ctx) {
    my $inc = File::Spec->catdir($ctx->stage_dir, 'include');
    my $lib = File::Spec->catdir($ctx->stage_dir, 'lib');
    make_path($inc, $lib);

    open my $fh1, '>', File::Spec->catfile($inc, 'mytool.h') or die $!;
    print {$fh1} "int mytool(void);\n";
    close $fh1;

    my $lib_file = ($ctx->linkage eq 'shared')
        ? ($ctx->is_windows ? 'mytool.dll' : 'libmytool.so')
        : ($ctx->is_windows ? 'mytool.lib' : 'libmytool.a');

    open my $fh2, '>', File::Spec->catfile($lib, $lib_file) or die $!;
    print {$fh2} 'stub';
    close $fh2;

    $ctx->set_meta(libs => ['mytool']);
};
PERL

    my $repo = Exotic::Repo->new(
        cache_dir         => File::Spec->catdir($tmp, 'cache'),
        local_dirs        => [$rdir],
        use_default_paths => false,
        offline           => true,
    );
    my $resolver = Exotic::Resolver->new(
        store         => $store,
        repo          => $repo,
        build         => Exotic::Build->new(store => $store, fetch => Exotic::Fetch->new(download_dir => $tmp)),
        probe_factory => sub ($abi, %o) { Exotic::Probe->new(use_default_paths => false) },
    );
    Exotic->set_resolver($resolver);

    my sub run_cli (@argv) {
        my ($out, $err) = ('', '');
        open my $ofh, '>', \$out or die $!;
        open my $efh, '>', \$err or die $!;
        my $rc = Exotic::CLI->new(out => $ofh, err => $efh)->run(@argv);
        close $ofh;
        close $efh;
        return ($rc, $out, $err);
    }

    my @shared_flags = ('-p', 'linux', '-a', 'arm64', '-m', 'debug', '-k', 'static', '-f', 'foo=bar,+bar');

    # Test xrepo flags: -p linux -a arm64 -m debug -k static -f "foo=bar,+bar"
    my ($rc1, $o1, $e1) = run_cli('install', 'mytool', @shared_flags);
    is $rc1, 0, "install with xrepo flags exited 0 ($e1)";
    like $o1, qr/mytool\@1\.0\.0/, 'installed package';

    my @installed = $store->list(name => 'mytool');
    is scalar(@installed), 1, 'built 1 slot';
    my $r = $installed[0];
    is $r->abi_key,               'linux-arm64-static', 'mapped -p linux -a arm64 -k static to abi_key';
    is $r->options->{build_type}, 'Debug',              'mapped -m debug to build_type=Debug';
    is $r->options->{foo},        'bar',                'mapped -f foo=bar';
    ok $r->options->{bar},                              'mapped -f +bar to boolean true';

    # Test fetch command with --json (matching xrepo fetch format)
    my ($rc_f, $o_f, $e_f) = run_cli('fetch', '--json', 'mytool', @shared_flags);
    is $rc_f, 0, "exotic fetch --json exited 0 ($e_f)";
    my $fjson = JSON::PP::decode_json($o_f);
    ok exists $fjson->{includedirs} && ref($fjson->{includedirs}) eq 'ARRAY', 'fetch JSON has includedirs';
    ok exists $fjson->{linkdirs}    && ref($fjson->{linkdirs})    eq 'ARRAY', 'fetch JSON has linkdirs';
    is $fjson->{links}, ['mytool'], 'fetch JSON has links';

    # Test fetch --cflags
    my ($rc_c, $o_c, $e_c) = run_cli('fetch', '--cflags', 'mytool', @shared_flags);
    is $rc_c, 0, "exotic fetch --cflags exited 0 ($e_c)";
    like $o_c, qr/-I.*include/, 'fetch printed cflags';

    # Test exotic export and exotic import
    my $export_tar = File::Spec->catfile($tmp, 'mytool-export.tar.gz');
    my ($rc_exp, $o_exp, $e_exp) = run_cli('export', '-o', $export_tar, 'mytool', @shared_flags);
    is $rc_exp, 0, "exotic export exited 0 ($e_exp)";
    ok -f $export_tar, 'export created .tar.gz bundle';

    # Remove from store (fetch/export reused the same slot without creating a second one)
    $store->remove($r);
    is scalar($store->list(name => 'mytool')), 0, 'mytool removed from store';

    # Import back into store from bundle
    my ($rc_imp, $o_imp, $e_imp) = run_cli('import', '-i', $export_tar);
    is $rc_imp, 0, "exotic import exited 0 ($e_imp)";
    like $o_imp, qr/Imported mytool\@1\.0\.0/, 'import output confirmed';

    my @restored = $store->list(name => 'mytool');
    is scalar(@restored), 1, 'mytool restored in store';
    ok -f File::Spec->catfile($restored[0]->prefix, 'include', 'mytool.h'), 'restored header';

    # Test xrepo clean alias
    my ($rc_cl, $o_cl, $e_cl) = run_cli('clean', '--work');
    is $rc_cl, 0, "clean alias for gc exited 0 ($e_cl)";

    Exotic->reset_resolver;
};








#
done_testing;
