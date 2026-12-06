use v5.40;
use Test2::V0 -no_srand => 1;
use experimental 'builtin';
use builtin    qw[is_bool];
use File::Temp qw[tempdir];
use File::Spec ();
#
use blib;
use Exotic::Receipt ();
#
subtest 'Construction, defaults & validation' => sub {
    my @inc = ('/opt/sdl3/include');
    my %opt = ( shared => true, x11 => false, jobs => '0' );
    #
    my $r = Exotic::Receipt->new( name => 'libsdl3', version => '3.2.0', provider => 'RECIPE', include_dirs => \@inc, options => \%opt );
    #
    ok $r isa Exotic::Receipt, 'perlclass instance created';
    is $r->schema_version, 1,         'default schema_version';
    is $r->kind,           'library', 'default kind';
    is $r->source,         'sandbox', 'default source';
    is $r->provider,       'recipe',  'provider normalized lowercase';

    # Mutating original input refs must not mutate receipt
    push @inc, '/mutated';
    $opt{shared} = false;
    is [ $r->include_dirs ], ['/opt/sdl3/include'], 'include_dirs defensively copied';
    ok $r->options->{shared}, 'options defensively copied';
    #
    like dies { Exotic::Receipt->new( name => '' ) }, qr[non-empty], 'rejects empty name';
    like dies { Exotic::Receipt->new( name => 'x', kind   => 'bogus' ) }, qr[Invalid receipt kind],   'rejects invalid kind';
    like dies { Exotic::Receipt->new( name => 'x', source => 'cloud' ) }, qr[Invalid receipt source], 'rejects invalid source';
};
subtest 'JSON & file round-trip preserving core booleans' => sub {
    my $orig = Exotic::Receipt->new(
        name         => 'curl',
        version      => '8.10.1',
        kind         => 'library',
        source       => 'sandbox',
        provider     => 'recipe',
        abi_key      => 'linux-x86_64-shared',
        digest       => 'a1b2c3d4',
        prefix       => '/store/curl/8.10.1/linux-x86_64-shared-a1b2c3d4',
        include_dirs => ['/store/curl/include'],
        lib_dirs     => ['/store/curl/lib'],
        libs         => ['curl'],
        shared_libs  => ['/store/curl/lib/libcurl.so.4'],
        options      => { shared => true, http2 => false, ssl => 'openssl', jobs => '0' },
        dependencies => ['zlib-1.3.1-99887766'],
        env          => { CURL_CA_BUNDLE => '/etc/ssl/cert.pem' }
    );
    #
    my $json = $orig->to_json( pretty => true );
    like $json, qr/"shared"\s*:\s*true/, 'true encoded as JSON true';
    like $json, qr/"http2"\s*:\s*false/, 'false encoded as JSON false';
    like $json, qr/"jobs"\s*:\s*"0"/,    'string "0" stays string';
    #
    my $tmp  = tempdir( CLEANUP => 1 );
    my $file = File::Spec->catfile( $tmp, '.exotic', 'receipt.json' );
    $orig->write_file($file);
    ok -f $file, 'receipt.json written atomically';
    #
    my $loaded = Exotic::Receipt->read_file($file);
    is $loaded->name,    'curl',     'name round-tripped';
    is $loaded->version, '8.10.1',   'version round-tripped';
    is $loaded->digest,  'a1b2c3d4', 'digest round-tripped';
    #
    my $opts = $loaded->options;
    ok is_bool( $opts->{shared} ) && $opts->{shared},      'true bool round-tripped as core bool';
    ok is_bool( $opts->{http2} )  && !$opts->{http2},      'false bool round-tripped as core bool';
    ok !is_bool( $opts->{jobs} )  && $opts->{jobs} eq '0', 'string "0" not coerced to bool';
    is $loaded->env->{CURL_CA_BUNDLE}, '/etc/ssl/cert.pem', 'env round-tripped';
};
subtest 'Compiler, linker, XS & FFI projections' => sub {
    my $r = Exotic::Receipt->new(
        name         => 'libsdl3',
        version      => '3.2.0',
        source       => 'sandbox',
        include_dirs => ['/opt/my lib/include'],
        defines      => [ 'SDL_MAIN_HANDLED', '-D_REENTRANT' ],
        cflags       => ['-pthread'],
        lib_dirs     => ['/opt/my lib/lib'],
        ldflags      => ['-pthread'],
        libs         => [ 'SDL3', '-lm' ],
        shared_libs  => ['/opt/my lib/lib/libSDL3.so'],
        static_libs  => ['/opt/my lib/lib/libSDL3.a']
    );
    #
    is [ $r->cflags_list ], [ '-I/opt/my lib/include', '-DSDL_MAIN_HANDLED', '-D_REENTRANT', '-pthread' ], 'POSIX cflags_list';
    is $r->cflags_string,   '"-I/opt/my lib/include" -DSDL_MAIN_HANDLED -D_REENTRANT -pthread',            'space-containing flag quoted';
    is [ $r->cflags_list( msvc => true ) ], [ '/I/opt/my lib/include', '/DSDL_MAIN_HANDLED', '-D_REENTRANT', '-pthread' ], 'MSVC cflags_list';
    is [ $r->link_flags_list( os => 'linux' ) ], [ '-L/opt/my lib/lib', '-Wl,-rpath,/opt/my lib/lib', '-pthread', '-lSDL3', '-lm' ],
        'sandboxed Linux build includes rpath and normalizes -l';
    is [ $r->link_flags_list( os => 'linux', static => true ) ], [ '-L/opt/my lib/lib', '-pthread', '/opt/my lib/lib/libSDL3.a', '-lSDL3', '-lm' ],
        'static mode omits rpath and uses static_libs';
    is [ $r->link_flags_list( msvc => true ) ], [ '/LIBPATH:/opt/my lib/lib', '-pthread', 'SDL3.lib', 'm.lib' ], 'MSVC linker flags & .lib suffix';
    my %xs = $r->xs_args( os => 'linux' );
    is $xs{INC}, '"-I/opt/my lib/include" -DSDL_MAIN_HANDLED -D_REENTRANT -pthread', 'XS INC';
    like $xs{LIBS}[0], qr/-Wl,-rpath,.*-lSDL3 -lm/, 'XS LIBS';
    is [ $r->ffi_libs ],       ['/opt/my lib/lib/libSDL3.so'], 'ffi_libs';
    is $r->primary_shared_lib, '/opt/my lib/lib/libSDL3.so',   'primary_shared_lib';
    my $sys = Exotic::Receipt->new( name => 'zlib', source => 'system', lib_dirs => ['/usr/lib'], libs => ['z'] );
    is [ $sys->ldflags_list( os => 'linux' ) ], ['-L/usr/lib'], 'system source skips rpath';
};
subtest 'Runtime env merging & dependency closure' => sub {
    my $zlib = Exotic::Receipt->new( name => 'zlib', include_dirs => ['/store/zlib/include'], lib_dirs => ['/store/zlib/lib'], libs => ['z'] );
    my $libpng
        = Exotic::Receipt->new( name => 'libpng', include_dirs => ['/store/png/include'], lib_dirs => ['/store/png/lib'], libs => [ 'png16', 'z' ] );
    my $sdl3 = Exotic::Receipt->new(
        name              => 'libsdl3',
        bin_dirs          => ['/store/sdl3/bin'],
        include_dirs      => ['/store/sdl3/include'],
        lib_dirs          => ['/store/sdl3/lib'],
        pkgconfig_dirs    => ['/store/sdl3/lib/pkgconfig'],
        cmake_prefix_dirs => ['/store/sdl3'],
        libs              => ['SDL3'],
        env               => { SDL_VIDEODRIVER => 'wayland' }
    );
    #
    my $combined = $sdl3->combine( $libpng, $zlib );
    is [ $combined->include_dirs ], [ '/store/sdl3/include', '/store/png/include', '/store/zlib/include' ], 'include_dirs merged dependent-first';
    is [ $combined->libs ],         [ 'SDL3',                'png16', 'z' ], 'libs deduplicated keeping last occurrence for static linkers';
    #
    my $lin_env = $combined->build_env( { PATH => '/usr/bin:/store/sdl3/bin' }, os => 'linux', path_sep => ':' );
    is $lin_env->{PATH},              '/store/sdl3/bin:/usr/bin',                       'PATH prepended & deduplicated';
    is $lin_env->{LD_LIBRARY_PATH},   '/store/sdl3/lib:/store/png/lib:/store/zlib/lib', 'Linux LD_LIBRARY_PATH';
    is $lin_env->{PKG_CONFIG_PATH},   '/store/sdl3/lib/pkgconfig',                      'PKG_CONFIG_PATH set';
    is $lin_env->{CMAKE_PREFIX_PATH}, '/store/sdl3',                                    'CMAKE_PREFIX_PATH set';
    is $lin_env->{SDL_VIDEODRIVER},   'wayland',                                        'custom env propagated';
    #
    my $win_env = $combined->build_env( { PATH => 'C:\\Windows\\System32' }, os => 'MSWin32', path_sep => ';' );
    is $win_env->{PATH}, '/store/sdl3/bin;/store/sdl3/lib;/store/png/lib;/store/zlib/lib;C:\\Windows\\System32',
        'Windows prepends bin_dirs and lib_dirs to PATH';
};
#
done_testing;
