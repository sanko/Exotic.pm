use v5.40;
use File::Spec ();
use Exotic::Recipe;
#
name 'libpng';
github 'pnggroup/libpng';
kind 'library';
description 'PNG reference library';
homepage 'http://www.libpng.org/pub/png/libpng.html';
license 'libpng-2.0';
driver 'cmake';
#
extsources 'pacman::libpng',  when => sub ($ctx) { $ctx->is_mingw };
extsources 'apt::libpng-dev', 'pacman::libpng', when => sub ($ctx) { $ctx->is_linux };
extsources 'brew::libpng',    when => sub ($ctx) { $ctx->is_darwin };
#
option 'shared' => ( type => 'bool', default => true, desc => 'Build shared library' );
#
urls(
    archive => [
        'https://downloads.sourceforge.net/project/libpng/libpng16/$(version)/libpng-$(version).tar.gz',
        'https://github.com/pnggroup/libpng/releases/download/v$(version)/libpng-$(version).tar.gz'
    ],
    github => 'https://github.com/pnggroup/libpng.git'
);
#
version 'archive:1.6.44' => '8c25a7792099a0089fa1cc76c94260d0bb3f1ec52b93671b572f8bb61577b732';
version 'github:1.6.44'  => 'v1.6.44';
#
requires 'zlib@^1.2 || ^1.3';
requires_tool 'cmake@>=3.16';
#
on_load sub ($ctx) {
    if ( $ctx->is_plat('windows') ) {
        $ctx->add_tool('ninja');
        $ctx->set_policy( 'package.cmake_generator.ninja', true );
    }
    if ( !$ctx->is_shared && $ctx->is_plat( 'linux', 'bsd' ) ) {
        $ctx->add_syslinks('m');
    }
};
#
on_install sub ($ctx) {
    my @configs = ( '-DPNG_TESTS=OFF', '-DPNG_EXECUTABLES=OFF', '-DSKIP_INSTALL_PROGRAMS=ON', '-DSKIP_INSTALL_FILES=OFF' );
    $ctx->cmake_install( \@configs );
};
#
on_test sub ($ctx) {
    my $hdr = File::Spec->catfile( $ctx->stage_dir, 'include', 'png.h' );
    die "Missing png.h at '$hdr'\n" unless -f $hdr;
    $ctx->check_csnippets(
        test => <<'C'
#include <png.h>
int main(void) {
    return (png_access_version_number() > 0) ? 0 : 1;
}
C
    );
};
