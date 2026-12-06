use v5.40;
use Test2::V0;
use Archive::Tar ();
use File::Path   qw(make_path);
use File::Spec   ();
use File::Temp   qw(tempdir);
use JSON::PP     qw(decode_json);
use blib;
use Exotic           ();
use Exotic::Build    ();
use Exotic::CLI      ();
use Exotic::Fetch    ();
use Exotic::Probe    ();
use Exotic::Recipe   ();
use Exotic::Repo     ();
use Exotic::Resolver ();
use Exotic::Store    ();
my sub write_file ( $path, $content ) {
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh;
}
subtest 'Complete xrepo command set: download, scan, depgraph, external cflags, repo actions' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $rdir  = File::Spec->catdir( $tmp, 'recipes' );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    make_path($rdir);

    # Write a valid minimal tar.gz archive
    my $src_file = File::Spec->catfile( $tmp, 'zlib-1.3.1.tar.gz' );
    my $t        = Archive::Tar->new;
    $t->add_data( 'zlib-1.3.1/zlib.h', "/* zlib */\n" );
    $t->write( $src_file, Archive::Tar::COMPRESS_GZIP );
    ( my $src_uri = $src_file ) =~ s{\\}{/}g;
    $src_uri = $src_uri =~ m{\A/} ? "file://$src_uri" : "file:///$src_uri";
    write_file( File::Spec->catfile( $rdir, 'zlib.pl' ), <<"PERL" );
use v5.40;
use File::Path qw(make_path);
use File::Spec ();
use Exotic::Recipe;

name 'zlib'; kind 'library'; driver 'custom';
version '1.3.1' => { url => '$src_uri' };
on_install sub (\$ctx) {
    my \$inc = File::Spec->catdir(\$ctx->stage_dir, 'include');
    my \$lib = File::Spec->catdir(\$ctx->stage_dir, 'lib');
    make_path(\$inc, \$lib);
    open my \$h, '>', File::Spec->catfile(\$inc, 'zlib.h') or die \$!;
    print {\$h} "/* zlib */\\n";
    close \$h;
    open my \$l, '>', File::Spec->catfile(\$lib, (\$ctx->is_windows ? 'zlib.lib' : 'libz.a')) or die \$!;
    print {\$l} "stub";
    close \$l;
    \$ctx->set_meta(libs => ['z']);
};
PERL
    write_file( File::Spec->catfile( $rdir, 'libpng.pl' ), <<'PERL' );
use v5.40; use Exotic::Recipe;
name 'libpng'; kind 'library'; driver 'custom';
requires 'zlib';
version '1.6.40' => {};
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
    my sub run_cli (@argv) {
        my ( $out, $err ) = ( '', '' );
        open my $ofh, '>', \$out or die $!;
        open my $efh, '>', \$err or die $!;
        my $rc = Exotic::CLI->new( out => $ofh, err => $efh )->run(@argv);
        close $ofh;
        close $efh;
        return ( $rc, $out, $err );
    }

    # 1. xrepo download: downloads archive to output directory without compiling
    my $pkg_dir = File::Spec->catdir( $tmp, 'pkg_out' );
    my ( $rc_dl, $o_dl, $e_dl ) = run_cli( 'download', '-o', $pkg_dir, 'zlib' );
    is $rc_dl, 0, "download exited 0 ($e_dl)";
    ok -f File::Spec->catfile( $pkg_dir, 'zlib-1.3.1.tar.gz' ), 'downloaded source archive';
    is scalar( $store->list ), 0, 'download did not build or install package into store';

    # 2. xrepo info --depgraph (tree and dot format)
    my ( $rc_dg, $o_dg, $e_dg ) = run_cli( 'info', '--depgraph', 'libpng' );
    is $rc_dg, 0, "info --depgraph exited 0 ($e_dg)";
    like $o_dg, qr/zlib\s+1\.3\.1/, 'depgraph showed tree dependency';
    my ( $rc_dot, $o_dot, $e_dot ) = run_cli( 'info', '--depgraph', '--format=dot', 'libpng' );
    is $rc_dot, 0, "info --depgraph --format=dot exited 0 ($e_dot)";
    like $o_dot, qr/"libpng"\s*->\s*"zlib"/, 'DOT graph generated';

    # 3. xrepo fetch -e, --external (-isystem flag)
    my ( $rc_f, $o_f, $e_f ) = run_cli( 'fetch', '-e', '--cflags', 'zlib' );
    is $rc_f, 0, "fetch -e --cflags exited 0 ($e_f)";
    like $o_f, qr/(?:-isystem|\/external:I).*include/, 'fetch -e emitted -isystem';

    # 4. xrepo scan: verify store integrity
    my ( $rc_sc, $o_sc, $e_sc ) = run_cli('scan');
    is $rc_sc, 0, "scan exited 0 ($e_sc)";
    like $o_sc, qr/zlib-1\.3\.1:/, 'scan confirmed zlib integrity in store';

    # 5. Direct top-level repo actions: add-repo, list-repo, rm-repo
    my ( $rc_ra, $o_ra, $e_ra ) = run_cli( 'add-repo', 'myfork', 'https://example.test/fork.git', 'dev' );
    is $rc_ra, 0, "add-repo exited 0 ($e_ra)";
    my ( $rc_rl, $o_rl, $e_rl ) = run_cli('list-repo');
    is $rc_rl, 0, "list-repo exited 0 ($e_rl)";
    like $o_rl, qr/myfork\s+https:\/\/example\.test\/fork\.git/, 'list-repo listed myfork';
    my ( $rc_rm, $o_rm, $e_rm ) = run_cli( 'rm-repo', 'myfork' );
    is $rc_rm, 0, "rm-repo exited 0 ($e_rm)";

    # 6. Top-level --version
    my ( $rc_v, $o_v, $e_v ) = run_cli('--version');
    is $rc_v, 0, "--version exited 0 ($e_v)";
    like $o_v, qr/Exotic v/, 'printed version';
    Exotic->reset_resolver;
};
done_testing;
