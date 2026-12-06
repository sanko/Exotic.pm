use v5.40;
use Test2::V0;
use File::Path       qw(make_path);
use File::Spec       ();
use File::Temp       qw(tempdir);
use Exotic           ();
use Exotic::CLI      ();
use Exotic::Provider ();
use Exotic::Repo     ();
use Exotic::Resolver ();
use Exotic::Store    ();
my sub write_file ( $path, $content ) {
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh;
}
{
    use experimental 'class';

    class MockVcpkgSearch : isa(Exotic::Provider) {
        method id ()        {'vcpkg'}
        method available () {true}

        method search ( $q, %o ) {
            return (
                { name => 'pcre',  version => '8.45',  description => 'Perl Compatible Regular Expressions', provider => 'vcpkg', repo => 'vcpkg' },
                { name => 'pcre2', version => '10.44', description => 'PCRE2 library',                       provider => 'vcpkg', repo => 'vcpkg' }
            ) if $q =~ /pcr/;
            return ();
        }
    }

    class MockXrepoSearch : isa(Exotic::Provider) {
        method id ()        {'xrepo'}
        method available () {true}

        method search ( $q, %o ) {
            return (
                {   name        => 'pcre2',
                    version     => '10.47',
                    description => 'A Perl Compatible Regular Expressions Library',
                    provider    => 'xrepo',
                    repo        => 'xmake-repo'
                }
            ) if $q =~ /pcr/;
            return ();
        }
    }
}
subtest 'Glob search, multi-query search, provider::search & rich installed info' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $rdir  = File::Spec->catdir( $tmp, 'recipes' );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    make_path($rdir);
    write_file( File::Spec->catfile( $rdir, 'zlib.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name        'zlib';
description 'A massively spiffy compression library';
homepage    'https://zlib.net';
license     'Zlib';
driver      'custom';
option 'shared' => (type => 'bool', default => true, desc => 'Build shared library');
extsources  'pkgconfig::zlib', 'cmake::ZLIB';
version '1.3.1' => { url => 'https://example.test/zlib-1.3.1.tar.gz', sha256 => 'abc' };
PERL
    write_file( File::Spec->catfile( $rdir, 'zlib-ng.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name 'zlib-ng';
description 'zlib replacement';
version '2.2.0' => {};
PERL
    my $repo
        = Exotic::Repo->new( cache_dir => File::Spec->catdir( $tmp, 'cache' ), local_dirs => [$rdir], use_default_paths => false, offline => false );
    my $resolver
        = Exotic::Resolver->new( store => $store, repo => $repo, providers => { vcpkg => MockVcpkgSearch->new, xrepo => MockXrepoSearch->new } );
    Exotic->set_resolver($resolver);
    my sub run_cli (@argv) {
        my ( $out, $err ) = ( '', '' );
        open my $ofh, '>', \$out or die $!;
        open my $efh, '>', \$err or die $!;
        my $rc = Exotic::CLI->new( out => $ofh, err => $efh )->run(@argv);
        close $ofh;
        close $efh;
        return ( $rc, $out, $err );
    }

    # 1. Multi-query + glob `pcr*` falling back to xrepo + local `zlib*`
    my ( $rc1, $o1, $e1 ) = run_cli( 'search', 'zlib', 'pcr*' );
    is $rc1, 0, "multi-query search exited 0 ($e1)";
    like $o1, qr/zlib-1\.3\.1: A massively spiffy/, 'printed local zlib description & version';
    like $o1, qr/zlib-ng-2\.2\.0/,                  'matched zlib-ng too';
    like $o1, qr/pcr\*:/,                           'printed pcr* group';
    like $o1, qr/pcre2-10\.47:.*\(in xmake-repo\)/, 'glob pcr* matched provider xrepo';

    # 2. Explicit provider::search (vcpkg::pcre and xmake::pcre alias)
    my ( $rc2, $o2 ) = run_cli( 'search', 'vcpkg::pcre' );
    is $rc2, 0, 'vcpkg::pcre search exited 0';
    like $o2, qr/pcre-8\.45:.*\(in vcpkg\)/, 'vcpkg:: search returned vcpkg hits';
    my ( $rc3, $o3 ) = run_cli( 'search', 'xmake::pcre' );
    is $rc3, 0, 'xmake::pcre alias search exited 0';
    like $o3, qr/pcre2-10\.47/, 'xmake:: alias routed to xrepo';

    # 3. Rich info even AFTER package is installed in store
    $store->install(
        name        => 'zlib',
        version     => '1.3.1',
        recipe_hash => $repo->load('zlib')->recipe_hash,
        options     => { shared => true, build_type => 'Release' },
        builder     => sub { { libs => ['z'] } }
    );
    my ( $rc4, $o4 ) = run_cli( 'info', 'zlib' );
    is $rc4, 0, 'info on installed zlib exited 0';
    like $o4, qr/installed:\s+yes/,                      'shows installed: yes';
    like $o4, qr/description:\s+A massively spiffy/,     'retained recipe description after install';
    like $o4, qr/homepage:\s+https:\/\/zlib\.net/,       'retained recipe homepage';
    like $o4, qr/license:\s+Zlib/,                       'retained recipe license';
    like $o4, qr/installdir:\s+/,                        'shows store installdir';
    like $o4, qr/urls:\s+https:\/\/example\.test\/zlib/, 'shows source URL';
    like $o4, qr/shared:\s+true - Build shared library/, 'shows config schema description';
    like $o4, qr/extsources:\s+pkgconfig::zlib/,         'shows extsources';
    Exotic->reset_resolver;
};
done_testing;
