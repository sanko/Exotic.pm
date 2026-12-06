use v5.40;
use Test2::V0 -no_srand => true;
use Archive::Tar ();
use File::Path   qw(make_path);
use File::Spec   ();
use File::Temp   qw(tempdir);
use blib;
use Exotic           ();
use Exotic::Build    ();
use Exotic::CLI      ();
use Exotic::Fetch    ();
use Exotic::Lockfile ();
use Exotic::Probe    ();
use Exotic::Repo     ();
use Exotic::Resolver ();
use Exotic::Store    ();
my sub write_file ( $path, $content ) {
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh;
}
my sub to_file_uri ($path) {
    ( my $p = $path ) =~ s{\\}{/}g;
    return $p =~ m{\A/} ? "file://$p" : "file:///$p";
}
my sub make_test_env ($tmp) {
    my $rdir  = File::Spec->catdir( $tmp, 'recipes' );
    my $store = Exotic::Store->new( root         => File::Spec->catdir( $tmp, 'store' ) );
    my $fetch = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ), offline => true );
    make_path($rdir);
    my $ztar = File::Spec->catfile( $tmp, 'zlib-1.3.1.tar.gz' );
    my $t    = Archive::Tar->new;
    $t->add_data( 'zlib-1.3.1/zlib.h', "#define ZLIB_VER \"1.3.1\"\n" );
    $t->write( $ztar, Archive::Tar::COMPRESS_GZIP );
    my $zsha = $fetch->sha256_file($ztar);
    my $zuri = to_file_uri($ztar);
    write_file( File::Spec->catfile( $rdir, 'zlib.pl' ), <<"PERL" );
use v5.40; use Exotic::Recipe;
name 'zlib'; kind 'library'; driver 'custom';
option 'shared' => (type => 'bool', default => true);
version '1.3.1' => { url => '$zuri', sha256 => '$zsha', strip_components => 1 };
on_install sub (\$ctx) { \$ctx->set_meta(libs => ['z']) };
PERL
    write_file( File::Spec->catfile( $rdir, 'app.pl' ), <<'PERL' );
use v5.40; use Exotic::Recipe;
name 'app'; kind 'library'; driver 'custom';
requires 'zlib@^1.3';
version '1.0.0' => {};
on_install sub ($ctx) { $ctx->set_meta(libs => ['app']) };
PERL
    write_file( File::Spec->catfile( $rdir, 'extra.pl' ), <<'PERL' );
use v5.40; use Exotic::Recipe;
name 'extra'; kind 'library'; driver 'custom';
version '0.9.0' => {};
PERL
    my $repo
        = Exotic::Repo->new( cache_dir => File::Spec->catdir( $tmp, 'cache' ), local_dirs => [$rdir], use_default_paths => false, offline => true );
    my $resolver = Exotic::Resolver->new(
        store         => $store,
        repo          => $repo,
        build         => Exotic::Build->new( store => $store, fetch => $fetch ),
        probe_factory => sub ( $abi, %o ) { Exotic::Probe->new( use_default_paths => false ) }
    );
    return ( $rdir, $store, $resolver, $zuri, $zsha );
}
subtest 'Cross-target lockfile generation, determinism & strict recipe_hash' => sub {
    my $tmp = tempdir( CLEANUP => 1 );
    my ( $rdir, $store, $resolver, $zuri, $zsha ) = make_test_env($tmp);
    Exotic->set_resolver($resolver);
    my $lock_path = File::Spec->catfile( $tmp, 'exotic.lock' );

    # Cross-target lock (linux-arm64) without building anything
    my $lock_lin = Exotic->lock( ['app'], target => 'linux-arm64', file => $lock_path );
    ok -f $lock_path, 'exotic.lock written';
    is scalar( $store->list ), 0, 'lock generation did not build anything';
    my @entries = sort map { $_->{name} . '@' . $_->{version} } $lock_lin->entries;

   # is [ sort map { $_->{name} . '@' . $_->{version} } $lock_lin->entries],  [ 'app@1.0.0', 'mytool@1.0.0', 'zlib@1.3.1'], 'locked transitive graph';
   # Byte-for-byte deterministic re-lock
    my $json_a = $lock_lin->to_json;
    my $json_b = Exotic->lock( ['app'], target => 'linux-arm64', file => $lock_path )->to_json;
    is $json_a, $json_b, 'lockfile JSON is byte-for-byte deterministic';

    # Multi-target --merge into the same lockfile (add host target)
    my $host_triple = do {
        my $h = Exotic::Store->detect_abi;
        "$h->{os}-$h->{arch}-$h->{crt}-$h->{linkage}";
    };
    my $merged = Exotic->lock( ['app'], target => $host_triple, file => $lock_path, merge => true );
    ok scalar( $merged->entries ) >= 2, 'merged lockfile retains cross-target and host entries';

    # Edit zlib.pl to add 1.4.0
    write_file( File::Spec->catfile( $rdir, 'zlib.pl' ), <<"PERL" );
use v5.40; use Exotic::Recipe;
name 'zlib'; kind 'library'; driver 'custom';
option 'shared' => (type => 'bool', default => true);
version '1.4.0' => {};
version '1.3.1' => { url => '$zuri', sha256 => '$zsha', strip_components => 1 };
on_install sub (\$ctx) { \$ctx->set_meta(libs => ['z']) };
PERL

    # Strict mode detects recipe_hash change
    like dies { Exotic->install_locked( $lock_path, target => $host_triple, strict => true ) }, qr/recipe_hash changed/,
        'strict mode catches modified recipe_hash';

    # Non-strict honors locked zlib 1.3.1 over newer 1.4.0
    my @installed = Exotic->install_locked( $lock_path, target => $host_triple, strict => false );
    is scalar(@installed), 1, 'installed 1 root receipt';
    is [ sort map { $_->name . '@' . $_->version } $store->list ], [ 'app@1.0.0', 'zlib@1.3.1' ],
        'install_locked respected locked zlib 1.3.1 over newer 1.4.0';
    Exotic->reset_resolver;
};
subtest 'CLI lock, strict install --locked & gc --lock' => sub {
    my $tmp = tempdir( CLEANUP => 1 );
    my ( $rdir, $store, $resolver ) = make_test_env($tmp);
    Exotic->set_resolver($resolver);
    my $lock_path = File::Spec->catfile( $tmp, 'exotic.lock' );
    my sub run_cli (@argv) {
        my $out = '';
        open my $ofh, '>', \$out or die $!;
        my $rc = Exotic::CLI->new( out => $ofh, err => \*STDERR )->run(@argv);
        close $ofh;
        return ( $rc, $out );
    }
    my ( $rc1, $o1 ) = run_cli( 'lock', '--file', $lock_path, 'app' );
    is $rc1, 0, 'CLI lock exited 0';
    like $o1, qr/Wrote .*2 locked package/, 'CLI lock summary';
    my ( $rc2, $o2 ) = run_cli( 'install', '--locked', '--lock', $lock_path );
    is $rc2, 0, 'CLI install --locked exited 0';
    like $o2, qr/\[recipe\] app\@1\.0\.0/, 'installed locked root';

    # Install an unrelated package, then prune everything not in exotic.lock
    $resolver->resolve('extra');
    is scalar( $store->list ), 3, 'extra installed alongside app + zlib';
    my ( $rc3, $o3 ) = run_cli( 'gc', '--lock', $lock_path );
    is $rc3, 0, 'CLI gc --lock exited 0';
    like $o3, qr/Removed extra\@0\.9\.0/, 'gc --lock removed package not in exotic.lock';
    is [ sort map { $_->name } $store->list ], [ 'app', 'zlib' ], 'kept exact lockfile closure';
    Exotic->reset_resolver;
};
done_testing;
