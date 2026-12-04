use v5.40;
use Test2::V0 -no_srand => true;
no warnings qw[experimental::builtin];
use Archive::Tar     ();
use ExtUtils::CBuilder ();
use File::Path       qw(make_path);
use File::Spec       ();
use File::Temp       qw(tempdir);

#
use blib;
use Exotic           ();
use Exotic::Build    ();
use Exotic::Fetch    ();
use Exotic::Probe    ();
use Exotic::Repo     ();
use Exotic::Resolver ();
use Exotic::Store    ();
#
$|++;
#
my sub write_file ($path, $content) {
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh;
}

my sub to_file_uri ($path) {
    (my $p = $path) =~ s{\\}{/}g;
    return $p =~ m{\A/} ? "file://$p" : "file:///$p";
}

subtest 'Live CMake build on host + C/XS link + optional FFI' => sub {
    my $probe      = Exotic::Probe->new;
    my $has_cmake  = defined $probe->probe_binary('cmake');
    my $cb         = ExtUtils::CBuilder->new(quiet => 1);
    my $has_cc     = $cb->have_compiler;

    SKIP: {
        skip 'Requires both cmake and a C compiler on PATH', 6
            unless $has_cmake && $has_cc;

        my $tmp   = tempdir(CLEANUP => 1);
        my $rdir  = File::Spec->catdir($tmp, 'recipes');
        my $store = Exotic::Store->new(root => File::Spec->catdir($tmp, 'store'));
        my $fetch = Exotic::Fetch->new(download_dir => File::Spec->catdir($tmp, 'dl'), offline => true);
        make_path($rdir);

        my $tar_path = File::Spec->catfile($tmp, 'exoticmath-1.0.0.tar.gz');
        my $tar      = Archive::Tar->new;
        $tar->add_data('exoticmath-1.0.0/CMakeLists.txt', <<'CMAKE');
cmake_minimum_required(VERSION 3.15)
project(exoticmath C)
add_library(exoticmath src/exoticmath.c)
target_include_directories(exoticmath PUBLIC
    $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>
    $<INSTALL_INTERFACE:include>
)
install(TARGETS exoticmath
    ARCHIVE DESTINATION lib
    LIBRARY DESTINATION lib
    RUNTIME DESTINATION bin
)
install(DIRECTORY include/ DESTINATION include)
CMAKE

        $tar->add_data('exoticmath-1.0.0/include/exoticmath.h', <<'HDR');
#ifndef EXOTICMATH_H
#define EXOTICMATH_H
#ifdef _WIN32
#  ifdef EXOTICMATH_STATIC
#    define EXOTICMATH_API
#  elif defined(exoticmath_EXPORTS)
#    define EXOTICMATH_API __declspec(dllexport)
#  else
#    define EXOTICMATH_API __declspec(dllimport)
#  endif
#else
#  define EXOTICMATH_API
#endif
EXOTICMATH_API int exotic_add(int a, int b);
#endif
HDR

        $tar->add_data('exoticmath-1.0.0/src/exoticmath.c', <<'SRC');
#include "exoticmath.h"
int exotic_add(int a, int b) {
    return a + b;
}
SRC
        $tar->write($tar_path, Archive::Tar::COMPRESS_GZIP);

        my $sha = $fetch->sha256_file($tar_path);
        my $uri = to_file_uri($tar_path);

        write_file(File::Spec->catfile($rdir, 'exoticmath.pl'), <<"PERL");
use v5.40;
use File::Spec ();
use Exotic::Recipe;

name   'exoticmath';
kind   'library';
driver 'cmake';

option 'shared' => (type => 'bool', default => true);

version '1.0.0' => {
    url              => '$uri',
    sha256           => '$sha',
    strip_components => 1,
};

requires_tool 'cmake@>=3.15';

on_test sub (\$ctx) {
    my \$h = File::Spec->catfile(\$ctx->stage_dir, 'include', 'exoticmath.h');
    die "Missing header '\$h'" unless -f \$h;
};
PERL

        my $repo = Exotic::Repo->new(
            cache_dir         => File::Spec->catdir($tmp, 'cache'),
            local_dirs        => [$rdir],
            use_default_paths => false,
            offline           => true,
        );
        my $resolver = Exotic::Resolver->new(
            store => $store,
            repo  => $repo,
            build => Exotic::Build->new(store => $store, fetch => $fetch),
        );
        Exotic->set_resolver($resolver);

        # Shared library build (FFI target)
        my $shared_r = Exotic->ensure('recipe::exoticmath[+shared]');
        ok -f File::Spec->catfile($shared_r->prefix, 'include', 'exoticmath.h'), 'CMake installed header';
        is [$shared_r->libs], ['exoticmath'], 'inferred clean library name (no .dll suffix on MinGW)';
        ok scalar($shared_r->ffi_libs) >= 1, 'discovered shared library for FFI';

        # Static library build (standalone XS/C link target)
        my $static_r = Exotic->ensure('recipe::exoticmath[-shared]');
        ok scalar($static_r->static_libs) >= 1, 'built static archive';

        # Compile & link real C executable against static receipt (same path XS uses)
        my $c_src = File::Spec->catfile($tmp, 'caller.c');
        write_file($c_src, <<'C');
#include <stdio.h>
#include "exoticmath.h"
int main(void) {
    return exotic_add(20, 22) == 42 ? 0 : 1;
}
C
        my $obj = $cb->compile(
            source               => $c_src,
            include_dirs         => [ $static_r->include_dirs ],
            extra_compiler_flags => '-DEXOTICMATH_STATIC',
        );
        my $exe = $cb->link_executable(
            objects            => [$obj],
            extra_linker_flags => [ $static_r->link_flags_list(static => true) ],
        );
        is system($exe), 0, 'compiled and executed C binary linked against Exotic static receipt';

        # Live Affix test if installed
        SKIP: {
            try { builtin::load_module('Affix') } catch($e){
                skip 'Affix is not installed. Aw...', 1;
            }
            local %ENV = $shared_r->build_env(\%ENV)->%*;
                      my $lib = Affix::load_library($shared_r->primary_shared_lib);
                      Affix::affix($lib, 'exotic_add', [ Affix::Int(), Affix::Int() ] => Affix::Int());
                      is exotic_add(20, 22), 42, 'Affix called CMake-built shared library';

        }

        Exotic->reset_resolver;
    }
};

done_testing;
