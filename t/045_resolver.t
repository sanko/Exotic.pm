use v5.40;
use Test2::V0;
use experimental 'class';
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempdir);
#
use blib;
use Exotic::Build    ();
use Exotic::Fetch    ();
use Exotic::Probe    ();
use Exotic::Provider ();
use Exotic::Receipt  ();
use Exotic::Repo     ();
use Exotic::Resolver ();
use Exotic::Store    ();
#
my sub write_file ( $path, $content ) {
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh;
}
my sub make_env ($tmp) {
    my $store = Exotic::Store->new( root         => File::Spec->catdir( $tmp, 'store' ) );
    my $fetch = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ) );
    my $rdir  = File::Spec->catdir( $tmp, 'recipes' );
    make_path($rdir);
    #
    my $repo  = Exotic::Repo->new( cache_dir => File::Spec->catdir( $tmp, 'cache' ), local_dirs => [$rdir], use_default_paths => false );
    my $build = Exotic::Build->new( store => $store, fetch => $fetch );
    return ( $store, $fetch, $repo, $build, $rdir );
}
subtest '4-step resolution: host reuse vs exact-pin fallback vs explicit recipe::' => sub {
    my $tmp    = tempdir( CLEANUP => 1 );
    my $pc_dir = File::Spec->catdir( $tmp, 'sys_pc' );
    make_path($pc_dir);
    #
    write_file( File::Spec->catfile( $pc_dir, 'zlib.pc' ), <<'PC' );
prefix=/usr
Name: zlib
Version: 1.3.1
Libs: -L${prefix}/lib -lz
Cflags: -I${prefix}/include
PC
    #
    my ( $store, $fetch, $repo, $build, $rdir ) = make_env($tmp);
    write_file( File::Spec->catfile( $rdir, 'zlib.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name 'zlib';
driver 'custom';
version '1.3.1' => {};
version '1.2.11' => {};
on_install sub ($ctx) {
    $ctx->set_meta(libs => ['z']);
};
PERL
    #
    my $resolver = Exotic::Resolver->new(
        store         => $store,
        repo          => $repo,
        build         => $build,
        probe_factory => sub ( $abi, %o ) {
            Exotic::Probe->new(
                os                => $abi->{os},
                arch              => $abi->{arch},
                pkgconfig_dirs    => ( $abi->{os} eq Exotic::Store->detect_abi->{os} ? [$pc_dir] : [] ),
                use_default_paths => false
            );
        }
    );

    # Compatible inequality reuses host system .pc without building in store
    my $sys = $resolver->resolve('zlib@>=1.2');
    is $sys->source,                             'system', 'host install reused';
    is $sys->version,                            '1.3.1',  'host version 1.3.1';
    is scalar( $store->list( name => 'zlib' ) ), 0,        'store untouched';

    # Exact pin mismatch (1.2.11 != 1.3.1) falls through to sandbox build
    my $pinned = $resolver->resolve('zlib@1.2.11');
    is $pinned->source,  'sandbox', 'pinned mismatch fell through to sandbox build';
    is $pinned->version, '1.2.11',  'built 1.2.11 in sandbox';

    # Explicit recipe:: bypasses host probe even for 1.3.1
    my $forced_rec = $resolver->resolve('recipe::zlib@1.3.1');
    is $forced_rec->source,  'sandbox', 'recipe:: forced sandbox build';
    is $forced_rec->version, '1.3.1',   'built 1.3.1 in sandbox';
};
{

    class MockXrepo : isa(Exotic::Provider) {
        field $calls : param;
        method id ()             {'xrepo'}
        method available ()      {true}
        method supports_cross () {true}

        method info ( $spec, %o ) {
            push $calls->@*, [ 'xrepo:info', $spec->name ];
            Exotic::Receipt->new( name => $spec->name, version => '3.2.0', source => 'sandbox', provider => 'xrepo' );
        }

        method install ( $spec, %o ) {
            push $calls->@*, [ 'xrepo:install', $spec->name, $o{abi}{os} ];
            Exotic::Receipt->new( name => $spec->name, version => '3.2.0', source => 'sandbox', provider => 'xrepo' );
        }
    }
    #
    class MockApt : isa(Exotic::Provider) {
        field $calls : param;
        method id ()                 {'apt'}
        method is_system_mutating () {true}
        method available ()          {true}

        method info ( $spec, %o ) {
            push $calls->@*, [ 'apt:info', $spec->name ];
            Exotic::Receipt->new( name => $spec->name, version => '2.0.0', source => 'system', provider => 'apt' );
        }

        method install ( $spec, %o ) {
            push $calls->@*, [ 'apt:install', $spec->name ];
            Exotic::Receipt->new( name => $spec->name, version => '2.0.0', source => 'system', provider => 'apt' );
        }
    }
}
subtest 'Explicit provider:: routing & system mutation guard' => sub {
    my $tmp = tempdir( CLEANUP => 1 );
    my ( $store, $fetch, $repo, $build, $rdir ) = make_env($tmp);
    #
    my @calls;
    my $mock_xrepo = MockXrepo->new( calls => \@calls );
    my $mock_apt   = MockApt->new( calls => \@calls );
    #
    my $resolver = Exotic::Resolver->new(
        store             => $store,
        repo              => $repo,
        build             => $build,
        sandbox_providers => [qw(recipe xrepo)],
        providers         => { xrepo => $mock_xrepo, apt => $mock_apt },
        probe_factory     => sub ( $abi, %o ) { Exotic::Probe->new( use_default_paths => false ) }
    );
    #
    my $r_x = $resolver->resolve( 'xrepo::libsdl3', target => 'linux-x86_64' );
    is $r_x->provider, 'xrepo',                                 'xrepo:: routed to xrepo';
    is $calls[-1],     [ 'xrepo:install', 'libsdl3', 'linux' ], 'passed cross target ABI to xrepo';

    # Unqualified unknown package falls back to xrepo, NEVER apt
    @calls = ();
    my $r_u = $resolver->resolve('unknown_in_recipes');
    is $r_u->provider, 'xrepo', 'unqualified fell back to sandbox xrepo';
    ok !( grep { $_->[0] =~ /^apt:/ } @calls ), 'unqualified never touched mutating apt';

    # Explicit apt:: runs apt on host
    @calls = ();
    my $host = Exotic::Store->detect_abi;
    my $r_a  = $resolver->resolve( 'apt::somelib', abi => $host );
    is $r_a->provider, 'apt',                        'apt:: routed to apt';
    is $calls[-1],     [ 'apt:install', 'somelib' ], 'explicit apt:: ran apt install';
};
subtest 'DAG unification, tristate auto, host_abi vs target_abi & conflicts' => sub {
    my $tmp = tempdir( CLEANUP => 1 );
    my ( $store, $fetch, $repo, $build, $rdir ) = make_env($tmp);

    # Build tool (must resolve for host_abi!)
    write_file( File::Spec->catfile( $rdir, 'mytool.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name 'mytool'; kind 'binary'; driver 'custom';
version '1.0.0' => {};
on_install sub ($ctx) {
    $ctx->set_meta(env => { TOOL_OS => $ctx->os });
};
PERL

    # Shared library zlib
    write_file( File::Spec->catfile( $rdir, 'zlib.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name 'zlib'; kind 'library'; driver 'custom';
option 'shared' => (type => 'bool', default => true);
version '1.2.12' => {};
version '1.3.1'  => {};
on_install sub ($ctx) { $ctx->set_meta(libs => ['z']) };
PERL

    # Diamond nodes A and B requiring different but compatible zlib constraints
    write_file( File::Spec->catfile( $rdir, 'liba.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name 'liba'; kind 'library'; driver 'custom';
requires 'zlib@^1.2';
version '1.0.0' => {};
on_install sub ($ctx) { $ctx->set_meta(libs => ['a']) };
PERL
    #
    write_file( File::Spec->catfile( $rdir, 'libb.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name 'libb'; kind 'library'; driver 'custom';
requires 'zlib@>=1.3';
version '1.0.0' => {};
on_install sub ($ctx) { $ctx->set_meta(libs => ['b']) };
PERL

    # Root app with tristate 'auto' optional dep + requires_tool
    write_file( File::Spec->catfile( $rdir, 'app.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name 'app'; kind 'library'; driver 'custom';
option 'optdep' => (type => 'tristate', default => 'auto');
requires_tool 'mytool';
requires 'liba';
requires 'libb';
requires 'optdep', when => '+optdep';
version '2.0.0' => {};
on_install sub ($ctx) { $ctx->set_meta(libs => ['app']) };
PERL
    #
    my $resolver = Exotic::Resolver->new(
        store         => $store,
        repo          => $repo,
        build         => $build,
        probe_factory => sub ( $abi, %o ) { Exotic::Probe->new( use_default_paths => false ) }
    );
    #
    my $host = Exotic::Store->detect_abi;
    #
    # Non-mutating info() on cross target
    my $info = $resolver->info( 'app', target => 'linux-arm64', host_abi => $host );
    is $info->{version},         '2.0.0', 'info resolved version for cross target';
    is $info->{options}{optdep}, 'off',   'missing optional tristate resolved to off';
    is scalar( $store->list ),   0,       'info did not build anything';

    # Full cross-target resolve: zlib built ONCE at 1.3.1 for linux-arm64, mytool built for host!
    my $app_r = $resolver->resolve( 'app', target => 'linux-arm64', host_abi => $host );
    is [ $app_r->libs ], [ 'app', 'b', 'a', 'z' ], 'transitive closure libs in link order without optdep';
    #
    my @zlibs = $store->list( name => 'zlib' );
    is scalar(@zlibs),     1,                    'diamond DAG unified zlib into single build';
    is $zlibs[0]->version, '1.3.1',              'unified constraint picked 1.3.1';
    is $zlibs[0]->abi_key, 'linux-arm64-shared', 'zlib built for target linux-arm64';
    #
    my @tools = $store->list( name => 'mytool' );
    is scalar(@tools),     1,                                  'mytool built once';
    is $tools[0]->abi_key, $store->abi_key( $host, 'binary' ), 'requires_tool built for HOST ABI, not target';

    # Conflict detection
    write_file( File::Spec->catfile( $rdir, 'libc.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name 'libc'; kind 'library'; driver 'custom';
requires 'zlib[-shared]';
version '1.0.0' => {};
PERL
    write_file( File::Spec->catfile( $rdir, 'badapp.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name 'badapp'; kind 'library'; driver 'custom';
requires 'liba';
requires 'libc';
requires 'zlib[+shared]';
version '1.0.0' => {};
PERL
    #
    like dies { $resolver->resolve( 'badapp', target => 'linux-arm64' ) }, qr/Dependency conflict on 'zlib'/, 'detects +shared vs -shared conflict';

    # Cycle detection
    write_file( File::Spec->catfile( $rdir, 'cyca.pl' ), "use v5.40; use Exotic::Recipe; name 'cyca'; requires 'cycb'; version '1.0.0' => {};\n" );
    write_file( File::Spec->catfile( $rdir, 'cycb.pl' ), "use v5.40; use Exotic::Recipe; name 'cycb'; requires 'cyca'; version '1.0.0' => {};\n" );
    like dies { $resolver->resolve('cyca') }, qr/Circular dependency/, 'detects dependency cycle';
};
#
done_testing;
