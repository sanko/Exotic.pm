use v5.40;
use Test2::V0;
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempdir);
use feature 'class';
#
use blib;
use Exotic                      ();
use Exotic::Provider::Alien     ();
use Exotic::Provider::CmakeFind ();
use Exotic::Resolver            ();
use Exotic::Spec                ();
use Exotic::Store               ();
#
my sub write_file ( $path, $content ) {
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh;
}
subtest 'CmakeFind: pure-Perl *Config.cmake discovery & cross-sysroot isolation' => sub {
    my $sysroot = tempdir( CLEANUP => 1 );
    my $cm_dir  = File::Spec->catdir( $sysroot, 'usr', 'lib', 'aarch64-linux-gnu', 'cmake', 'OpenCV' );
    my $inc_dir = File::Spec->catdir( $sysroot, 'usr', 'include' );
    make_path( $cm_dir, $inc_dir );
    write_file( File::Spec->catfile( $cm_dir, 'OpenCVConfig.cmake' ),        "# OpenCV config\n" );
    write_file( File::Spec->catfile( $cm_dir, 'OpenCVConfigVersion.cmake' ), qq{set(PACKAGE_VERSION "4.9.0")\n} );
    my $cm = Exotic::Provider::CmakeFind->new( use_default_paths => true, use_cmake_cli => false );
    ok $cm->available,      'cmake discovery available';
    ok $cm->supports_cross, 'cmake discovery supports cross sysroots';
    my $lin_arm = Exotic::Store->parse_target('linux-arm64');
    my $r       = $cm->info( Exotic::Spec->parse('cmake::OpenCV@^4.5'), abi => $lin_arm, sysroot => $sysroot );
    ok defined($r), 'found OpenCV inside Linux arm64 sysroot';
    is $r->version,               '4.9.0',                                   'parsed PACKAGE_VERSION';
    is $r->provider,              'cmake',                                   'provider marked cmake';
    is $r->source,                'system',                                  'source marked system';
    is [ $r->cmake_prefix_dirs ], [ File::Spec->catdir( $sysroot, 'usr' ) ], 'captured cmake_prefix_dirs';
    is [ $r->include_dirs ],      [$inc_dir],                                'captured include_dirs';
    ok !defined( $cm->info( Exotic::Spec->parse('cmake::OpenCV@>=5.0'), abi => $lin_arm, sysroot => $sysroot ) ), 'rejects incompatible version';
    ok !defined( $cm->info( Exotic::Spec->parse('cmake::OpenCV'), abi => $lin_arm ) ), 'cross target without sysroot does not leak host packages';
    like dies { $cm->install( Exotic::Spec->parse('cmake::MissingPkg'), abi => $lin_arm, sysroot => $sysroot ) }, qr/not found via cmake discovery/,
        'install fails cleanly on missing package';
};
subtest 'CmakeFind: lowercase *-config.cmake & cmake --find-package CLI fallback' => sub {
    my $tmp    = tempdir( CLEANUP => 1 );
    my $cm_dir = File::Spec->catdir( $tmp, 'lib', 'cmake', 'fmt' );
    make_path($cm_dir);
    write_file( File::Spec->catfile( $cm_dir, 'fmt-config.cmake' ),         "# fmt\n" );
    write_file( File::Spec->catfile( $cm_dir, 'fmt-config-version.cmake' ), qq{set(PACKAGE_VERSION "11.0.2")\n} );
    my $cm = Exotic::Provider::CmakeFind->new( prefix_dirs => [$tmp], use_default_paths => false, use_cmake_cli => false );
    my $r  = $cm->info( Exotic::Spec->parse('cmake::fmt@11.0.2') );
    ok defined($r) && $r->version eq '11.0.2', 'found lowercase fmt-config.cmake';

    # Mock cmake --find-package fallback
    my $cli_cm = Exotic::Provider::CmakeFind->new(
        use_default_paths => false,
        use_cmake_cli     => true,
        bin_path          => 'mock-cmake',
        cmd_runner        => sub ( $mode, $cmd ) {
            my $s = join( ' ', @$cmd );
            return ( '-I/opt/threads/include -D_REENTRANT', 0 ) if $s =~ /MODE=COMPILE/;
            return ( '-L/opt/threads/lib -lpthread',        0 ) if $s =~ /MODE=LINK/;
            return ( '',                                    1 );
        }
    );
    my $host = Exotic::Store->detect_abi;
    my $tr   = $cli_cm->info( Exotic::Spec->parse('cmake::Threads'), abi => $host );
    ok defined($tr), 'cmake --find-package CLI fallback resolved';
    is [ $tr->include_dirs ], [ File::Spec->canonpath('/opt/threads/include') ], 'parsed -I flag';
    is [ $tr->defines ],      ['_REENTRANT'],                                    'parsed -D flag';
    is [ $tr->libs ],         ['pthread'],                                       'parsed -l flag';
};
subtest 'Alien: Alien::Base bridge & version check' => sub {

    # Register mock Alien::MockLib in %INC without needing external CPAN modules
    {

        package Alien::MockLib;
        sub version      ($c) {'2.4.1'}
        sub install_type ($c) {'share'}
        sub dist_dir     ($c) {'/alien/share/MockLib'}
        sub cflags       ($c) {'-I"/alien/share/MockLib/include" -DMOCK_SHARED=1'}
        sub libs         ($c) {'-L/alien/share/MockLib/lib -lmock'}
        sub dynamic_libs ($c) { ('/alien/share/MockLib/lib/libmock.so') }
        sub bin_dir      ($c) { ('/alien/share/MockLib/bin') }
    }
    $INC{'Alien/MockLib.pm'} = __FILE__;
    my $alien = Exotic::Provider::Alien->new;
    ok $alien->available,           'alien provider available';
    ok !$alien->is_system_mutating, 'alien is read-only';
    my $r = $alien->info( Exotic::Spec->parse('alien::MockLib@^2.0') );
    ok defined($r), 'resolved Alien::MockLib';
    is $r->provider,         'alien',                                                   'provider marked alien';
    is $r->source,           'sandbox',                                                 'share install_type mapped to sandbox';
    is $r->version,          '2.4.1',                                                   'extracted library version';
    is [ $r->include_dirs ], [ File::Spec->canonpath('/alien/share/MockLib/include') ], 'parsed cflags -I';
    is [ $r->defines ],      ['MOCK_SHARED=1'],                                         'parsed cflags -D';
    is [ $r->libs ],         ['mock'],                                                  'parsed libs -l';
    is [ $r->ffi_libs ],     ['/alien/share/MockLib/lib/libmock.so'],                   'captured dynamic_libs for FFI';
    is [ $r->bin_dirs ],     ['/alien/share/MockLib/bin'],                              'captured bin_dir';
    ok !defined( $alien->info( Exotic::Spec->parse('alien::MockLib@>=3.0') ) ),         'rejects unsatisfied version constraint';
    ok !defined( $alien->info( Exotic::Spec->parse('alien::MissingNonExistent999') ) ), 'missing Alien module returns undef cleanly';
};
subtest 'Resolver integration for cmake:: and alien::' => sub {
    my $res = Exotic::Resolver->new( store => Exotic::Store->new( root => tempdir( CLEANUP => 1 ) ) );
    ok $res->get_provider('cmake') isa Exotic::Provider::CmakeFind, 'Resolver maps cmake::';
    ok $res->get_provider('alien') isa Exotic::Provider::Alien,     'Resolver maps alien::';
    ok scalar( grep { $_->{id} eq 'cmake' } Exotic->providers ),    'Exotic->providers lists cmake';
    ok scalar( grep { $_->{id} eq 'alien' } Exotic->providers ),    'Exotic->providers lists alien';
};
subtest 'Alien::search via local @INC and MetaCPAN FastAPI mock' => sub {
    require JSON::PP;
    my $mock_http = bless {}, 'MockMetaCPANHTTP';
    {

        package MockMetaCPANHTTP;

        sub get ( $s, $url, $o ) {
            return {
                success => 1,
                status  => 200,
                content => JSON::PP::encode_json(
                    {   hits => {
                            hits => [
                                { _source => { distribution => 'Alien-zlib',  version => '0.01', abstract => 'Find or build zlib' } },
                                { _source => { distribution => 'Alien-PCRE2', version => '0.19', abstract => 'Find or build PCRE2' } },
                                { _source => { distribution => 'Alien-SDL2',  version => '1.07', abstract => 'Find or build SDL2' } }
                            ]
                        }
                    }
                )
            };
        }
    }
    my $alien     = Exotic::Provider::Alien->new( http_client => $mock_http, include_inc => false );
    my @pcre_hits = $alien->search('pcr*');
    is [ map { $_->{name} } @pcre_hits ], ['PCRE2'],  'glob search pcr* matched Alien-PCRE2';
    is $pcre_hits[0]{version},            '0.19',     'extracted MetaCPAN version';
    is $pcre_hits[0]{repo},               'metacpan', 'tagged metacpan';
    my @zlib_hits = $alien->search('zlib');
    is [ map { $_->{name} } @zlib_hits ], ['zlib'], 'substring search matched Alien-zlib';

    # CLI integration: `exotic search alien::pcr*`
    my $res = Exotic::Resolver->new( store => tempdir( CLEANUP => 1 ), providers => { alien => $alien } );
    Exotic->set_resolver($res);
    my @groups = $res->search( ['alien::pcr*'] );
    is $groups[0]{results}[0]{name}, 'PCRE2', 'resolver search alien::pcr* routed to Alien::search';
    Exotic->reset_resolver;
};
#
done_testing;
