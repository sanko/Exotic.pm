use v5.40;
use File::Spec ();
use Exotic::Recipe;
name 'libsdl3';
kind 'library';
description 'Simple DirectMedia Layer 3';
homepage 'https://libsdl.org';
license 'Zlib';
driver 'cmake';
option 'shared'  => ( type => 'bool',     default => true, desc => 'Build shared library' );
option 'wayland' => ( type => 'tristate', default => 'auto', desc => 'Enable Wayland video driver' );
option 'x11'     => ( type => 'tristate', default => 'auto', desc => 'Enable X11 video driver' );
version '3.2.18' => {
    url              => 'https://github.com/libsdl-org/SDL/releases/download/release-3.2.18/SDL3-3.2.18.tar.gz',
    sha256           => '1a775bde924397a8e0c08bfda198926c17be859d0288ad0dec1dea1b2ee04f8f',
    strip_components => 1,
    cmake_args       => [ '-DSDL_TESTS=OFF', '-DSDL_EXAMPLES=OFF' ]
};
requires_tool 'cmake@>=3.16';
requires_tool 'ninja';
on_test sub ($ctx) {
    my $hdr = File::Spec->catfile( $ctx->stage_dir, 'include', 'SDL3', 'SDL.h' );
    die "Missing SDL3/SDL.h at '$hdr'\n" unless -f $hdr;
};
