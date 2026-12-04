use v5.40;
use Test2::V0 -no_srand => true;
use File::Spec ();
use JSON::PP   qw(encode_json);

#
use blib;
use Exotic::Provider::Conda ();
use Exotic::Provider::Conan ();
use Exotic::Provider::Scoop ();
use Exotic::Spec            ();
use Exotic::Store           ();

subtest 'Exotic::Provider::Conda: platform mapping, search JSON & install command' => sub {
    my @calls;
    my $mock_runner = sub ($mode, $cmd_aref) {
        push @calls, [ $mode, $cmd_aref->@* ];
        if ($mode eq 'capture') {
            my $json = encode_json({
                ffmpeg => [
                    { version => '6.1.1', home => 'https://ffmpeg.org' },
                    { version => '7.0.2', home => 'https://ffmpeg.org' },
                    { version => '4.4.2', home => 'https://ffmpeg.org' },
                ],
            });
            return ($json, 0);
        }
        return 1;
    };

    my $conda = Exotic::Provider::Conda->new(
        bin_path   => 'mock-conda',
        cmd_runner => $mock_runner,
    );

    ok $conda->available,      'conda is available with injected bin_path';
    ok $conda->supports_cross, 'conda supports cross';
    ok !$conda->is_system_mutating, 'conda is sandboxed';

    my $r = $conda->info(Exotic::Spec->parse('conda::ffmpeg@>=6.0, <7.0'));
    ok defined($r), 'conda info matched version';
    is $r->version, '6.1.1', 'picked highest version satisfying constraint';
    is $r->provider, 'conda', 'receipt marked conda';

    @calls = ();
    my $target_abi = Exotic::Store->parse_target('linux-arm64');
    my $inst_r = $conda->install(Exotic::Spec->parse('ffmpeg@6.1.1'), abi => $target_abi, prefix => '/tmp/conda_env');
    ok defined($inst_r), 'conda install succeeded';

    my ($run_call) = grep { $_->[0] eq 'run' } @calls;
    ok defined($run_call), 'conda run_cmd invoked';
    my $cmd_str = join(' ', $run_call->@*);
    like $cmd_str, qr/create -y -c conda-forge/, 'conda create command passed';
    like $cmd_str, qr/--platform linux-aarch64/, 'cross target mapped to conda linux-aarch64';
    like $cmd_str, qr/-p \S+conda_env/,          'prefix passed to conda create';
    like $cmd_str, qr/ffmpeg=6\.1\.1/,           'exact package=version requested';
};

subtest 'Exotic::Provider::Conan: settings mapping, list JSON & install command' => sub {
    my @calls;
    my $mock_runner = sub ($mode, $cmd_aref) {
        push @calls, [ $mode, $cmd_aref->@* ];
        if ($mode eq 'capture') {
            my $json = encode_json({
                conancenter => {
                    'zlib/1.2.13' => {},
                    'zlib/1.3.1'  => {},
                },
            });
            return ($json, 0);
        }
        return 1;
    };

    my $conan = Exotic::Provider::Conan->new(
        bin_path   => 'mock-conan',
        cmd_runner => $mock_runner,
    );

    ok $conan->available,      'conan available';
    ok $conan->supports_cross, 'conan supports cross';

    my $r = $conan->info(Exotic::Spec->parse('conan::zlib@^1.3'));
    ok defined($r), 'conan info resolved';
    is $r->version, '1.3.1', 'conan picked 1.3.1';

    @calls = ();
    my $target_abi = Exotic::Store->parse_target('windows-x86_64');
    my $inst_r = $conan->install(Exotic::Spec->parse('zlib@1.3.1'), abi => $target_abi, prefix => '/tmp/conan_pkg');
    ok defined($inst_r), 'conan install succeeded';

    my ($run_call) = grep { $_->[0] eq 'run' } @calls;
    my $cmd_str = join(' ', $run_call->@*);
    like $cmd_str, qr/install --requires=zlib\/1\.3\.1/, 'requires argument passed';
    like $cmd_str, qr/-g PkgConfigDeps/,                 'PkgConfigDeps generator requested';
    like $cmd_str, qr/-s:h os=Windows/,                  'cross os setting passed';
    like $cmd_str, qr/-s:h arch=x86_64/,                 'cross arch setting passed';
};

subtest 'Exotic::Provider::Scoop: manifest parsing & user-space install' => sub {
    my @calls;
    my $mock_runner = sub ($mode, $cmd_aref) {
        push @calls, [ $mode, $cmd_aref->@* ];
        if ($mode eq 'capture') {
            my $json = encode_json({
                version     => '14.1.0',
                description => 'A search tool',
                homepage    => 'https://github.com/BurntSushi/ripgrep',
            });
            return ($json, 0);
        }
        return 1;
    };

    my $scoop = Exotic::Provider::Scoop->new(
        bin_path   => 'mock-scoop.cmd',
        cmd_runner => $mock_runner,
    );

    ok !$scoop->supports_cross,     'scoop is host only';
    ok !$scoop->is_system_mutating, 'scoop is user-space sandboxed';

    my $r = $scoop->info(Exotic::Spec->parse('scoop::ripgrep@^14.0'));
    ok defined($r), 'scoop info matched manifest version';
    is $r->version, '14.1.0', 'manifest version extracted';
    is $r->kind,    'binary', 'scoop package marked binary';

    @calls = ();
    my $inst_r = $scoop->install(Exotic::Spec->parse('ripgrep'));
    ok defined($inst_r), 'scoop install succeeded';
    my ($run_call) = grep { $_->[0] eq 'run' } @calls;
    is $run_call, ['run', 'mock-scoop.cmd', 'install', 'ripgrep'], 'scoop install ripgrep invoked';
};

done_testing;
