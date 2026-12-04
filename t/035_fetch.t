use v5.40;
use Test2::V0 -no_srand => true;
use Archive::Tar      ();
use Digest::SHA       qw[sha256_hex];
use File::Path        qw[make_path];
use File::Spec        ();
use File::Temp        qw[tempdir];
use IO::Compress::Zip qw[zip $ZipError];
#
use blib;
use Exotic::Fetch ();
#
my sub slurp_raw ($path) {
    open my $fh, '<:raw', $path or die $!;
    local $/;
    my $data = <$fh> // '';
    close $fh;
    return $data;
}
subtest 'SHA-256 verification, file:// download & cache hits' => sub {
    my $tmp      = tempdir( CLEANUP => 1 );
    my $dl_dir   = File::Spec->catdir( $tmp, 'downloads' );
    my $src_file = File::Spec->catfile( $tmp, 'hello.txt' );
    #
    open my $fh, '>:raw', $src_file or die $!;
    print {$fh} "exotic-payload\n";
    close $fh;
    #
    my $good_sha = sha256_hex("exotic-payload\n");
    my $fetch    = Exotic::Fetch->new( download_dir => $dl_dir );
    #
    ok $fetch->verify_sha256( $src_file, uc($good_sha) ), 'verify_sha256 accepts uppercase match';
    like dies { $fetch->verify_sha256( $src_file, '0' x 64 ) }, qr/SHA-256 mismatch/, 'verify_sha256 dies on mismatch';
    #
    ( my $uri_path = $src_file ) =~ s{\\}{/}g;
    my $file_uri = $uri_path =~ m{\A/} ? "file://$uri_path" : "file:///$uri_path";
    #
    my $cached = $fetch->fetch( $file_uri, sha256 => $good_sha );
    ok -f $cached, 'fetched file:// URI into download_dir';
    is slurp_raw($cached), "exotic-payload\n", 'downloaded content matches';

    # Remove source and re-fetch with matching sha256 -> must serve from cache
    unlink $src_file;
    my $cached2 = $fetch->fetch( $file_uri, sha256 => $good_sha );
    is $cached2, $cached, 'cache hit skipped re-download';

    # Mismatched sha256 must fail and leave no corrupt .tmp behind
    like dies { $fetch->fetch( $file_uri, sha256 => 'f' x 64, filename => 'bad.txt' ) }, qr/does not exist|SHA-256 mismatch/,
        'bad fetch fails cleanly';
};
subtest 'Mock HTTP download & offline guard' => sub {
    my $tmp    = tempdir( CLEANUP => 1 );
    my $dl_dir = File::Spec->catdir( $tmp, 'dl' );
    #
    my $payload = "binary-archive-bytes";
    my $sha     = sha256_hex($payload);
    #
    my $mock_http = bless { payload => $payload }, 'MockFetchHTTP';
    {

        package MockFetchHTTP;

        sub mirror ( $self, $url, $dest ) {
            if ( $url eq 'https://example.test/pkg.tar.gz' ) {
                open my $fh, '>:raw', $dest or die $!;
                print {$fh} $self->{payload};
                close $fh;
                return { success => 1, status => 200 };
            }
            return { success => 0, status => 404, reason => 'Not Found' };
        }
    }
    #
    my $fetch = Exotic::Fetch->new( download_dir => $dl_dir, http_client => $mock_http );
    my $got   = $fetch->fetch( 'https://example.test/pkg.tar.gz', sha256 => $sha );
    is slurp_raw($got), $payload, 'HTTP mirror download succeeded with SHA-256 check';
    #
    like dies { $fetch->fetch('https://example.test/missing.tar.gz') }, qr/HTTP 404/, 'propagates HTTP error';
    #
    my $offline_fetch = Exotic::Fetch->new( download_dir => $dl_dir, offline => true );
    like dies { $offline_fetch->fetch('https://example.test/pkg.tar.gz') }, qr/offline mode/, 'offline mode blocks remote HTTP';
};
subtest 'TAR.GZ extraction with strip_components & Tar-Slip protection' => sub {
    my $tmp      = tempdir( CLEANUP => 1 );
    my $tar_path = File::Spec->catfile( $tmp, 'pkg-1.0.tar.gz' );
    my $out_dir  = File::Spec->catdir( $tmp, 'out' );
    #
    my $tar = Archive::Tar->new;
    $tar->add_data( 'pkg-1.0/include/pkg.h', "#define PKG 1\n" );
    $tar->add_data( 'pkg-1.0/bin/tool', "#!/bin/sh\necho ok\n", { mode => 0755 } );
    $tar->write( $tar_path, Archive::Tar::COMPRESS_GZIP );
    #
    my $fetch = Exotic::Fetch->new( download_dir => $tmp );
    my @files = $fetch->extract( $tar_path, $out_dir, strip_components => 1 );
    is scalar(@files),                                                   2,                 'extracted 2 stripped files';
    is slurp_raw( File::Spec->catfile( $out_dir, 'include', 'pkg.h' ) ), "#define PKG 1\n", 'stripped header';
    ok -f File::Spec->catfile( $out_dir, 'bin', 'tool' ), 'stripped bin file';
    if ( $^O ne 'MSWin32' ) {
        ok -x File::Spec->catfile( $out_dir, 'bin', 'tool' ), 'preserved executable bit';
    }

    # Tar-Slip traversal archive
    my $evil_tar = File::Spec->catfile( $tmp, 'evil.tar.gz' );
    my $t2       = Archive::Tar->new;
    $t2->add_data( 'pkg-1.0/../../escaped.txt', 'pwned' );
    $t2->write( $evil_tar, Archive::Tar::COMPRESS_GZIP );
    #
    my $safe_out = File::Spec->catdir( $tmp, 'safe' );
    like dies { $fetch->extract( $evil_tar, $safe_out, strip_components => 1 ) }, qr/Unsafe path traversal/,
        'Tar-Slip rejected before strip_components';
    ok !-e File::Spec->catfile( $tmp, 'escaped.txt' ), 'nothing written outside dest_dir';
};
subtest 'ZIP extraction with strip_components & Zip-Slip protection' => sub {
    my $tmp      = tempdir( CLEANUP => 1 );
    my $zip_path = File::Spec->catfile( $tmp, 'ninja.zip' );
    my $out_dir  = File::Spec->catdir( $tmp, 'out' );
    #
    my $src_tree = File::Spec->catdir( $tmp, 'src', 'ninja-1.12' );
    make_path( File::Spec->catdir( $src_tree, 'bin' ) );
    open my $fh, '>:raw', File::Spec->catfile( $src_tree, 'bin', 'ninja.exe' ) or die $!;
    print {$fh} 'MZ-stub';
    close $fh;
    #
    my $z_in = File::Spec->catfile( $src_tree, 'bin', 'ninja.exe' );
    zip [$z_in]    => $zip_path,
        FilterName => sub { s{\A\Q$tmp\E[/\\]src[/\\]}{}; s{\\}{/}g } or
        die "zip failed: $ZipError";
    #
    my $fetch = Exotic::Fetch->new( download_dir => $tmp );
    my @files = $fetch->extract( $zip_path, $out_dir, strip_components => 1 );
    is scalar(@files),                                                   1,         'extracted 1 file from zip';
    is slurp_raw( File::Spec->catfile( $out_dir, 'bin', 'ninja.exe' ) ), 'MZ-stub', 'zip content matches';

    # Zip-Slip traversal archive
    my $evil_zip = File::Spec->catfile( $tmp, 'evil.zip' );
    my $dummy    = 'bad';
    zip \$dummy => $evil_zip, Name => '../zip_escaped.txt' or die "zip failed: $ZipError";
    #
    like dies { $fetch->extract( $evil_zip, File::Spec->catdir( $tmp, 'zsafe' ) ) }, qr/Unsafe path traversal/, 'Zip-Slip rejected';
    ok !-e File::Spec->catfile( $tmp, 'zip_escaped.txt' ), 'nothing written outside dest_dir';
};
#
done_testing;
