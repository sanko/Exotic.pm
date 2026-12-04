use v5.40;
use Test2::V0;
use File::Basename qw(dirname);
use File::Path     qw(make_path);
use File::Spec     ();
use File::Temp     qw(tempdir);
use JSON::PP       qw(decode_json);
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
my sub setup_env () {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $rdir  = File::Spec->catdir( $tmp, 'recipes' );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    my $cache = File::Spec->catdir( $tmp, 'cache' );
    make_path($rdir);
    write_file( File::Spec->catfile( $rdir, 'myecho.pl' ), <<'PERL' );
use v5.40;
use File::Path qw(make_path);
use File::Spec ();
use Exotic::Recipe;

name    'myecho';
kind    'binary';
driver  'custom';
version '1.0.0' => {};

on_install sub ($ctx) {
    my $bin = File::Spec->catdir($ctx->stage_dir, 'bin');
    my $pc  = File::Spec->catdir($ctx->stage_dir, 'lib', 'pkgconfig');
    make_path($bin, $pc);

    my $script = File::Spec->catfile($bin, 'myecho_impl.pl');
    open my $sfh, '>:raw', $script or die $!;
    print {$sfh} <<'INNER';
use v5.40;
if (defined $ENV{EXOTIC_EXEC_OUT}) {
    open my $ofh, '>:raw', $ENV{EXOTIC_EXEC_OUT} or die $!;
    say {$ofh} 'GREETING=' . ($ENV{EXOTIC_GREETING} // '');
    say {$ofh} 'PKG='      . ($ENV{PKG_CONFIG_PATH} // '');
    say {$ofh} 'ARGS='     . join('|', @ARGV);
    close $ofh;
}
exit($ENV{EXOTIC_WANT_EXIT} // 0);
INNER
    close $sfh;

    if ($ctx->is_windows) {
        my $bat = File::Spec->catfile($bin, 'myecho.bat');
        open my $bfh, '>:raw', $bat or die $!;
        print {$bfh} "\@echo off\r\n" . qq("$^X" "%~dp0myecho_impl.pl" %*\r\n);
        close $bfh;
    }
    else {
        my $sh = File::Spec->catfile($bin, 'myecho');
        open my $shfh, '>:raw', $sh or die $!;
        print {$shfh} "#!/bin/sh\n" . qq(exec "$^X" "\$(dirname "\$0")/myecho_impl.pl" "\$\@"\n);
        close $shfh;
        chmod 0755, $sh or die $!;
    }

    $ctx->set_meta(env => { EXOTIC_GREETING => "hello 'world'" });
};
PERL
    my $repo     = Exotic::Repo->new( cache_dir => $cache, local_dirs => [$rdir], use_default_paths => false, offline => true );
    my $resolver = Exotic::Resolver->new(
        store         => $store,
        repo          => $repo,
        build         => Exotic::Build->new( store => $store, fetch => Exotic::Fetch->new( download_dir => $cache ) ),
        probe_factory => sub ( $abi, %o ) { Exotic::Probe->new( use_default_paths => false ) }
    );
    return ( $tmp, $rdir, $store, $cache, $resolver );
}
subtest 'Exotic->env_for & CLI exotic env shell formatters' => sub {
    my ( $tmp, $rdir, $store, $cache, $resolver ) = setup_env();
    Exotic->set_resolver($resolver);
    my ( $combined, $merged, $delta ) = Exotic->env_for('myecho');
    is $delta->{EXOTIC_GREETING}, "hello 'world'", 'delta contains custom env';
    like $delta->{PATH},            qr/myecho/,    'delta contains updated PATH';
    like $delta->{PKG_CONFIG_PATH}, qr/pkgconfig/, 'delta contains PKG_CONFIG_PATH';
    ok !exists( $delta->{EXOTIC_UNRELATED_VAR} ), 'delta omits unchanged vars';
    my sub run_cli (@argv) {
        my ( $out, $err ) = ( '', '' );
        open my $ofh, '>', \$out or die $!;
        open my $efh, '>', \$err or die $!;
        my $rc = Exotic::CLI->new( out => $ofh, err => $efh )->run(@argv);
        close $ofh;
        close $efh;
        return ( $rc, $out, $err );
    }
    my ( $rc_sh, $o_sh, $e_sh ) = run_cli( 'env', '--shell', 'sh', 'myecho' );
    is $rc_sh, 0, "env --shell sh exited 0 ($e_sh)";
    like $o_sh, qr/\Qexport EXOTIC_GREETING='hello '\''world'\''';\E/, 'sh single-quote escaping';
    like $o_sh, qr/export PATH='/,                                     'sh exports PATH';
    my ( $rc_fish, $o_fish ) = run_cli( 'env', '--shell', 'fish', 'myecho' );
    is $rc_fish, 0, 'env --shell fish exited 0';
    like $o_fish, qr/set -gx EXOTIC_GREETING 'hello \\'world\\'';/, 'fish escaping';
    my ( $rc_pwsh, $o_pwsh ) = run_cli( 'env', '--shell', 'pwsh', 'myecho' );
    is $rc_pwsh, 0, 'env --shell pwsh exited 0';
    like $o_pwsh, qr/\$env:EXOTIC_GREETING = 'hello ''world'''/, 'pwsh single-quote escaping';
    my ( $rc_cmd, $o_cmd ) = run_cli( 'env', '--shell', 'cmd', 'myecho' );
    is $rc_cmd, 0, 'env --shell cmd exited 0';
    like $o_cmd, qr/set "EXOTIC_GREETING=hello 'world'"/, 'cmd set syntax';
    my ( $rc_json, $o_json ) = run_cli( 'env', '--json', 'myecho' );
    is $rc_json, 0, 'env --json exited 0';
    my $parsed = decode_json($o_json);
    is $parsed->{EXOTIC_GREETING}, "hello 'world'", 'env --json emitted valid delta JSON';
    Exotic->reset_resolver;
};
subtest 'CLI exotic exec: sandboxed PATH execution, flag forwarding & exit codes' => sub {
    my ( $tmp, $rdir, $store, $cache, $resolver ) = setup_env();
    Exotic->set_resolver($resolver);
    my $out_file = File::Spec->catfile( $tmp, 'exec_captured.txt' );
    local $ENV{EXOTIC_EXEC_OUT} = $out_file;
    my $cli = Exotic::CLI->new( out => \*STDOUT, err => \*STDERR );
    my $rc0 = $cli->run( 'exec', 'myecho', '--', 'myecho', '--version', '-o', 'rawarg' );
    is $rc0, 0, 'exotic exec ran sandboxed binary and exited 0';
    open my $fh, '<:raw', $out_file or die $!;
    my $txt = do { local $/; <$fh> };
    close $fh;
    like $txt, qr/GREETING=hello 'world'/,     'exec injected custom receipt env';
    like $txt, qr/PKG=.*pkgconfig/,            'exec injected PKG_CONFIG_PATH';
    like $txt, qr/ARGS=--version\|-o\|rawarg/, 'exec forwarded flags past -- untouched';

    # Exit code propagation
    local $ENV{EXOTIC_WANT_EXIT} = '7';
    my $rc7 = $cli->run( 'exec', 'myecho', '--', 'myecho' );
    is $rc7, 7, 'exotic exec propagated non-zero child exit code 7';

    # Missing '--' error
    my $err_buf = '';
    open my $efh, '>', \$err_buf or die $!;
    my $rc_bad = Exotic::CLI->new( out => \*STDOUT, err => $efh )->run( 'exec', 'myecho' );
    close $efh;
    is $rc_bad, 1, 'missing -- exits 1';
    like $err_buf, qr/Usage: exotic exec/, 'helpful usage on missing --';
    Exotic->reset_resolver;
};
done_testing;
