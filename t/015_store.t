use v5.40;
use Test2::V0 -no_srand => true;
use experimental 'builtin';
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempdir);
#
use blib;
use Exotic::Receipt ();
use Exotic::Store   ();
#
subtest 'Root resolution & ABI detection' => sub {
    my $tmp = tempdir( CLEANUP => 1 );
    local $ENV{EXOTIC_STORE} = $tmp;
    #
    my $store = Exotic::Store->new;
    ok $store isa Exotic::Store, 'perlclass instance created';
    is $store->root, File::Spec->canonpath($tmp), 'respects EXOTIC_STORE';
    #
    my $lin_abi = Exotic::Store->detect_abi( os => 'linux', arch => 'amd64', crt => 'gnu', linkage => 'shared' );
    is $lin_abi, { os => 'linux', arch => 'x86_64', crt => 'gnu', linkage => 'shared' }, 'linux ABI normalized';
    is $store->abi_key( $lin_abi, 'library' ),     'linux-x86_64-shared', 'library abi_key';
    is $store->abi_key( $lin_abi, 'header_only' ), 'linux-x86_64-header', 'header_only abi_key';
    is $store->abi_key( $lin_abi, 'binary' ),      'linux-x86_64-bin',    'binary abi_key';
    #
    my $win_abi = Exotic::Store->detect_abi( os => 'MSWin32', arch => 'MSWin32-x64-multi-thread', crt => 'msvc', linkage => 'static' );
    is $win_abi, { os => 'windows', arch => 'x86_64', crt => 'msvc', linkage => 'static' }, 'windows ABI normalized';
    is $store->abi_key( $win_abi, 'library' ), 'windows-x86_64-static', 'windows static abi_key';
};
subtest 'Digest determinism & sensitivity' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root => $tmp );
    my $abi   = Exotic::Store->detect_abi( os => 'linux', arch => 'x86_64', crt => 'gnu', linkage => 'shared' );
    #
    my $d1 = $store->compute_digest(
        name         => 'zlib',
        version      => '1.3.1',
        recipe_hash  => 'abc123',
        abi          => $abi,
        options      => { shared => true, asm => false, jobs => '1' },
        dependencies => [ 'depA-111', 'depB-222' ]
    );
    my $d2 = $store->compute_digest(
        name         => 'zlib',
        version      => '1.3.1',
        recipe_hash  => 'abc123',
        abi          => $abi,
        options      => { jobs => '1', asm => false, shared => true },    # different key order
        dependencies => [ 'depB-222', 'depA-111' ],                       # different dep order
    );
    like $d1, qr/\A[0-9a-f]{64}\z/, 'SHA-256 hex digest';
    is $d1, $d2, 'key & dependency ordering produces identical digest';

    # Boolean vs string distinction in digest
    my $d_str = $store->compute_digest(
        name         => 'zlib',
        version      => '1.3.1',
        recipe_hash  => 'abc123',
        abi          => $abi,
        options      => { shared => '1', asm => false, jobs => '1' },
        dependencies => [ 'depA-111', 'depB-222' ]
    );
    isnt $d1, $d_str, 'boolean true hashes differently from string "1"';

    # Merkle dependency sensitivity
    my $d_dep = $store->compute_digest(
        name         => 'zlib',
        version      => '1.3.1',
        recipe_hash  => 'abc123',
        abi          => $abi,
        options      => { shared => true, asm => false, jobs => '1' },
        dependencies => [ 'depA-999', 'depB-222' ]
    );
    isnt $d1, $d_dep, 'changing dependency digest invalidates downstream digest';

    # Recipe hash sensitivity
    my $d_rec = $store->compute_digest(
        name         => 'zlib',
        version      => '1.3.1',
        recipe_hash  => 'def456',
        abi          => $abi,
        options      => { shared => true, asm => false, jobs => '1' },
        dependencies => [ 'depA-111', 'depB-222' ]
    );
    isnt $d1, $d_rec, 'changing recipe_hash invalidates digest';
};
subtest 'Path sanitization across OSes' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root => $tmp );
    my $abi   = Exotic::Store->detect_abi( os => 'windows', arch => 'x86_64', crt => 'msvc', linkage => 'shared' );
    #
    my $slot1 = $store->slot_dir( name => '@myorg/mylib', version => '1.0.0', abi => $abi );
    unlike $slot1, qr/\Q$tmp\E.*[<>:"|?*]/, 'Windows-unsafe chars stripped from scoped package slot';
    #
    my $slot2 = $store->slot_dir( name => 'zlib:x64-windows', version => '1.3.1', abi => $abi );
    like $slot2, qr/zlib_x64-windows/, 'colon in vcpkg triplet sanitized safely';
    #
    like dies { $store->slot_dir( name => '..', version => '1.0.0', abi => $abi ) }, qr/Unsafe/, 'rejects path traversal segment';
};
subtest 'Atomic staging, caching, force rebuild & rollback' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root => $tmp );
    my $abi   = Exotic::Store->detect_abi( os => 'linux', arch => 'x86_64', crt => 'gnu', linkage => 'shared' );
    #
    my $build_count = 0;
    my $r1          = $store->install(
        name    => 'zlib',
        version => '1.3.1',
        abi     => $abi,
        options => { shared => true },
        builder => sub ( $stage_dir, $final_prefix ) {
            $build_count++;
            my $inc = File::Spec->catdir( $stage_dir, 'include' );
            make_path($inc);
            open my $fh, '>', File::Spec->catfile( $inc, 'zlib.h' ) or die $!;
            print {$fh} "#define ZLIB_VERSION \"1.3.1\"\n";
            close $fh;
            return { include_dirs => [ File::Spec->catdir( $final_prefix, 'include' ) ], libs => ['z'] };
        }
    );
    #
    is $build_count, 1, 'builder ran once';
    ok $r1 isa Exotic::Receipt, 'install returned Receipt';
    is $r1->source,  'sandbox',             'receipt marked sandbox';
    is $r1->abi_key, 'linux-x86_64-shared', 'abi_key recorded';
    ok -f File::Spec->catfile( $r1->prefix, 'include', 'zlib.h' ), 'artifact committed to final slot';
    ok -f $store->receipt_path( $r1->prefix ),                     'receipt.json committed';

    # Cache hit skips builder
    my $r2 = $store->install(
        name    => 'zlib',
        version => '1.3.1',
        abi     => $abi,
        options => { shared => true },
        builder => sub { $build_count++; die "should not rebuild" }
    );
    is $build_count, 1,           'cached slot returned without rebuilding';
    is $r2->digest,  $r1->digest, 'same digest returned';

    # Force rebuild replaces slot cleanly
    my $r3 = $store->install(
        name    => 'zlib',
        version => '1.3.1',
        abi     => $abi,
        options => { shared => true },
        force   => true,
        builder => sub ( $stage_dir, $final_prefix ) {
            $build_count++;
            my $inc = File::Spec->catdir( $stage_dir, 'include' );
            make_path($inc);
            open my $fh, '>', File::Spec->catfile( $inc, 'zlib.h' ) or die $!;
            print {$fh} "#define ZLIB_REBUILT 1\n";
            close $fh;
            return { libs => ['z'] };
        }
    );
    is $build_count, 2, 'force => true rebuilt';
    open my $zfh, '<', File::Spec->catfile( $r3->prefix, 'include', 'zlib.h' ) or die $!;
    my $content = do { local $/; <$zfh> };
    close $zfh;
    like $content, qr/ZLIB_REBUILT/, 'new slot replaced old slot';

    # Failed build cleans up staging and does not pollute store
    like dies {
        $store->install(
            name    => 'broken',
            version => '0.1.0',
            abi     => $abi,
            builder => sub ( $stage_dir, $ ) {
                make_path( File::Spec->catdir( $stage_dir, 'junk' ) );
                die "compiler exploded\n";
            }
        );
    }, qr/compiler exploded/, 'failed build propagates error';
    #
    ok !$store->has( name => 'broken', version => '0.1.0', abi => $abi ), 'failed build not committed to store';
    ok !-d File::Spec->catdir( $tmp, 'broken' ),                          'no broken pkg dir created';
};
subtest 'Listing, digest prefix lookup, remove & prune_work' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root => $tmp );
    my $abi_s = Exotic::Store->detect_abi( os => 'linux', arch => 'x86_64', linkage => 'shared' );
    my $abi_a = Exotic::Store->detect_abi( os => 'linux', arch => 'x86_64', linkage => 'static' );
    #
    my $r_shared = $store->install( name => 'zlib', version => '1.3.1', abi  => $abi_s,   builder => sub { {} } );
    my $r_static = $store->install( name => 'zlib', version => '1.3.1', abi  => $abi_a,   builder => sub { {} } );
    my $r_other  = $store->install( name => '7zip', version => '24.08', kind => 'binary', abi     => $abi_s, builder => sub { {} } );
    #
    my @all = $store->list;
    is scalar(@all), 3, 'lists all 3 store slots';
    #
    my @zlibs = $store->list( name => 'zlib' );
    is scalar(@zlibs), 2, 'filters by name';
    #
    my $found = $store->find_by_digest( substr( $r_static->digest, 0, 8 ) );
    is $found->abi_key, 'linux-x86_64-static', 'find_by_digest resolves 8-char prefix';
    #
    ok $store->remove($r_other), 'removed 7zip slot';
    is scalar( $store->list ), 2, '2 slots remain after remove';
    #
    ok $store->prune_work,    'prune_work removes .work directory';
    ok !-d $store->work_root, '.work directory cleaned';
};
#
done_testing;
