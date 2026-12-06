use v5.40;
use Test2::V0;
use File::Path        qw(make_path);
use File::Spec        ();
use File::Temp        qw(tempdir);
use IO::Compress::Zip qw(zip $ZipError);
use JSON::PP          qw(encode_json);
#
use blib;
use Exotic                   ();
use Exotic::Provider::Cargo  ();
use Exotic::Provider::Go     ();
use Exotic::Provider::Npm    ();
use Exotic::Provider::Uv     ();
use Exotic::Fetch            ();
use Exotic::Provider::Nix    ();
use Exotic::Provider::Nuget  ();
use Exotic::Provider::Pkg    ();
use Exotic::Provider::Winget ();
use Exotic::Resolver         ();
use Exotic::Spec             ();
use Exotic::Store            ();
my sub to_file_uri ($path) {
    ( my $p = $path ) =~ s{\\}{/}g;
    return $p =~ m{\A/} ? "file://$p" : "file:///$p";
}
subtest 'Winget provider: OS filter, show parsing & silent install' => sub {
    my @calls;
    my $wg = Exotic::Provider::Winget->new(
        bin_path   => 'mock-winget',
        cmd_runner => sub ( $mode, $cmd ) {
            push @calls, [ $mode, $cmd->@* ];
            return ( "Found CMake [Kitware.CMake]\r\nVersion: 4.5.1\r\nHomepage: https://cmake.org\r\n", 0 ) if $mode eq 'capture';
            return 1;
        }
    );
    ok $wg->supports_os('windows'), 'supports windows';
    ok !$wg->supports_os('linux'),  'rejects linux';
    ok $wg->is_system_mutating,     'winget is system-mutating';
    if ( $^O eq 'MSWin32' ) {
        my $r = $wg->install( Exotic::Spec->parse('winget::Kitware.CMake@>=4.0') );
        is $r->version,  '4.5.1',  'parsed winget Version';
        is $r->provider, 'winget', 'marked winget';
        my ($run) = grep { $_->[0] eq 'run' } @calls;
        like join( ' ', $run->@* ), qr/install --accept-package-agreements .* --silent --exact --id Kitware\.CMake --version 4\.5\.1/,
            'winget install args verified';
    }
};
subtest 'Pkg provider: FreeBSD OS filter & portrevision normalization' => sub {
    my @calls;
    my $pkg = Exotic::Provider::Pkg->new(
        bin_path   => 'mock-pkg',
        cmd_runner => sub ( $mode, $cmd ) {
            push @calls, [ $mode, $cmd->@* ];
            return ( "1.3.1_2|https://zlib.net\n", 0 ) if $mode eq 'capture';
            return 1;
        }
    );
    ok $pkg->supports_os('freebsd'),   'supports freebsd';
    ok $pkg->supports_os('dragonfly'), 'supports dragonfly';
    ok !$pkg->supports_os('windows'),  'rejects windows';
    ok $pkg->is_system_mutating,       'pkg is system-mutating';
};
subtest 'Nuget provider: v3 JSON API + pure-Perl .nupkg zip extraction into Store' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );

    # Create a realistic multi-entry native .nupkg zip archive
    my $nupkg = File::Spec->catfile( $tmp, 'mylib.1.2.3.nupkg' );
    my $z     = IO::Compress::Zip->new( $nupkg, Name => 'build/native/include/mylib.h' ) or die "zip failed: $ZipError";
    $z->print("/* mylib */\n");
    $z->newStream( Name => 'runtimes/linux-x64/native/libmylib.so' ) or die "zip newStream failed: $ZipError";
    $z->print("ELF-stub");
    $z->close or die "zip close failed: $ZipError";
    my $mock_http = bless { nupkg => $nupkg }, 'MockNugetHTTP';
    {

        package MockNugetHTTP;
        use File::Copy qw(copy);
        use JSON::PP   qw(encode_json);

        sub get ( $s, $url, $o ) {
            if ( $url eq 'https://api.nuget.org/v3-flatcontainer/mylib/index.json' ) {
                return { success => 1, status => 200, content => encode_json( { versions => [ '1.1.0', '1.2.3', '2.0.0' ] } ) };
            }
            return { success => 0, status => 404 };
        }

        sub mirror ( $s, $url, $dest ) {
            if ( $url eq 'https://api.nuget.org/v3-flatcontainer/mylib/1.2.3/mylib.1.2.3.nupkg' ) {
                copy( $s->{nupkg}, $dest ) or return { success => 0, status => 500, reason => $! };
                return { success => 1, status => 200 };
            }
            return { success => 0, status => 404, reason => 'Not Found' };
        }
    }
    my $fetch = Exotic::Fetch->new( download_dir => File::Spec->catdir( $tmp, 'dl' ), http_client => $mock_http );
    my $nuget = Exotic::Provider::Nuget->new( store => $store, fetch => $fetch, http_client => $mock_http );
    my $lin   = Exotic::Store->parse_target('linux-x86_64');
    my $info  = $nuget->info( Exotic::Spec->parse('nuget::MyLib@^1.2'), abi => $lin );
    is $info->version, '1.2.3', 'nuget picked 1.2.3 matching ^1.2';
    my $r = $nuget->install( Exotic::Spec->parse('nuget::MyLib@^1.2'), abi => $lin );
    ok -f File::Spec->catfile( $r->prefix, 'build', 'native', 'include', 'mylib.h' ), 'extracted native header';
    is [ $r->include_dirs ],   [ File::Spec->catdir( $r->prefix, 'build',    'native',    'include' ) ], 'discovered native include_dirs';
    is [ $r->lib_dirs ],       [ File::Spec->catdir( $r->prefix, 'runtimes', 'linux-x64', 'native' ) ],  'discovered native lib_dirs';
    is scalar( $r->ffi_libs ), 1, 'captured native shared library for FFI';
};
subtest 'Nix provider & Resolver/OS integration for Batch 2' => sub {
    my $nix = Exotic::Provider::Nix->new(
        bin_path   => 'mock-nix',
        cmd_runner => sub ( $mode, $cmd ) {
            return ( encode_json( { 'legacyPackages.x86_64-linux.zlib' => { pname => 'zlib', version => '1.3.1' } } ), 0 )
                if join( ' ', @$cmd ) =~ /search/;
            return ( '/nix/store/000-zlib-1.3.1', 0 );
        }
    );
    ok $nix->supports_os('linux'),    'nix supports linux';
    ok $nix->supports_os('darwin'),   'nix supports darwin';
    ok !$nix->supports_os('windows'), 'nix excludes windows';
    ok !$nix->is_system_mutating,     'nix is sandboxed';
    my $res = Exotic::Resolver->new( store => Exotic::Store->new( root => tempdir( CLEANUP => 1 ) ) );
    Exotic->set_resolver($res);
    ok $res->get_provider('winget') isa Exotic::Provider::Winget, 'resolver maps winget::';
    ok $res->get_provider('pkg') isa Exotic::Provider::Pkg,       'resolver maps pkg::';
    ok $res->get_provider('nuget') isa Exotic::Provider::Nuget,   'resolver maps nuget::';
    ok $res->get_provider('nix') isa Exotic::Provider::Nix,       'resolver maps nix::';
    my @win = map { $_->{id} } Exotic->providers( os => 'windows' );
    ok( ( grep { $_ eq 'winget' } @win ) && ( grep { $_ eq 'nuget' } @win ), 'Windows includes winget & nuget' );
    ok( !( grep { $_ eq 'pkg' } @win )   && !( grep { $_ eq 'nix' } @win ),  'Windows excludes pkg & nix' );
    my @bsd = map { $_->{id} } Exotic->providers( os => 'freebsd' );
    ok( ( grep { $_ eq 'pkg' } @bsd ) && !( grep { $_ eq 'winget' } @bsd ), 'FreeBSD includes pkg, excludes winget' );
    Exotic->reset_resolver;
};
subtest 'Cargo provider: search, exact pin, cross-target & store install' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    my @calls;
    my $cargo = Exotic::Provider::Cargo->new(
        bin_path   => 'mock-cargo',
        store      => $store,
        cmd_runner => sub ( $mode, $cmd ) {
            push @calls, [ $mode, $cmd->@* ];
            return ( qq{ripgrep = "14.1.0"    # fast grep\n}, 0 ) if $mode eq 'capture';
            return 1;
        }
    );
    ok $cargo->available && $cargo->supports_cross && !$cargo->is_system_mutating, 'cargo metadata';
    my $info = $cargo->info( Exotic::Spec->parse('cargo::ripgrep@^14.0') );
    is $info->version, '14.1.0', 'cargo search parsed version';
    my $host  = Exotic::Store->detect_abi;
    my $cross = ( $host->{os} eq 'linux' && $host->{arch} eq 'arm64' ) ? 'linux-x86_64' : 'linux-arm64';
    my $r     = $cargo->install( Exotic::Spec->parse('ripgrep@^14.0'), abi => Exotic::Store->parse_target($cross) );
    ok defined($r) && $r->source eq 'sandbox', 'cargo staged in store';
    my ($run) = grep { $_->[0] eq 'run' } @calls;
    like join( ' ', $run->@* ), qr/install ripgrep --version 14\.1\.0 --root .* --target /, 'passed --version, --root and --target';
};
subtest 'Go provider: module version list, GOBIN & cross GOOS/GOARCH' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    my @seen_env;
    my $go = Exotic::Provider::Go->new(
        bin_path   => 'mock-go',
        store      => $store,
        cmd_runner => sub ( $mode, $cmd ) {
            return ( 'github.com/junegunn/fzf v0.54.0 v0.55.1 v0.56.0', 0 ) if $mode eq 'capture';
            push @seen_env, { GOBIN => $ENV{GOBIN}, GOOS => $ENV{GOOS}, GOARCH => $ENV{GOARCH}, cmd => $cmd };
            return 1;
        }
    );
    my $info = $go->info( Exotic::Spec->parse('go::github.com/junegunn/fzf@~0.55.0') );
    is $info->version, '0.55.1', 'go picked highest tag matching ~0.55.0';
    my $r = $go->install( Exotic::Spec->parse('github.com/junegunn/fzf@~0.55.0'), abi => Exotic::Store->parse_target('darwin-arm64') );
    ok defined($r), 'go installed into store';
    is $seen_env[0]{GOOS},   'darwin', 'set GOOS=darwin';
    is $seen_env[0]{GOARCH}, 'arm64',  'set GOARCH=arm64';
    like $seen_env[0]{GOBIN}, qr/bin\z/, 'set GOBIN to staged bin dir';
    is $seen_env[0]{cmd}[2], 'github.com/junegunn/fzf@v0.55.1', 'installed exact tag';
};
subtest 'Uv provider: PyPI JSON resolution & isolated venv install' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    my @calls;
    my $mock_http = bless {}, 'MockPyPIHTTP';
    {

        package MockPyPIHTTP;
        use JSON::PP qw(encode_json);

        sub get ( $s, $url, $o ) {
            return {
                success => 1,
                status  => 200,
                content => encode_json(
                    {   info     => { version => '1.6.0', home_page => 'https://mesonbuild.com' },
                        releases => { '1.4.0' => [], '1.5.2' => [], '1.6.0' => [] }
                    }
                )
            };
        }
    }
    my $uv = Exotic::Provider::Uv->new(
        bin_path    => 'mock-uv',
        store       => $store,
        http_client => $mock_http,
        cmd_runner  => sub ( $mode, $cmd ) { push @calls, $cmd; return 1 }
    );
    my $r = $uv->install( Exotic::Spec->parse('uv::meson@~1.5.0') );
    is $r->version,    '1.5.2', 'uv resolved PyPI 1.5.2';
    is scalar(@calls), 2,       'uv ran venv + pip install';
    like join( ' ', $calls[0]->@* ), qr/^mock-uv venv /,                                  'created venv';
    like join( ' ', $calls[1]->@* ), qr/^mock-uv pip install --python .* meson==1\.5\.2/, 'installed pinned version into venv';
};
subtest 'Npm provider: npm view JSON & bun/npm install' => sub {
    my $tmp   = tempdir( CLEANUP => 1 );
    my $store = Exotic::Store->new( root => File::Spec->catdir( $tmp, 'store' ) );
    my @calls;
    my $npm = Exotic::Provider::Npm->new(
        bin_path   => 'mock-npm',
        store      => $store,
        cmd_runner => sub ( $mode, $cmd ) {
            return ( encode_json( [ '0.23.0', '0.24.0', '0.24.2', '0.25.0' ] ), 0 ) if $mode eq 'capture';
            push @calls, $cmd;
            return 1;
        }
    );
    my $r = $npm->install( Exotic::Spec->parse('npm::esbuild@^0.24.0') );
    is $r->version, '0.24.2', 'npm picked 0.24.2';
    like join( ' ', $calls[0]->@* ), qr/install --no-save --prefix .* esbuild\@0\.24\.2/, 'npm installed into isolated prefix';
    like( ( $r->bin_dirs )[0], qr/node_modules[\\\/]\.bin\z/, 'exposed node_modules/.bin' );

    # Resolver aliases
    my $res = Exotic::Resolver->new( store => $store );
    ok $res->get_provider('cargo') isa Exotic::Provider::Cargo, 'cargo:: mapped';
    ok $res->get_provider('go') isa Exotic::Provider::Go,       'go:: mapped';
    ok $res->get_provider('uv') isa Exotic::Provider::Uv,       'uv:: mapped';
    ok $res->get_provider('pip') isa Exotic::Provider::Uv,      'pip:: alias mapped';
    ok $res->get_provider('npm') isa Exotic::Provider::Npm,     'npm:: mapped';
    ok $res->get_provider('bun') isa Exotic::Provider::Npm,     'bun:: alias mapped';
};
done_testing;
