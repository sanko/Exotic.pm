use v5.40;
use Test2::V0;
use File::Spec ();
use File::Temp qw(tempdir);
use JSON::PP   qw(encode_json);
#
use blib;
use Exotic::Provider::Cargo ();
use Exotic::Provider::Go    ();
use Exotic::Provider::Npm   ();
use Exotic::Provider::Uv    ();
use Exotic::Resolver        ();
use Exotic::Spec            ();
use Exotic::Store           ();

subtest 'Cargo provider: search, exact pin, cross-target & store install' => sub {
    my $tmp   = tempdir(CLEANUP => 1);
    my $store = Exotic::Store->new(root => File::Spec->catdir($tmp, 'store'));
    my @calls;

    my $cargo = Exotic::Provider::Cargo->new(
        bin_path   => 'mock-cargo',
        store      => $store,
        cmd_runner => sub ($mode, $cmd) {
            push @calls, [$mode, $cmd->@*];
            return (qq{ripgrep = "14.1.0"    # fast grep\n}, 0) if $mode eq 'capture';
            return 1;
        },
    );

    ok $cargo->available && $cargo->supports_cross && !$cargo->is_system_mutating, 'cargo metadata';
    my $info = $cargo->info(Exotic::Spec->parse('cargo::ripgrep@^14.0'));
    is $info->version, '14.1.0', 'cargo search parsed version';

    my $host = Exotic::Store->detect_abi;
    my $cross = ($host->{os} eq 'linux' && $host->{arch} eq 'arm64') ? 'linux-x86_64' : 'linux-arm64';
    my $r = $cargo->install(Exotic::Spec->parse('ripgrep@^14.0'), abi => Exotic::Store->parse_target($cross));
    ok defined($r) && $r->source eq 'sandbox', 'cargo staged in store';

    my ($run) = grep { $_->[0] eq 'run' } @calls;
    like join(' ', $run->@*), qr/install ripgrep --version 14\.1\.0 --root .* --target /, 'passed --version, --root and --target';
};

subtest 'Go provider: module version list, GOBIN & cross GOOS/GOARCH' => sub {
    my $tmp   = tempdir(CLEANUP => 1);
    my $store = Exotic::Store->new(root => File::Spec->catdir($tmp, 'store'));
    my @seen_env;

    my $go = Exotic::Provider::Go->new(
        bin_path   => 'mock-go',
        store      => $store,
        cmd_runner => sub ($mode, $cmd) {
            return ('github.com/junegunn/fzf v0.54.0 v0.55.1 v0.56.0', 0) if $mode eq 'capture';
            push @seen_env, { GOBIN => $ENV{GOBIN}, GOOS => $ENV{GOOS}, GOARCH => $ENV{GOARCH}, cmd => $cmd };
            return 1;
        },
    );

    my $info = $go->info(Exotic::Spec->parse('go::github.com/junegunn/fzf@~0.55.0'));
    is $info->version, '0.55.1', 'go picked highest tag matching ~0.55.0';

    my $r = $go->install(Exotic::Spec->parse('github.com/junegunn/fzf@~0.55.0'),
        abi => Exotic::Store->parse_target('darwin-arm64'));
    ok defined($r), 'go installed into store';
    is $seen_env[0]{GOOS},   'darwin', 'set GOOS=darwin';
    is $seen_env[0]{GOARCH}, 'arm64',  'set GOARCH=arm64';
    like $seen_env[0]{GOBIN}, qr/bin\z/, 'set GOBIN to staged bin dir';
    is $seen_env[0]{cmd}[2], 'github.com/junegunn/fzf@v0.55.1', 'installed exact tag';
};

subtest 'Uv provider: PyPI JSON resolution & isolated venv install' => sub {
    my $tmp   = tempdir(CLEANUP => 1);
    my $store = Exotic::Store->new(root => File::Spec->catdir($tmp, 'store'));
    my @calls;

    my $mock_http = bless {}, 'MockPyPIHTTP';
    {
        package MockPyPIHTTP;
        use JSON::PP qw(encode_json);
        sub get ($s, $url, $o) {
            return {
                success => 1,
                status  => 200,
                content => encode_json({
                    info     => { version => '1.6.0', home_page => 'https://mesonbuild.com' },
                    releases => { '1.4.0' => [], '1.5.2' => [], '1.6.0' => [] },
                }),
            };
        }
    }

    my $uv = Exotic::Provider::Uv->new(
        bin_path    => 'mock-uv',
        store       => $store,
        http_client => $mock_http,
        cmd_runner  => sub ($mode, $cmd) { push @calls, $cmd; return 1 },
    );

    my $r = $uv->install(Exotic::Spec->parse('uv::meson@~1.5.0'));
    is $r->version, '1.5.2', 'uv resolved PyPI 1.5.2';
    is scalar(@calls), 2, 'uv ran venv + pip install';
    like join(' ', $calls[0]->@*), qr/^mock-uv venv /, 'created venv';
    like join(' ', $calls[1]->@*), qr/^mock-uv pip install --python .* meson==1\.5\.2/, 'installed pinned version into venv';
};

subtest 'Npm provider: npm view JSON & bun/npm install' => sub {
    my $tmp   = tempdir(CLEANUP => 1);
    my $store = Exotic::Store->new(root => File::Spec->catdir($tmp, 'store'));
    my @calls;

    my $npm = Exotic::Provider::Npm->new(
        bin_path   => 'mock-npm',
        store      => $store,
        cmd_runner => sub ($mode, $cmd) {
            return (encode_json(['0.23.0', '0.24.0', '0.24.2', '0.25.0']), 0) if $mode eq 'capture';
            push @calls, $cmd;
            return 1;
        },
    );

    my $r = $npm->install(Exotic::Spec->parse('npm::esbuild@^0.24.0'));
    is $r->version, '0.24.2', 'npm picked 0.24.2';
    like join(' ', $calls[0]->@*), qr/install --no-save --prefix .* esbuild\@0\.24\.2/, 'npm installed into isolated prefix';
    like(($r->bin_dirs)[0], qr/node_modules[\\\/]\.bin\z/, 'exposed node_modules/.bin');

    # Resolver aliases
    my $res = Exotic::Resolver->new(store => $store);
    ok $res->get_provider('cargo') isa Exotic::Provider::Cargo, 'cargo:: mapped';
    ok $res->get_provider('go')    isa Exotic::Provider::Go,    'go:: mapped';
    ok $res->get_provider('uv')    isa Exotic::Provider::Uv,    'uv:: mapped';
    ok $res->get_provider('pip')   isa Exotic::Provider::Uv,    'pip:: alias mapped';
    ok $res->get_provider('npm')   isa Exotic::Provider::Npm,   'npm:: mapped';
    ok $res->get_provider('bun')   isa Exotic::Provider::Npm,   'bun:: alias mapped';
};

done_testing;
