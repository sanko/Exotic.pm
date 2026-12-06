use v5.40;
use Test2::V0 -no_srand => true;
use blib;
use Exotic::Recipe;
use Exotic::Receipt;
use Exotic::Store;
my $rec = Exotic::Recipe->load_file('recipes/l/libsdl3.pl');

# 1. Archive + GitHub fallback wiring
{
    my $r = $rec->resolve( spec => 'libsdl3@3.4.20', target => 'linux-x86_64-shared' );
    is $r->version, '3.4.20', 'resolved latest 3.4.20';
    like $r->source->{url}, qr/SDL3-3\.4\.20\.zip\z/, 'primary archive URL expanded';
    is scalar( $r->source->{mirror_urls}->@* ), 2,                'two archive mirrors';
    is $r->source->{git_fallback}{ref},         'release-3.4.20', 'github tag fallback attached';
    like $r->source->{git_fallback}{git_url}, qr/libsdl-org\/SDL\.git\z/, 'github git_url fallback';
}

# 2. Windows static: ninja tool + policy + syslinks
{
    my $r = $rec->resolve( spec => 'libsdl3[-shared]', target => 'windows-x86_64-msvc-static' );
    is $r->abi->{linkage}, 'static', 'windows static linkage';
    ok $r->policy('package.cmake_generator.ninja'),         'ninja generator policy set';
    ok +( grep { $_->name eq 'ninja' } $r->requires_tool ), 'ninja added as tool';
    ok +( grep { $_ eq 'user32' } $r->syslinks ),           'windows syslinks present';
}

# 3. Linux private X11/Wayland deps
{
    my $r = $rec->resolve( spec => 'libsdl3[+x11,+wayland]', target => 'linux-x86_64-shared' );
    ok $r->is_private_dep('libx11'),  'libx11 is private when x11_shared';
    ok $r->is_private_dep('wayland'), 'wayland is private when wayland_shared';
    my $r_pub = $rec->resolve( spec => 'libsdl3[+wayland,-wayland_shared]', target => 'linux-x86_64-shared' );
    ok !$r_pub->is_private_dep('wayland'), 'wayland is public when -wayland_shared';
}

# 4. macOS & iOS static frameworks -> Receipt ldflags_list / libs_string
{
    my $mac = $rec->resolve( spec => 'libsdl3[-shared]', target => 'darwin-arm64-static' );
    ok +( grep { $_ eq 'Cocoa' } $mac->frameworks ), 'macOS Cocoa framework';
    ok +( grep { $_ eq 'Metal' } $mac->frameworks ), 'macOS Metal framework';
    ok +( grep { $_ eq 'iconv' } $mac->syslinks ),   'macOS iconv syslink';
    my $receipt = Exotic::Receipt->new(
        name        => 'libsdl3',
        version     => $mac->version,
        abi_key     => 'darwin-arm64-static',
        static_libs => ['/tmp/store/lib/libSDL3.a'],
        libs        => [ 'SDL3', $mac->syslinks ],
        frameworks  => [ $mac->frameworks ]
    );
    my $lstr = $receipt->libs_string( static => 1 );
    like $lstr, qr/-framework Cocoa/, 'macOS libs_string emits -framework Cocoa';
    like $lstr, qr/-liconv/,          'macOS libs_string preserves static syslink -liconv';
    my $ios = $rec->resolve( spec => 'libsdl3[-shared]', target => 'iphoneos-arm64-static' );
    ok +( grep { $_ eq 'UIKit' } $ios->frameworks ), 'iOS UIKit framework';
    ok !( grep { $_ eq 'Cocoa' } $ios->frameworks ), 'iOS excludes Cocoa';
}

# 5. Android & WASM
{
    my $and = $rec->resolve( spec => 'libsdl3[-shared]', target => 'android-arm64-static' );
    ok +( grep { $_ eq 'OpenSLES' } $and->syslinks ), 'Android OpenSLES syslink';
    my $wasm = $rec->resolve( spec => 'libsdl3[-shared,+threads]', target => 'wasm-wasm32-static' );
    ok +( grep { $_ eq '-sUSE_SDL=0' } $wasm->cflags ), 'WASM -sUSE_SDL=0 cflag';
    ok +( grep { $_ eq '-pthread' } $wasm->cflags ),    'WASM -pthread cflag';
    ok +( grep { $_ eq '-pthread' } $wasm->ldflags ),   'WASM -pthread ldflag';
}
done_testing;
