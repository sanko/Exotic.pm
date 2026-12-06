use v5.40;
use Test2::V0 -no_srand => true;
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempdir);
use JSON::PP   qw(decode_json);
use blib;
use Exotic           ();
use Exotic::Build    ();
use Exotic::CLI      ();
use Exotic::Fetch    ();
use Exotic::Probe    ();
use Exotic::Recipe   ();
use Exotic::Repo     ();
use Exotic::Resolver ();
use Exotic::Spec     ();
use Exotic::Store    ();
my sub write_file ( $path, $content ) {
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh;
}
subtest 'Exotic::Spec: component syntax (pcre2/8, pcre2/posix, [components=...])' => sub {
    my $s1 = Exotic::Spec->parse('pcre2/8');
    is $s1->name,           'pcre2', 'name parsed without component';
    is [ $s1->components ], ['8'],   'captured component 8';
    ok $s1->has_components, 'has_components true';
    is $s1->to_string, 'pcre2/8', 'round-trip to_string';
    my $s2 = Exotic::Spec->parse('recipe::pcre2/8,posix@^10.40[+shared]');
    is $s2->provider,       'recipe',         'provider parsed';
    is $s2->name,           'pcre2',          'package name';
    is [ $s2->components ], [ '8', 'posix' ], 'multiple components parsed';
    ok $s2->option('shared'), 'option parsed';
    is $s2->to_string, 'recipe::pcre2/8,posix@^10.40[+shared]', 'canonical spec string';
    my $s3 = Exotic::Spec->parse('pcre2[components="8,16"]');
    is $s3->name,           'pcre2',       'name from option syntax';
    is [ $s3->components ], [ '8', '16' ], 'components extracted from option';

    # Scoped package and github owner/repo must NOT be split
    my $s_gh = Exotic::Spec->parse('github::sharkdp/fd');
    is $s_gh->name, 'sharkdp/fd', 'github owner/repo not split';
    ok !$s_gh->has_components, 'no components on github repo';
    my $s_scope = Exotic::Spec->parse('@myorg/mylib');
    is $s_scope->name, '@myorg/mylib', 'scoped package not split';
};
subtest 'Multi-component recipe: single build in store, projected component receipts' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $rdir  = File::Spec->catdir( $tmp, 'recipes' );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    make_path($rdir);
    write_file( File::Spec->catfile( $rdir, 'pcre2.pl' ), <<'PERL' );
use v5.40;
use File::Path qw(make_path);
use File::Spec ();
use Exotic::Recipe;

name        'pcre2';
kind        'library';
driver      'custom';
description 'Perl Compatible Regular Expressions 2';
version '10.44' => {};

component '8' => (
    links   => ['pcre2-8'],
    defines => ['PCRE2_CODE_UNIT_WIDTH=8'],
    desc    => '8-bit character library',
);

component '16' => (
    links   => ['pcre2-16'],
    defines => ['PCRE2_CODE_UNIT_WIDTH=16'],
);

component 'posix' => (
    links    => ['pcre2-posix'],
    requires => ['8'], # posix depends on 8-bit library!
    desc     => 'POSIX wrapper library',
);

default_components '8';

on_install sub ($ctx) {
    my $inc = File::Spec->catdir($ctx->stage_dir, 'include');
    my $lib = File::Spec->catdir($ctx->stage_dir, 'lib');
    make_path($inc, $lib);

    open my $hfh, '>', File::Spec->catfile($inc, 'pcre2.h') or die $!;
    print {$hfh} "#define PCRE2 1\n";
    close $hfh;

    for my $l (qw(libpcre2-8.a libpcre2-16.a libpcre2-posix.a)) {
        open my $lfh, '>', File::Spec->catfile($lib, $l) or die $!;
        print {$lfh} 'stub';
        close $lfh;
    }
};
PERL
    my $repo
        = Exotic::Repo->new( cache_dir => File::Spec->catdir( $tmp, 'cache' ), local_dirs => [$rdir], use_default_paths => false, offline => true );
    my $resolver = Exotic::Resolver->new(
        store         => $store,
        repo          => $repo,
        build         => Exotic::Build->new( store => $store, fetch => Exotic::Fetch->new( download_dir => $tmp ) ),
        probe_factory => sub ( $abi, %o ) { Exotic::Probe->new( use_default_paths => false ) }
    );
    Exotic->set_resolver($resolver);

    # Default request resolves default component '8'
    my $r_def = Exotic->ensure('pcre2');
    is [ $r_def->libs ],                          ['pcre2-8'],                 'default component projected pcre2-8 link';
    is [ $r_def->defines ],                       ['PCRE2_CODE_UNIT_WIDTH=8'], 'default component projected 8-bit define';
    is scalar( $store->list( name => 'pcre2' ) ), 1,                           'package built ONCE in store';

    # Component 'posix' pulls closure ('posix' + '8') without rebuilding!
    my $r_posix = Exotic->ensure('pcre2/posix');
    is [ $r_posix->libs ],                        [ 'pcre2-posix', 'pcre2-8' ], 'posix component pulls closure links';
    is [ $r_posix->defines ],                     ['PCRE2_CODE_UNIT_WIDTH=8'],  'posix component inherited 8-bit define';
    is scalar( $store->list( name => 'pcre2' ) ), 1,                            'still exactly 1 build in store (shared slot)';

    # CLI fetch & info parity
    my sub run_cli (@argv) {
        my ( $out, $err ) = ( '', '' );
        open my $ofh, '>', \$out or die $!;
        open my $efh, '>', \$err or die $!;
        my $rc = Exotic::CLI->new( out => $ofh, err => $efh )->run(@argv);
        close $ofh;
        close $efh;
        return ( $rc, $out, $err );
    }
    my ( $rc_i, $o_i ) = run_cli( 'info', 'pcre2' );
    is $rc_i, 0, 'info exited 0';
    like $o_i, qr/components:\s+8, 16, posix \(default: 8\)/, 'info documents components and default';
    my ( $rc_f, $o_f ) = run_cli( 'fetch', '--json', 'pcre2/posix' );
    is $rc_f, 0, 'fetch --json exited 0';
    my $fj = decode_json($o_f);
    is $fj->{links},   [ 'pcre2-posix', 'pcre2-8' ], 'fetch JSON links has posix closure';
    is $fj->{defines}, ['PCRE2_CODE_UNIT_WIDTH=8'],  'fetch JSON defines has component define';
    my ( $rc_l, $o_l ) = run_cli( 'fetch', '--libs', 'pcre2/16' );
    is $rc_l, 0, 'fetch --libs exited 0';
    like $o_l, qr/-lpcre2-16/, 'fetch --libs output component 16 link flag';
    Exotic->reset_resolver;
};
done_testing;
