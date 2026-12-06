use v5.40;
use blib;
use File::Spec ();
use Exotic::Recipe;
use File::Path qw[make_path];
use Config     qw[%Config];
name 'openssl';
github 'openssl/openssl';
kind 'library';
description 'A robust, commercial-grade, and full-featured toolkit for TLS and SSL';
homepage 'https://www.openssl.org/';
license 'Apache-2.0';
extsources 'pacman::openssl', when => sub ($ctx) { $ctx->is_mingw };
extsources 'apt::libssl-dev', 'pacman::openssl', when => sub ($ctx) { $ctx->is_linux };
extsources 'brew::openssl@3', when => sub ($ctx) { $ctx->is_darwin };
option 'shared'          => ( type => 'bool', default => true,  desc => 'Build shared library' );
option 'md2'             => ( type => 'bool', default => false, desc => 'Enable MD2 support' );
option 'multi-threading' => ( type => 'bool', default => true,  desc => 'Enable multi-threading support' );
option 'fips'            => ( type => 'bool', default => true,  desc => 'Build the FIPS provider' );
option 'jom'             => ( type => 'bool', default => true,  desc => 'Try using jom to compile in parallel on MSVC' );
urls(
    archive => [
        'https://github.com/openssl/openssl/releases/download/openssl-$(version)/openssl-$(version).tar.gz',
        'https://www.openssl.org/source/openssl-$(version).tar.gz'
    ],
    github => 'https://github.com/openssl/openssl.git'
);
version 'archive:3.4.0' => 'e15dda82fe2fe8139dc2ac21a36d4ca01d5313c75f99f46c4e8a27709b7294bf';
version 'github:3.4.0'  => 'openssl-3.4.0';
on_load sub ($ctx) {
    if ( $ctx->is_plat('windows') ) {
        if ( $ctx->is_msvc ) {
            $ctx->add_dep( 'nasm', private => true ) if $ctx->is_arch( 'x86', 'x86_64' );
            $ctx->add_tool('nasm')                   if $ctx->is_arch( 'x86', 'x86_64' );
        }
        $ctx->add_syslinks(qw(ws2_32 user32 crypt32 advapi32 bcrypt));
    }
    else {
        if ( $ctx->is_plat( 'linux', 'bsd', 'cross' ) ) {
            $ctx->add_syslinks('dl');
            $ctx->add_syslinks('pthread') if $ctx->config('multi-threading');
        }
        $ctx->add_syslinks('rt') if $ctx->is_plat('linux');
    }
};
on_install sub ($ctx) {
    my $target_os = $ctx->os;
    my $arch      = $ctx->arch;
    my $crt       = $ctx->crt // '';
    my @configs;
    my $target;
    if ( $target_os eq 'windows' && $crt eq 'msvc' ) {
        if ( $arch eq 'x86' || $arch eq 'i386' ) {
            $target = 'VC-WIN32';
        }
        elsif ( $arch eq 'arm64' ) {
            $target = 'VC-WIN64-CLANGASM-ARM';
        }
        else {
            $target = 'VC-WIN64A';
        }
        push @configs, '/FS';
        push @configs, 'no-makedepend' if $ctx->option('jom');
    }
    elsif ( $target_os eq 'windows' ) {
        $target = ( $arch eq 'x86_64' ) ? 'mingw64' : 'mingw';
    }
    elsif ( $target_os eq 'darwin' ) {
        $target = ( $arch eq 'arm64' ) ? 'darwin64-arm64-cc' : 'darwin64-x86_64-cc';
    }
    else {
        my %arch_map = ( x86_64 => 'x86_64', x86 => 'x86', arm64 => 'aarch64', arm => 'armv4' );
        my $t_arch   = $arch_map{$arch} // 'generic64';
        $target = "$target_os-$t_arch";
    }
    if ( $ctx->is_windows && $target =~ /\Amingw/ ) {
        my $uc = File::Spec->catfile( $ctx->src_dir, 'Configurations', 'unix-checker.pm' );
        if ( -f $uc ) {
            open my $wfh, '>:raw', $uc or die $!;
            print {$wfh} "1;\n";
            close $wfh;
        }

        # Create a local 'rm.bat' shim so Windows gmake can execute 'rm -f ...'
        my $shim_dir = File::Spec->catdir( $ctx->build_dir, 'bin-shim' );
        make_path($shim_dir);
        my $rm_bat = File::Spec->catfile( $shim_dir, 'rm.bat' );
        open my $rfh, '>:raw', $rm_bat or die $!;
        print {$rfh} <<'BAT';
@echo off
:: Simple rm shim for Windows builds (ignores -f, -rf, etc.)
:loop
if "%~1"=="" goto end
if "%~1"=="-f" shift & goto loop
if "%~1"=="-rf" shift & goto loop
if "%~1"=="-r" shift & goto loop
if exist "%~1" del /f /q "%~1"
shift
goto loop
:end
BAT
        close $rfh;

        # Prepend shim dir to PATH for this build process
        my $sep = $Config{path_sep} // ';';
        $ctx->env->{PATH} = "$shim_dir$sep" . ( $ctx->env->{PATH} // $ENV{PATH} );
    }
    ( my $prefix     = $ctx->stage_dir )                              =~ s{\\}{/}g;
    ( my $openssldir = File::Spec->catdir( $ctx->stage_dir, 'ssl' ) ) =~ s{\\}{/}g;
    unshift @configs, (
        $^X, 'Configure', $target, "--prefix=$prefix", "--openssldir=$openssldir",
        ( $ctx->is_shared      ? 'shared'      : 'no-shared' ),
        ( $ctx->option('md2')  ? 'enable-md2'  : 'no-md2' ),
        ( $ctx->option('fips') ? 'enable-fips' : 'no-fips' ),
        'no-tests', 'no-docs'
        );
    push @configs, 'no-asm' if $ctx->is_windows && $target =~ /\Amingw/;
    if ( $ctx->is_windows && $crt eq 'msvc' ) {
        $ctx->run_in( $ctx->src_dir, @configs );
        my $make = ( $ctx->option('jom') && defined $ctx->find_tool('jom') ) ? 'jom' : 'nmake';
        $ctx->run_in( $ctx->src_dir, $make );
        $ctx->run_in( $ctx->src_dir, $make, 'install', ( $make eq 'jom' ? '/J1' : () ) );
    }
    else {
        my $make = $ctx->find_tool('gmake') // $ctx->find_tool('make') // 'make';
        $ctx->run_in( $ctx->src_dir, @configs );
        $ctx->run_in( $ctx->src_dir, $make, '-j' . $ctx->jobs );
        $ctx->run_in( $ctx->src_dir, $make, 'install_sw' );
    }
};
on_test sub ($ctx) {
    my $hdr = File::Spec->catfile( $ctx->stage_dir, 'include', 'openssl', 'ssl.h' );
    die "Missing openssl/ssl.h at '$hdr'\n" unless -f $hdr;
    $ctx->check_csnippets(
        test => <<'C'
#include <openssl/ssl.h>
#include <openssl/crypto.h>
int main(void) {
    return (OpenSSL_version_num() > 0) ? 0 : 1;
}
C
    );
};
