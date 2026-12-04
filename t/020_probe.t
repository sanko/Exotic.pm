use v5.40;
use Test2::V0 -no_srand => true;
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempdir);
#
use blib;
use Exotic::Probe ();
#
my sub write_text ( $path, $content ) {
    open my $fh, '>:raw', $path or die "Cannot write '$path': $!";
    print {$fh} $content;
    close $fh;
}
subtest 'Pure-Perl pkg-config (.pc) probing & transitive Requires' => sub {
    my $tmp    = tempdir( CLEANUP => 1 );
    my $pc_dir = File::Spec->catdir( $tmp, 'lib', 'pkgconfig' );
    make_path($pc_dir);

    # Dependency: zlib.pc (with line continuation and distro-style version)
    write_text( File::Spec->catfile( $pc_dir, 'zlib.pc' ), <<'PC' );
# zlib pkg-config file
prefix=${pcfiledir}/../..
libdir=${prefix}/lib
includedir=${prefix}/include

Name: zlib
Description: zlib compression library
Version: 1:1.2.13+dfsg-1ubuntu2
Libs: -L${libdir} \
      -lz
Cflags: -I${includedir}
PC

    # Dependent: libsdl3.pc requiring zlib >= 1.2
    write_text( File::Spec->catfile( $pc_dir, 'libsdl3.pc' ), <<'PC' );
prefix=${pcfiledir}/../..
libdir=${prefix}/lib
includedir=${prefix}/include

Name: sdl3
Version: 3.2.0
Requires: zlib >= 1.2.0
Libs: -L${libdir} -lSDL3 -pthread
Cflags: -I${includedir} -I"${prefix}/include/SDL3" -D_REENTRANT
PC
    #
    my $probe = Exotic::Probe->new( pkgconfig_dirs => [$pc_dir], use_default_paths => false );
    #
    my $r = $probe->probe('pkgconfig::libsdl3@>=3.0, <4.0');
    ok defined($r) && $r isa Exotic::Receipt, 'resolved libsdl3 via .pc';
    is $r->source,                 'system',        'marked as system source';
    is $r->provider,               'pkgconfig',     'provider is pkgconfig';
    is $r->version,                '3.2.0',         'version extracted';
    is [ $r->libs ],               [ 'SDL3', 'z' ], 'transitive libs resolved in link order';
    is [ $r->defines ],            ['_REENTRANT'],  'defines extracted';
    is [ $r->ldflags ],            ['-pthread'],    'extra ldflags extracted';
    is scalar( $r->include_dirs ), 2,               'both normal and quoted include_dirs extracted';

    # Exact version mismatch falls through (returns undef)
    ok !defined( $probe->probe('libsdl3@3.1.0') ), 'rejects incompatible version pin';

    # Missing transitive dep rejects parent .pc
    write_text( File::Spec->catfile( $pc_dir, 'broken.pc' ), <<'PC' );
Name: broken
Version: 1.0.0
Requires: nonexistent >= 1.0
Libs: -lbroken
PC
    ok !defined( $probe->probe('pkgconfig::broken') ), 'rejects .pc with unsatisfied Requires';
};
subtest 'PATH binary probing & multi-entry version resolution' => sub {
    my $tmp     = tempdir( CLEANUP => 1 );
    my $old_bin = File::Spec->catdir( $tmp, 'old', 'bin' );
    my $new_bin = File::Spec->catdir( $tmp, 'new', 'bin' );
    make_path( $old_bin, $new_bin );
    #
    my sub make_shim ( $dir, $name, $ver ) {
        if ( $^O eq 'MSWin32' ) {
            my $bat = File::Spec->catfile( $dir, "$name.bat" );
            write_text( $bat, "\@echo off\r\necho $name version $ver\r\n" );
            return $bat;
        }
        my $sh = File::Spec->catfile( $dir, $name );
        write_text( $sh, "#!/bin/sh\necho \"$name version $ver\"\n" );
        chmod 0755, $sh or die $!;
        return $sh;
    }
    #
    make_shim( $old_bin, 'ninja', '1.10.2' );
    make_shim( $new_bin, 'ninja', '1.12.1' );
    #
    my $probe = Exotic::Probe->new( path_dirs => [ $old_bin, $new_bin ], use_default_paths => false );

    # Unqualified picks first in PATH
    my $first = $probe->probe('ninja');
    ok defined($first), 'found unqualified binary';
    is $first->kind,    'binary',                          'kind is binary';
    is $first->source,  'system',                          'source is system';
    is $first->version, '1.10.2',                          'detected first PATH entry version';
    is $first->prefix,  File::Spec->catdir( $tmp, 'old' ), 'inferred parent prefix from bin dir';

    # Versioned skips 1.10.2 and resolves 1.12.1 further down PATH
    my $newer = $probe->probe('ninja@>=1.12');
    ok defined($newer), 'found newer binary further down PATH';
    is $newer->version,      '1.12.1',                            'matched 1.12.1';
    is [ $newer->bin_dirs ], [ File::Spec->canonpath($new_bin) ], 'bin_dirs points to newer dir';

    # Unsatisfied version returns undef
    ok !defined( $probe->probe('ninja@>=2.0') ), 'returns undef when no binary satisfies version';
};
subtest 'Header & library file fallback probe' => sub {
    my $tmp     = tempdir( CLEANUP => 1 );
    my $inc_dir = File::Spec->catdir( $tmp, 'include' );
    my $lib_dir = File::Spec->catdir( $tmp, 'lib' );
    make_path( $inc_dir, $lib_dir );
    #
    write_text( File::Spec->catfile( $inc_dir, 'foo.h' ), "int foo(void);\n" );
    my $lib_file = $^O eq 'MSWin32' ? File::Spec->catfile( $lib_dir, 'foo.dll' ) :
        ( $^O eq 'darwin' ? File::Spec->catfile( $lib_dir, 'libfoo.dylib' ) : File::Spec->catfile( $lib_dir, 'libfoo.so' ) );
    write_text( $lib_file, 'stub' );
    #
    my $probe = Exotic::Probe->new( include_dirs => [$inc_dir], lib_dirs => [$lib_dir], use_default_paths => false );
    #
    my $r = $probe->probe( 'foo', headers => ['foo.h'], lib_names => ['foo'] );
    ok defined($r), 'file probe succeeded without .pc';
    is $r->kind,             'library',   'kind is library';
    is [ $r->include_dirs ], [$inc_dir],  'include_dirs populated';
    is [ $r->ffi_libs ],     [$lib_file], 'shared_libs populated';

    # Versioned requests must NOT blindly match unversioned file probe
    ok !defined( $probe->probe( 'foo@>=1.0', headers => ['foo.h'], lib_names => ['foo'] ) ), 'file probe declines versioned request';
};
subtest 'Cross-target Linux sysroot probing from any host' => sub {
    my $sysroot = tempdir( CLEANUP => 1 );
    my $pc_dir  = File::Spec->catdir( $sysroot, 'usr', 'lib', 'x86_64-linux-gnu', 'pkgconfig' );
    make_path($pc_dir);
    write_text( File::Spec->catfile( $pc_dir, 'zlib.pc' ), <<'PC' );
prefix=/usr
libdir=${prefix}/lib/x86_64-linux-gnu
includedir=${prefix}/include

Name: zlib
Version: 1.3.1
Libs: -L${libdir} -lz
Cflags: -I${includedir}
PC
    my $probe = Exotic::Probe->new( os => 'linux', arch => 'x86_64', sysroot => $sysroot );
    my $r     = $probe->probe('zlib@>=1.3');
    ok defined($r), 'found Linux zlib inside sysroot';
    is [ $r->include_dirs ], [ File::Spec->catdir( $sysroot, 'usr', 'include' ) ], 'sysroot prefixed /usr/include';
    is [ $r->lib_dirs ], [ File::Spec->catdir( $sysroot, 'usr', 'lib', 'x86_64-linux-gnu' ) ], 'sysroot prefixed multiarch libdir';
    is [ $r->ldflags_list( os => 'linux' ) ], [ '-L' . File::Spec->catdir( $sysroot, 'usr', 'lib', 'x86_64-linux-gnu' ) ],
        'system receipt omits sandbox rpath';

    # Host PATH binaries must not leak into a cross-target probe
    ok !defined( $probe->probe('perl') ), 'cross-target binary probe does not leak host binaries';
};
#
done_testing;
