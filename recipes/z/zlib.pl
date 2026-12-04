use v5.40;
use File::Spec ();
use Exotic::Recipe;
name 'zlib';
kind 'library';
description 'A massively spiffy yet delicately unobtrusive compression library';
homepage 'https://zlib.net';
license 'Zlib';
driver 'cmake';
option 'shared' => ( type => 'bool', default => true, desc => 'Build shared library' );
version '1.3.1' => {
    url              => 'https://github.com/madler/zlib/releases/download/v1.3.1/zlib-1.3.1.tar.gz',
    sha256           => '9a93b2b7dfdac77ceba5a558a580e74667dd6fede4585b91eefb60f03b72df23',
    strip_components => 1
};
requires_tool 'cmake@>=3.15';
on_test sub ($ctx) {
    my $hdr = File::Spec->catfile( $ctx->stage_dir, 'include', 'zlib.h' );
    die "Missing zlib.h at '$hdr'\n" unless -f $hdr;
};
