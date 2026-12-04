use v5.40;
use Test2::V0;
use Archive::Tar ();
use File::Path   qw(make_path);
use File::Spec   ();
use File::Temp   qw(tempdir);
use JSON::PP     qw(encode_json);
#
use blib;
use Exotic::Provider::Github ();
use Exotic::Spec             ();
use Exotic::Store            ();
#
my sub to_file_uri ($path) {
    (my $p = $path) =~ s{\\}{/}g;
    return $p =~ m{\A/} ? "file://$p" : "file:///$p";
}

subtest 'Asset scoring engine: OS, Arch & format discrimination' => sub {
    my $win_msvc  = Exotic::Store->parse_target('windows-x86_64-msvc');
    my $win_mingw = Exotic::Store->parse_target('windows-x86_64-mingw');
    my $lin_arm   = Exotic::Store->parse_target('linux-arm64');
    my $dar_arm   = Exotic::Store->parse_target('darwin-arm64');
    my $lin_mus   = Exotic::Store->parse_target('linux-x86_64-musl');

    # Disqualifications
    is Exotic::Provider::Github->score_asset('rg-14.1.0-x86_64-pc-windows-msvc.zip.sha256', $win_msvc),
        -1, 'checksum file disqualified';
    is Exotic::Provider::Github->score_asset('ripgrep-14.1.0-source.tar.gz', $lin_arm),
        -1, 'source archive disqualified';

    # Windows x64 CRT selection
    ok Exotic::Provider::Github->score_asset('ripgrep-14.1.0-x86_64-pc-windows-msvc.zip', $win_msvc)
     > Exotic::Provider::Github->score_asset('ripgrep-14.1.0-x86_64-pc-windows-gnu.zip', $win_msvc),
        'msvc favored over gnu on windows-msvc target';
    ok Exotic::Provider::Github->score_asset('ripgrep-14.1.0-x86_64-pc-windows-gnu.zip', $win_mingw)
     > Exotic::Provider::Github->score_asset('ripgrep-14.1.0-x86_64-pc-windows-msvc.zip', $win_mingw),
        'gnu favored over msvc on windows-mingw target';
    is Exotic::Provider::Github->score_asset('ripgrep-14.1.0-x86_64-unknown-linux-musl.tar.gz', $win_msvc),
        -1, 'linux asset disqualified on windows';

    # Linux arm64 selection
    ok Exotic::Provider::Github->score_asset('ripgrep-14.1.0-aarch64-unknown-linux-gnu.tar.gz', $lin_arm) > 0,
        'linux aarch64 asset matches linux-arm64 target';
    is Exotic::Provider::Github->score_asset('ripgrep-14.1.0-x86_64-unknown-linux-musl.tar.gz', $lin_arm),
        -1, 'x86_64 disqualified on arm64';

    # Darwin arm64 selection
    ok Exotic::Provider::Github->score_asset('ripgrep-14.1.0-aarch64-apple-darwin.tar.gz', $dar_arm)
     > Exotic::Provider::Github->score_asset('ripgrep-14.1.0-x86_64-apple-darwin.tar.gz', $dar_arm),
        'darwin aarch64 selected over x86_64 on darwin-arm64';

    # Musl CRT preference
    ok Exotic::Provider::Github->score_asset('ripgrep-14.1.0-x86_64-unknown-linux-musl.tar.gz', $lin_mus)
     > Exotic::Provider::Github->score_asset('ripgrep-14.1.0-x86_64-unknown-linux-gnu.tar.gz', $lin_mus),
        'musl asset scored higher on linux-musl target';
};

{
    package MockGithubHTTP;
    use JSON::PP qw(encode_json);
    sub get ($self, $url, $opts) {
        if (!$self->{url} || $url eq $self->{url}) {
            return { success => 1, status => 200, content => encode_json($self->{data}) };
        }
        return { success => 0, status => 404 };
    }
}

subtest 'info: GitHub API release query, version filter & asset selection' => sub {
    my $mock_releases = [
        {
            tag_name => '14.1.0',
            assets   => [
                { name => 'rg-14.1.0-x86_64-pc-windows-msvc.zip',        browser_download_url => 'https://example.test/rg-win.zip' },
                { name => 'rg-14.1.0-x86_64-unknown-linux-musl.tar.gz',  browser_download_url => 'https://example.test/rg-lin.tar.gz' },
                { name => 'rg-14.1.0-aarch64-apple-darwin.tar.gz',       browser_download_url => 'https://example.test/rg-mac.tar.gz' },
            ],
        },
        {
            tag_name => '13.0.0',
            assets   => [
                { name => 'rg-13.0.0-x86_64-unknown-linux-musl.tar.gz', browser_download_url => 'https://example.test/rg-13-lin.tar.gz' },
            ],
        },
    ];
#
    my $mock_http = bless {
        url  => 'https://api.github.com/repos/BurntSushi/ripgrep/releases',
        data => $mock_releases,
    }, 'MockGithubHTTP';
#
    my $gh = Exotic::Provider::Github->new(http_client => $mock_http);
    ok $gh->available, 'provider available';
#
    my $win_r = $gh->info(Exotic::Spec->parse('github::BurntSushi/ripgrep@^14.0'), abi => Exotic::Store->parse_target('windows-x86_64-msvc'));
    is $win_r->version, '14.1.0', 'resolved version 14.1.0';
    is $win_r->env->{EXOTIC_ASSET_NAME}, 'rg-14.1.0-x86_64-pc-windows-msvc.zip', 'selected Windows zip asset';
#
    my $lin_r = $gh->info(Exotic::Spec->parse('github::BurntSushi/ripgrep@<14.0'), abi => Exotic::Store->parse_target('linux-x86_64'));
    is $lin_r->version, '13.0.0', 'version constraint matched 13.0.0';
    is $lin_r->env->{EXOTIC_ASSET_NAME}, 'rg-13.0.0-x86_64-unknown-linux-musl.tar.gz', 'selected Linux tar asset';
};

subtest 'install: download asset, unpack, unnest, and stage into store' => sub {
    my $tmp   = tempdir(CLEANUP => 1);
    my $store = Exotic::Store->new(root => File::Spec->catdir($tmp, 'store'));
#
    my $tar_path = File::Spec->catfile($tmp, 'fd-8.7.0-x86_64-unknown-linux-gnu.tar.gz');
    my $tar      = Archive::Tar->new;
    $tar->add_data('fd-v8.7.0-x86_64-unknown-linux-gnu/fd', "#!/bin/sh\necho fd\n", { mode => 0755 });
    $tar->write($tar_path, Archive::Tar::COMPRESS_GZIP);
    my $tar_uri = to_file_uri($tar_path);
#
    my $mock_releases = [
        {
            tag_name => 'v8.7.0',
            assets   => [
                {
                    name                 => 'fd-8.7.0-x86_64-unknown-linux-gnu.tar.gz',
                    browser_download_url => $tar_uri,
                },
            ],
        },
    ];
#
    my $mock_http = bless {
        url  => 'https://api.github.com/repos/sharkdp/fd/releases',
        data => $mock_releases,
    }, 'MockGithubHTTP';
#
    my $gh = Exotic::Provider::Github->new(
        http_client => $mock_http,
        store       => $store,
        fetch       => Exotic::Fetch->new(download_dir => File::Spec->catdir($tmp, 'dl')),
    );
#
    my $target_abi = Exotic::Store->parse_target('linux-x86_64');
    my $r = $gh->install(Exotic::Spec->parse('github::sharkdp/fd@8.7.0'), abi => $target_abi);
#
    ok defined($r), 'github install returned receipt';
    is $r->name,    'sharkdp/fd', 'receipt name is repo';
    is $r->version, '8.7.0',      'version stripped leading v';
    is $r->source,  'sandbox',    'marked sandbox';
    ok -f File::Spec->catfile($r->prefix, 'bin', 'fd'), 'unnested and staged fd binary into bin/';
};
#
done_testing;
