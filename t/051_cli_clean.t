use v5.40;
use Test2::V0;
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
subtest 'Store roots, reachability GC, dry-run & keep_latest' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    my $abi   = Exotic::Store->detect_abi( os => 'linux', arch => 'x86_64', linkage => 'shared' );
    #
    my sub make_slot ( $name, $ver, $deps = [], $pin = false ) {
        return $store->install(
            name         => $name,
            version      => $ver,
            abi          => $abi,
            dependencies => $deps,
            pin          => $pin,
            builder      => sub ( $stage, $ ) {
                my $inc = File::Spec->catdir( $stage, 'include' );
                make_path($inc);
                write_file( File::Spec->catfile( $inc, "$name.h" ), "/* $name $ver */\n" x 10 );
                return { include_dirs => [$inc] };
            }
        );
    }
    #
    my $zlib_old = make_slot( 'zlib',   '1.2.13', [],          false );
    my $zlib_cur = make_slot( 'zlib',   '1.3.1',  [],          false );
    my $liba     = make_slot( 'liba',   '1.0.0',  [$zlib_cur], false );
    my $app      = make_slot( 'app',    '2.0.0',  [$liba],     true );    # pinned root!
    my $orphan   = make_slot( 'orphan', '0.5.0',  [],          false );

    # Add junk in .work
    make_path( File::Spec->catdir( $store->work_root, 'stale' ) );
    write_file( File::Spec->catfile( $store->work_root, 'stale', 'tmp.bin' ), 'x' x 64 );
    #
    is scalar( $store->list_roots ), 1, '1 pinned root recorded';

    # Dry run reports orphan + zlib_old + .work without deleting anything
    my $dry = $store->gc( dry_run => true );
    ok $dry->{dry_run}, 'dry_run flag preserved';
    is $dry->{live_count},    3, 'app -> liba -> zlib@1.3.1 marked live';
    is $dry->{removed_count}, 2, '2 unreachable builds found';
    ok $dry->{freed_bytes} > 0, 'calculated freed bytes';
    is scalar( $store->list ), 5, 'dry run did not delete slots';

    # Real GC removes unreachable slots + .work while keeping app's closure
    my $real = $store->gc;
    is $real->{removed_count},                                     2,                                           'removed 2 unreachable builds';
    is [ sort map { $_->name . '@' . $_->version } $store->list ], [ 'app@2.0.0', 'liba@1.0.0', 'zlib@1.3.1' ], 'kept root and transitive deps only';
    ok !-d $store->work_root, '.work pruned';

    # Remove root app -> liba and zlib@1.3.1 become unreachable too
    ok $store->remove($app), 'removed app root';
    is scalar( $store->list_roots ), 0, 'remove() cleaned root entry';

    # keep_latest protects newest version per (name, abi_key) even with no roots
    my $keep = $store->gc( keep_latest => true );
    is $keep->{removed_count}, 0, 'keep_latest retained liba and zlib@1.3.1';

    # Default gc without roots removes remaining orphans
    my $sweep = $store->gc;
    is $sweep->{removed_count}, 2, 'swept remaining unpinned orphans';
    is scalar( $store->list ),  0, 'store is now empty';
};
subtest 'Resolver pinning + CLI remove/gc end-to-end' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $rdir  = File::Spec->catdir( $tmp, 'recipes' );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    make_path($rdir);
    #
    write_file( File::Spec->catfile( $rdir, 'mytool.pl' ), <<'PERL' );
use v5.40; use Exotic::Recipe;
name 'mytool'; kind 'binary'; driver 'custom';
version '1.0.0' => {};
PERL
    write_file( File::Spec->catfile( $rdir, 'zlib.pl' ), <<'PERL' );
use v5.40; use Exotic::Recipe;
name 'zlib'; kind 'library'; driver 'custom';
version '1.3.1' => {};
PERL
    write_file( File::Spec->catfile( $rdir, 'app.pl' ), <<'PERL' );
use v5.40; use Exotic::Recipe;
name 'app'; kind 'library'; driver 'custom';
requires_tool 'mytool';
requires 'zlib';
version '1.0.0' => {};
PERL
    #
    my $repo
        = Exotic::Repo->new( cache_dir => File::Spec->catdir( $tmp, 'cache' ), local_dirs => [$rdir], use_default_paths => false, offline => true );
    my $resolver = Exotic::Resolver->new(
        store         => $store,
        repo          => $repo,
        build         => Exotic::Build->new( store => $store, fetch => Exotic::Fetch->new( download_dir => $tmp ) ),
        probe_factory => sub ( $abi, %o ) { Exotic::Probe->new( use_default_paths => false ) }
    );
    #
    Exotic->set_resolver($resolver);
    $resolver->resolve('app');

    # Only 'app' is pinned as a root; zlib (dep) and mytool (build tool) are not pinned roots
    is [ map { $_->{name} } $store->list_roots ], ['app'], 'only top-level app pinned as GC root';
    is scalar( $store->list ),                    3,       'all 3 builds present in store';
    #
    my $out = '';
    open my $ofh, '>', \$out or die $!;
    my $cli = Exotic::CLI->new( out => $ofh, err => \*STDERR );
    #
    is $cli->run( 'remove', 'app' ), 0, 'CLI remove app succeeded';
    is $cli->run('gc'),              0, 'CLI gc succeeded';
    close $ofh;
    #
    like $out, qr/Removed app\@1\.0\.0/,   'CLI remove output';
    like $out, qr/Removed 2 unused build/, 'CLI gc swept orphaned zlib and mytool';
    is scalar( $store->list ), 0, 'store cleanly emptied';
    #
    Exotic->reset_resolver;
};
#
done_testing;
