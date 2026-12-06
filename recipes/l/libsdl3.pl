use v5.40;
use File::Spec ();
use Exotic::Recipe;
#
name 'libsdl3';
github 'libsdl-org/SDL';
kind 'library';
description 'Simple DirectMedia Layer';
homepage 'https://www.libsdl.org/';
license 'zlib';
driver 'custom';
#
extsources 'pacman::SDL3', when => sub ($ctx) { $ctx->is_mingw && $ctx->is_subhost('msys') };
extsources 'pacman::sdl3', 'apt::libsdl3-dev', when => sub ($ctx) { $ctx->is_linux };
extsources 'brew::sdl3',   when => sub ($ctx) { $ctx->is_darwin };
#
option 'shared'         => ( type => 'bool',     default => true, desc => 'Build shared library' );
option 'x11'            => ( type => 'tristate', default => 'auto', desc => 'Enables X11 support' );
option 'x11_shared'     => ( type => 'bool',     default => true, desc => 'Dynamically load X11 support' );
option 'wayland'        => ( type => 'tristate', default => 'auto', desc => 'Enables Wayland support' );
option 'wayland_shared' => ( type => 'bool',     default => true,  desc => 'Dynamically load Wayland support' );
option 'threads'        => ( type => 'bool',     default => false, desc => 'Enables pthread support (WASM)' );
#
urls(
    archive => [
        'https://www.libsdl.org/release/SDL3-$(version).zip',
        'https://github.com/libsdl-org/SDL/releases/download/release-$(version)/SDL3-$(version).zip'
    ],
    github => 'https://github.com/libsdl-org/SDL.git'
);
#
version 'archive:3.4.20' => '9850235fa6c9e99631dbe6f30dd620e4fba2e9c879b551a8c479e505e9e3f617';
version 'archive:3.4.16' => '5f399fdfbc040169ef4418a3cb99ccc5a0641681f7ccc1da66eeec3c97fa4076';
version 'archive:3.4.12' => '3d4de8967a49c0451e775a0c1e9022092c19fdef41ba38a83fcf031c5a6496e2';
version 'archive:3.4.4'  => '6bd4fbb665f77899a488b381c5b6e9681fc57c60b669738f985fea714f3456c5';
version 'archive:3.4.2'  => '4954d436c95c42aa258d4eb3fb95f8ecc5d7a3dc411f0f41ac2692d34b9b9e9c';
version 'archive:3.4.0'  => '9ac2debb493e0d3e13dbd2729fb91f4bfeb00a0f4dff5e04b73cc9bac276b38d';
version 'archive:3.2.28' => '24a30069af514a6c6b773bdc8ccca8b321661b251381acc1daeebf8c8f4a109a';
version 'archive:3.2.26' => '739356eef1192fff9d641c320a8f5ef4a10506b8927def4b9ceb764c7e947369';
version 'archive:3.2.22' => '3d60068b1e5c83c66bb14c325dfef46f8fcc380735b4591de6f5e7b9738929d1';
version 'archive:3.2.16' => '0cc7430fb827c1f843e31b8b26ba7f083b1eeb8f6315a65d3744fd4d25b6c373';
version 'archive:3.2.14' => '46a17d3ea71fe2580a7f43ca7da286c5b9106dd761e2fd5533bb113e5d86b633';
version 'archive:3.2.10' => '01d9ab20fc071b076be91df5396b464b4ef159e93b2b2addda1cc36750fc1f29';
version 'archive:3.2.8'  => '7f8ff5c8246db4145301bc122601a5f8cef25ee2c326eddb3e88668849c61ddf';
version 'archive:3.2.6'  => '665e5aa2a613affe099a38d61257ecc5ef4bf38b109d915147aa8b005399d68a';
version 'archive:3.2.2'  => '58d8adc7068d38923f918e0bdaa9c4948f93d9ba204fe4de8cc6eaaf77ad6f82';
version 'archive:3.2.0'  => 'abe7114fa42edcc8097856787fa5d37f256d97e365b71368b60764fe7c10e4f8';
#
version 'github:3.4.20' => 'release-3.4.20';
version 'github:3.4.16' => 'release-3.4.16';
version 'github:3.4.12' => 'release-3.4.12';
version 'github:3.4.4'  => 'release-3.4.4';
version 'github:3.4.2'  => 'release-3.4.2';
version 'github:3.4.0'  => 'release-3.4.0';
version 'github:3.2.28' => 'release-3.2.28';
#
version '3.2.18' => {
    url              => 'https://github.com/libsdl-org/SDL/releases/download/release-3.2.18/SDL3-3.2.18.tar.gz',
    sha256           => '1a775bde924397a8e0c08bfda198926c17be859d0288ad0dec1dea1b2ee04f8f',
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
    #
    if ( $ctx->is_plat('wasm') ) {
        $ctx->add_cxflags('-sUSE_SDL=0');
        if ( $ctx->config('threads') ) {
            $ctx->add_cxflags( '-pthread', '-matomics', '-mbulk-memory' );
            $ctx->add_ldflags('-pthread');
        }
    }
    #
    if ( $ctx->is_plat( 'linux', 'bsd', 'cross' ) ) {
        if ( $ctx->config('x11') eq 'on' ) {
            my @x11_libs = qw(
                libx11 libxcb libxext libxcursor libxfixes
                libxi libxrandr libxrender libxss
            );
            my $dep_cfg = $ctx->config('x11_shared') ? { private => true, configs => { shared => true } } : undef;
            for my $lib (@x11_libs) {
                $ctx->add_dep( $lib, $dep_cfg );
            }
        }
        #
        if ( $ctx->config('wayland') eq 'on' ) {
            if ( $ctx->config('wayland_shared') ) {
                $ctx->add_dep( 'wayland', private => true, configs => { shared => true } );
            }
            else {
                $ctx->add_dep('wayland');
            }
        }
    }
    #
    if ( !$ctx->is_shared ) {
        if ( $ctx->is_plat( 'windows', 'mingw' ) ) {
            $ctx->add_syslinks(
                qw(
                    user32 gdi32 winmm imm32 ole32 oleaut32
                    version uuid advapi32 setupapi shell32
                )
            );
        }
        elsif ( $ctx->is_plat( 'linux', 'bsd' ) ) {
            $ctx->add_syslinks(qw[m pthread dl]);
            $ctx->add_syslinks('usbhid') if $ctx->is_plat('bsd');
        }
        elsif ( $ctx->is_plat('android') ) {
            $ctx->add_syslinks(qw(dl log android GLESv1_CM GLESv2 OpenSLES));
        }
        elsif ( $ctx->is_plat( 'iphoneos', 'macosx' ) ) {
            $ctx->add_frameworks(
                qw(
                    AudioToolbox AVFoundation CoreAudio CoreHaptics
                    CoreMedia CoreVideo Foundation GameController
                    Metal QuartzCore CoreFoundation UniformTypeIdentifiers
                )
            );
            $ctx->add_syslinks('iconv');
            if ( $ctx->is_plat('macosx') ) {
                $ctx->add_frameworks(qw(Cocoa Carbon ForceFeedback IOKit));
            }
            else {
                $ctx->add_frameworks(qw(CoreBluetooth CoreGraphics CoreMotion OpenGLES UIKit));
            }
        }
    }
};
#
on_install sub ($ctx) {
    my @configs = ( '-DSDL_TEST_LIBRARY=OFF', '-DSDL_TESTS=OFF', '-DSDL_EXAMPLES=OFF' );
    #
    if ( $ctx->is_linux || $ctx->is_bsd || $ctx->is_cross ) {
        my $x11 = $ctx->option('x11') eq 'on';
        my $wld = $ctx->option('wayland') eq 'on';
        push @configs, '-DSDL_X11=' . ( $x11 ? 'ON' : 'OFF' ), '-DSDL_X11_SHARED=' . ( $ctx->option('x11_shared') ? 'ON' : 'OFF' ),
            '-DSDL_X11_XTEST=OFF', '-DSDL_WAYLAND=' . ( $wld ? 'ON' : 'OFF' ),
            '-DSDL_WAYLAND_SHARED=' . ( $ctx->option('wayland_shared') ? 'ON' : 'OFF' );
        if ( ( $ctx->is_linux || $ctx->is_bsd ) && !$x11 && !$wld ) {
            push @configs, '-DSDL_UNIX_CONSOLE_BUILD=ON';
        }
    }
    #
    if ( $ctx->is_wasm && $ctx->option('threads') ) {
        push @configs, '-DSDL_PTHREADS=ON';
    }
    #
    my @cflags;
    my @includedirs;
    for my $dep ( $ctx->deps ) {
        push @includedirs, $dep->include_dirs;
    }
    if (@includedirs) {
        my %seen;
        @includedirs = grep { !$seen{$_}++ } @includedirs;
        push @configs, '-DCMAKE_INCLUDE_PATH=' . join( ';', @includedirs );
        push @cflags,  map {"-I$_"} @includedirs;
    }
    #
    $ctx->cmake_install( \@configs, ( @cflags ? ( cflags => \@cflags ) : () ) );
};
#
on_test sub ($ctx) {
    my $hdr = File::Spec->catfile( $ctx->stage_dir, 'include', 'SDL3', 'SDL.h' );
    die "Missing SDL3/SDL.h at '$hdr'\n" unless -f $hdr;
    #
    $ctx->check_cxxsnippets(
        test => <<'CPP'
#include <SDL3/SDL.h>
int main(int argc, char** argv) {
    SDL_Init(0);
    SDL_Quit();
    return 0;
}
CPP
    );
};
