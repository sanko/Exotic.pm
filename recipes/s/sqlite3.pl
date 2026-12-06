use v5.40;
use File::Spec ();
use Exotic::Recipe;
#
name 'sqlite3';
kind 'library';
description 'Small, fast, self-contained, high-reliability, full-featured SQL database engine';
homepage 'https://www.sqlite.org/';
license 'blessing';
driver 'custom';
#
extsources 'pacman::sqlite3',     when => sub ($ctx) { $ctx->is_mingw };
extsources 'apt::libsqlite3-dev', 'pacman::sqlite', when => sub ($ctx) { $ctx->is_linux };
extsources 'brew::sqlite',        when => sub ($ctx) { $ctx->is_darwin };
#
option 'shared' => ( type => 'bool', default => true, desc => 'Build shared library' );
#
urls( 'https://www.sqlite.org/2024/sqlite-autoconf-3470200.tar.gz' );
#
version '3.47.2' => {
    url              => 'https://www.sqlite.org/2024/sqlite-autoconf-3470200.tar.gz',
    sha256           => 'f1b2ee412c28d7472bc95ba996368d6f0cdcf00362affdadb27ed286c179540b',
    strip_components => 1
};
#
requires_tool 'cmake@>=3.16';
#
on_load sub ($ctx) {
    if ( $ctx->is_plat('windows') ) {
        $ctx->add_tool('ninja');
        $ctx->set_policy( 'package.cmake_generator.ninja', true );
    }
    if ( !$ctx->is_shared && $ctx->is_plat( 'linux', 'bsd' ) ) {
        $ctx->add_syslinks(qw(m pthread dl));
    }
};
#
on_install sub ($ctx) {

    # SQLite autoconf ships sqlite3.c and sqlite3.h. Generating a minimal CMakeLists.txt
    # guarantees identical shared/static builds on MSVC, MinGW, GCC, Clang, and Emscripten.
    my $cmakelists = File::Spec->catfile( $ctx->src_dir, 'CMakeLists.txt' );
    open my $fh, '>:raw', $cmakelists or die "Cannot write '$cmakelists': $!\n";
    print {$fh} <<'CMAKE';
cmake_minimum_required(VERSION 3.16)
project(sqlite3 C)

add_library(sqlite3 sqlite3.c)
target_include_directories(sqlite3 PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})

if(WIN32 AND BUILD_SHARED_LIBS)
    set_target_properties(sqlite3 PROPERTIES WINDOWS_EXPORT_ALL_SYMBOLS ON)
endif()

install(TARGETS sqlite3
    ARCHIVE DESTINATION lib
    LIBRARY DESTINATION lib
    RUNTIME DESTINATION bin)

install(FILES sqlite3.h sqlite3ext.h DESTINATION include)
CMAKE
    close $fh;
    $ctx->cmake_install();
};
#
on_test sub ($ctx) {
    my $hdr = File::Spec->catfile( $ctx->stage_dir, 'include', 'sqlite3.h' );
    die "Missing sqlite3.h at '$hdr'\n" unless -f $hdr;
    $ctx->check_csnippets(
        test => <<'C'
#include <sqlite3.h>
int main(void) {
    return (sqlite3_libversion_number() >= 3000000) ? 0 : 1;
}
C
    );
};
