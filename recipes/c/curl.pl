use v5.40;
use File::Spec ();
use Exotic::Recipe;
#
name 'curl';
github 'curl/curl';
kind 'library';
description 'Command line tool and library for transferring data with URLs';
homepage 'https://curl.se/';
license 'curl';
driver 'cmake';
#
extsources 'pacman::curl',              when => sub ($ctx) { $ctx->is_mingw };
extsources 'apt::libcurl4-openssl-dev', 'pacman::curl', when => sub ($ctx) { $ctx->is_linux };
extsources 'brew::curl',                when => sub ($ctx) { $ctx->is_darwin };
#
option 'shared' => ( type => 'bool', default => true, desc => 'Build shared library' );
#
urls(
    archive => [ 'https://github.com/curl/curl/releases/download/curl-8_9_1/curl-8.9.1.tar.gz', 'https://curl.se/download/curl-$(version).tar.gz' ],
    github  => 'https://github.com/curl/curl.git'
);
#
version 'archive:8.9.1' => '291124a007ee5111997825940b3876b3048f7d31e73e9caa681b80fe48b2dcd5';
version 'github:8.9.1'  => 'curl-8_9_1';
#
requires 'zlib@^1.2 || ^1.3';
requires 'openssl@^3.0 || ^1.1';
requires_tool 'cmake@>=3.16';
#
on_load sub ($ctx) {
    if ( $ctx->is_plat('windows') ) {
        $ctx->add_tool('ninja');
        $ctx->set_policy( 'package.cmake_generator.ninja', true );
        if ( !$ctx->is_shared ) {
            $ctx->add_syslinks(qw(ws2_32 crypt32 wsock32));
        }
    }
    elsif ( $ctx->is_plat('darwin') ) {
        if ( !$ctx->is_shared ) {
            $ctx->add_frameworks(qw(CoreFoundation SystemConfiguration));
        }
    }
    elsif ( $ctx->is_plat( 'linux', 'bsd' ) ) {
        if ( !$ctx->is_shared ) {
            $ctx->add_syslinks(qw(pthread dl));
        }
    }
};
#
on_install sub ($ctx) {
    my @configs = ( '-DBUILD_TESTING=OFF', '-DBUILD_CURL_EXE=ON', '-DCURL_USE_OPENSSL=ON', '-DCURL_ZLIB=ON', '-DENABLE_MANUAL=OFF' );
    $ctx->cmake_install( \@configs );
};
#
on_test sub ($ctx) {
    my $hdr = File::Spec->catfile( $ctx->stage_dir, 'include', 'curl', 'curl.h' );
    die "Missing curl/curl.h at '$hdr'\n" unless -f $hdr;
    $ctx->check_csnippets(
        test => <<'C'
#include <curl/curl.h>
int main(void) {
    curl_global_init(CURL_GLOBAL_DEFAULT);
    curl_global_cleanup();
    return 0;
}
C
    );
};
