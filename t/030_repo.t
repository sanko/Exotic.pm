use v5.40;
use Test2::V0 -no_srand => true;
use File::Path qw[make_path];
use File::Spec ();
use File::Temp qw[tempdir];
#
use blib;
use Exotic::Repo ();
#
my sub write_text ( $path, $content ) {
    open my $fh, '>:raw', $path or die "Cannot write '$path': $!";
    print {$fh} $content;
    close $fh;
}
subtest 'Sharding rules & traversal guards' => sub {
    my $tmp  = tempdir( CLEANUP => 1 );
    my $repo = Exotic::Repo->new( cache_dir => $tmp, use_default_paths => false );
    #
    is $repo->shard_for('7zip'),        '7', 'digit shard';
    is $repo->shard_for('libsdl3'),     'l', 'lowercase letter shard';
    is $repo->shard_for('ImageMagick'), 'i', 'mixed-case lowercased';
    is $repo->shard_for('_private'),    '_', 'non-alnum maps to _';
    #
    my $lib_sharded = Exotic::Repo->new( cache_dir => $tmp, use_default_paths => false, lib_shard => true );
    is $lib_sharded->shard_for('libsdl3'), 'lib', 'optional lib* shard';
    is $lib_sharded->shard_for('lib'),     'l',   'exact "lib" stays in l';
    #
    like dies { $repo->shard_for('../etc/passwd') }, qr/Invalid package name/, 'rejects traversal';
    like dies { $repo->shard_for('a/b') },           qr/Invalid package name/, 'rejects slash';
};
subtest 'Local overrides, flat fallback, search & safe listing' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $cache = File::Spec->catdir( $tmp, 'cache' );
    my $loc1  = File::Spec->catdir( $tmp, 'local_override' );
    my $loc2  = File::Spec->catdir( $tmp, 'local_base' );
    #
    make_path( File::Spec->catdir( $loc1, '7' ), File::Spec->catdir( $loc2, '7' ), File::Spec->catdir( $loc2, 'l' ) );

    # Override 7zip in loc1
    write_text( File::Spec->catfile( $loc1, '7', '7zip.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name '7zip';
version '24.08' => { url => 'https://example.com/override-7zip.tar.gz', sha256 => 'ovr' };
PERL

    # Base 7zip in loc2 (should be shadowed)
    write_text( File::Spec->catfile( $loc2, '7', '7zip.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name '7zip';
version '23.00' => { url => 'https://example.com/base-7zip.tar.gz', sha256 => 'base' };
PERL

    # Flat recipe in loc1
    write_text( File::Spec->catfile( $loc1, 'mytest.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name 'mytest';
version '0.1.0' => { url => 'https://example.com/mytest.tar.gz', sha256 => 'mt' };
PERL

    # Poisoned recipe with syntax/runtime error at load time -> list_names/search must NOT execute it
    write_text( File::Spec->catfile( $loc2, 'l', 'libsdl3.pl' ), "die 'must not execute during search';\n" );
    #
    my $repo = Exotic::Repo->new( cache_dir => $cache, local_dirs => [ $loc1, $loc2 ], use_default_paths => false );
    #
    my $r = $repo->load('7zip');
    ok defined($r), 'loaded 7zip from local override';
    is [ $r->declared_versions ], ['24.08'], 'local override shadowed lower-priority dir';
    #
    my $flat = $repo->load('mytest');
    ok defined($flat), 'loaded flat fallback recipe';
    is $flat->name, 'mytest', 'flat recipe name';
    #
    is [ $repo->list_names ],     [ '7zip', 'libsdl3', 'mytest' ], 'list_names scanned without executing recipes';
    is [ $repo->search('sdl') ],  ['libsdl3'],                     'search matched substring';
    is [ $repo->search(qr/^7/) ], ['7zip'],                        'search matched regex';
};
subtest 'Repo config persistence (add_repo / save_repos / load_repos / remove_repo)' => sub {
    my $tmp = tempdir( CLEANUP => 1 );
    my $r1  = Exotic::Repo->new( cache_dir => $tmp, use_default_paths => false );
    #
    $r1->add_repo( name => 'official', url => 'https://example.com/official.git', branch  => 'main' );
    $r1->add_repo( name => 'custom',   url => 'https://example.com/custom.git',   prepend => true );
    $r1->save_repos;
    ok -f $r1->repos_config_path, 'repos.json written';
    #
    my $r2 = Exotic::Repo->new( cache_dir => $tmp, use_default_paths => false );
    is [ map { $_->{name} } $r2->list_repos ], [ 'custom', 'official' ], 'repos.json auto-loaded with order preserved';
    #
    ok $r2->remove_repo('custom'), 'removed custom repo';
    is [ map { $_->{name} } $r2->list_repos ], ['official'], 'only official remains';
};
subtest 'Git shallow clone & fast-forward update (local upstream)' => sub {
    my $probe_git = Exotic::Repo->new( use_default_paths => false );
    my $has_git
        = grep { -x File::Spec->catfile( $_, $^O eq 'MSWin32' ? 'git.exe' : 'git' ) } split( ( $^O eq 'MSWin32' ? qr/;/ : qr/:/ ), $ENV{PATH} // '' );
    #
SKIP: {
        skip 'git binary not found on PATH', 6 unless $has_git;
        #
        my $tmp      = tempdir( CLEANUP => 1 );
        my $upstream = File::Spec->catdir( $tmp, 'upstream' );
        my $cache    = File::Spec->catdir( $tmp, 'cache' );
        make_path( File::Spec->catdir( $upstream, 'recipes', '7' ) );
        #
        write_text( File::Spec->catfile( $upstream, 'recipes', '7', '7zip.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name '7zip';
version '24.08' => { url => 'https://example.com/7zip.tar.gz', sha256 => 's1' };
PERL
        #
        my @git_id = ( '-c', 'user.name=ExoticTest', '-c', 'user.email=test@example.com' );
        ok system( 'git', '-C', $upstream, 'init', '--quiet', '-b', 'main' ) == 0 || system( 'git', '-C', $upstream, 'init', '--quiet' ) == 0,
            'initialized upstream git repo';

        # Ensure branch is named 'main' even on older git defaults
        system( 'git', '-C', $upstream, 'symbolic-ref', 'HEAD', 'refs/heads/main' );
        ok system( 'git', '-C', $upstream, 'add', '.' ) == 0, 'staged 7zip';
        ok system( 'git', @git_id, '-C', $upstream, 'commit', '--quiet', '-m', 'add 7zip' ) == 0, 'committed 7zip';

        # Convert path to file:// URL so --depth=1 exercises real shallow transport
        ( my $uri_path = $upstream ) =~ s{\\}{/}g;
        my $file_url = $uri_path =~ m{\A/} ? "file://$uri_path" : "file:///$uri_path";
        #
        my $repo = Exotic::Repo->new(
            cache_dir         => $cache,
            local_dirs        => [],
            use_default_paths => false,
            repos             => [ { name => 'upstream', url => $file_url, branch => 'main' } ]
        );
        #
        $repo->update;
        my $r = $repo->load('7zip');
        ok defined($r) && $r->name eq '7zip', 'loaded 7zip from shallow-cloned repo';

        # Push another recipe upstream and pull via update()
        make_path( File::Spec->catdir( $upstream, 'recipes', 'n' ) );
        write_text( File::Spec->catfile( $upstream, 'recipes', 'n', 'ninja.pl' ), <<'PERL' );
use v5.40;
use Exotic::Recipe;
name 'ninja';
version '1.12.1' => { url => 'https://example.com/ninja.zip', sha256 => 'n1' };
PERL
        system( 'git', '-C', $upstream, 'add', '.' );
        system( 'git', @git_id, '-C', $upstream, 'commit', '--quiet', '-m', 'add ninja' );
        #
        $repo->update;
        my $n = $repo->load('ninja');
        ok defined($n) && $n->name eq 'ninja', 'update() pulled new recipe';
    }
};
subtest 'Raw HTTPS fallback when git is unavailable' => sub {
    my $tmp       = tempdir( CLEANUP => 1 );
    my $mock_http = bless {}, 'LocalMockHTTP';
    {

        package LocalMockHTTP;

        sub get ( $self, $url ) {
            if ( $url eq 'https://raw.example.test/recipes/n/ninja.pl' ) {
                return {
                    success => 1,
                    content =>
                        "use v5.40;\nuse Exotic::Recipe;\nname 'ninja';\nversion '1.12.1' => { url => 'https://example.com/ninja.zip', sha256 => 'n1' };\n"
                };
            }
            return { success => 0, status => 404 };
        }
    }
    #
    my $repo = Exotic::Repo->new(
        cache_dir         => $tmp,
        local_dirs        => [],
        use_default_paths => false,
        git_bin           => '',
        http_client       => $mock_http,
        repos             => [ { name => 'remote', raw_url => 'https://raw.example.test/recipes' } ]
    );
    #
    my $ninja = $repo->load('ninja');
    ok defined($ninja), 'fetched recipe via raw HTTPS fallback';
    is $ninja->name, 'ninja', 'loaded fetched recipe';
    ok -f File::Spec->catfile( $tmp, 'raw', 'remote', 'n', 'ninja.pl' ), 'cached fetched recipe locally';
    #
    ok !defined( $repo->load('missing_pkg') ), '404 returns undef';
};
#
done_testing;
