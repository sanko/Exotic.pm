use v5.40;
use Test2::V0;
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempdir);
use blib;
use Exotic::Fetch  ();
use Exotic::Recipe ();
my sub write_file ( $path, $content ) {
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh;
}
my sub to_file_uri ($path) {
    ( my $p = $path ) =~ s{\\}{/}g;
    return $p =~ m{\A/} ? "file://$p" : "file:///$p";
}
subtest 'Git URL classification' => sub {
    my $fetch = Exotic::Fetch->new( download_dir => tempdir( CLEANUP => 1 ) );
    ok $fetch->is_git_url('git://github.com/libsdl-org/SDL.git'),                   'git:// detected';
    ok $fetch->is_git_url('git+https://github.com/fmtlib/fmt.git'),                 'git+https:// detected';
    ok $fetch->is_git_url('https://github.com/ninja-build/ninja.git'),              'https .git detected';
    ok $fetch->is_git_url('git@github.com:madler/zlib.git'),                        'ssh scp-style detected';
    ok !$fetch->is_git_url('https://github.com/madler/zlib/archive/v1.3.1.tar.gz'), 'tarball URL is not git';
    ok !$fetch->is_git_url('https://example.com/downloads/package.zip'),            'zip URL is not git';
};
subtest 'github recipe helper & automatic release/tag expansion' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $rpath = File::Spec->catfile( $tmp, 'mygh.pl' );
    write_file( $rpath, <<'PERL' );
use v5.40; use Exotic::Recipe;

name   'mygh';
github 'libsdl-org/SDL';
driver 'cmake';

# Default tag => v3.2.0, expands to GitHub release asset URL
version '3.2.0' => {
    release => 'SDL3-3.2.0.tar.gz',
    sha256  => 'abc123',
};

# Source archive tarball from tag
version '3.1.8' => {
    tag    => 'release-3.1.8',
    sha256 => 'def456',
};
PERL
    my $recipe = Exotic::Recipe->load_file($rpath);
    is $recipe->github,   'libsdl-org/SDL',                        'github repo set';
    is $recipe->homepage, 'https://github.com/libsdl-org/SDL',     'homepage defaulted to GitHub repo';
    is $recipe->git_url,  'https://github.com/libsdl-org/SDL.git', 'git_url defaulted to GitHub clone URL';
    my $res320 = $recipe->resolve( spec => 'mygh@3.2.0' );
    is $res320->source->{url}, 'https://github.com/libsdl-org/SDL/releases/download/v3.2.0/SDL3-3.2.0.tar.gz',
        'expanded GitHub release asset download URL';
    my $res318 = $recipe->resolve( spec => 'mygh@3.1.8' );
    is $res318->source->{url}, 'https://github.com/libsdl-org/SDL/archive/refs/tags/release-3.1.8.tar.gz',
        'expanded GitHub source archive tarball URL';
    is $res318->source->{strip_components}, 1, 'github tag archive defaults strip_components => 1';
};
subtest 'checkout_git: local repository shallow clone, HEAD sha & tag checkout' => sub {
    my $has_git
        = grep { -x File::Spec->catfile( $_, $^O eq 'MSWin32' ? 'git.exe' : 'git' ) } split( ( $^O eq 'MSWin32' ? qr/;/ : qr/:/ ), $ENV{PATH} // '' );
SKIP: {
        skip 'git binary not found on PATH', 5 unless $has_git;
        my $tmp      = tempdir( CLEANUP => 1 );
        my $upstream = File::Spec->catdir( $tmp, 'upstream' );
        make_path($upstream);
        write_file( File::Spec->catfile( $upstream, 'README.md' ), "# upstream\n" );
        my @git_id = ( '-c', 'user.name=Exotic', '-c', 'user.email=exotic@example.com' );
        system( 'git', '-C', $upstream, 'init', '--quiet', '-b', 'main' ) == 0 || system( 'git', '-C', $upstream, 'init', '--quiet' ) == 0 or die $!;
        system( 'git', '-C', $upstream, 'symbolic-ref', 'HEAD', 'refs/heads/main' );
        system( 'git', '-C', $upstream, 'add', '.' ) == 0                                     or die $!;
        system( 'git', @git_id, '-C', $upstream, 'commit', '--quiet', '-m', 'commit-1' ) == 0 or die $!;
        system( 'git', '-C', $upstream, 'tag', 'v1.0' ) == 0                                  or die $!;

        # Commit 2 on main
        write_file( File::Spec->catfile( $upstream, 'README.md' ), "# upstream v2\n" );
        system( 'git', '-C', $upstream, 'add', '.' ) == 0 or die $!;
        system( 'git', @git_id, '-C', $upstream, 'commit', '--quiet', '-m', 'commit-2' ) == 0 or die $!;
        my $upstream_uri = to_file_uri($upstream);
        my $fetch        = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ) );

        # 1. Clone main
        my $dest_main = File::Spec->catdir( $tmp, 'clone_main' );
        my $sha_main  = $fetch->checkout_git( $upstream_uri, $dest_main, depth => 1 );
        ok defined($sha_main) && length($sha_main) == 40,     'checked out main and resolved 40-char SHA';
        ok -f File::Spec->catfile( $dest_main, 'README.md' ), 'source file checked out';

        # 2. Clone specific tag v1.0
        my $dest_tag = File::Spec->catdir( $tmp, 'clone_tag' );
        my $sha_tag  = $fetch->checkout_git( $upstream_uri, $dest_tag, ref => 'v1.0', depth => 1 );
        isnt $sha_tag, $sha_main, 'tag SHA differs from main HEAD';
        open my $rfh, '<:raw', File::Spec->catfile( $dest_tag, 'README.md' ) or die $!;
        my $v1_txt = do { local $/; <$rfh> };
        close $rfh;
        $v1_txt =~ s/\r\n/\n/g;
        is $v1_txt, "# upstream\n", 'tag v1.0 contents verified';

        # 3. git+https:// URI prefix normalization
        ok $fetch->is_git_url("git+$upstream_uri"), 'git+ prefix accepted';
    }
};
done_testing;
