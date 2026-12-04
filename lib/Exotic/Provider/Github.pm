use v5.40;
use experimental qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Github :isa(Exotic::Provider) {
    use File::Basename qw(basename);
    use File::Copy     qw(copy);
    use File::Path     qw(make_path);
    use File::Spec     ();
    use HTTP::Tiny     ();
    use JSON::PP       qw(decode_json);
    use Exotic::Fetch   ();
    use Exotic::Receipt ();
    use Exotic::Store   ();
    use Exotic::Version ();

    field $http_client :param = undef;
    field $token       :param = undef;
    field $store       :param = undef;
    field $fetch       :param = undef;

    ADJUST {
        $token //= $ENV{GITHUB_TOKEN} // $ENV{GH_TOKEN};
        $store //= Exotic::Store->new;
        $fetch //= Exotic::Fetch->new;
    }

    method id             () { 'github' }
    method supports_cross () { true }
    method available      () { true }

    method client_for () {
        return $http_client // HTTP::Tiny->new(verify_SSL => 1, timeout => 20);
    }

    my sub api_headers ($token) {
        my %h = (
            'User-Agent' => 'Exotic-PM (Perl v5.40)',
            'Accept'     => 'application/vnd.github.v3+json',
        );
        $h{Authorization} = "Bearer $token" if defined $token && $token ne '';
        return \%h;
    }

    # Scores candidate release assets for a target ABI (-1 means disqualified)
    sub score_asset ($class, $fname, $abi) {
        my $name = lc($fname);
        my $os   = $abi->{os}   // '';
        my $arch = $abi->{arch} // 'x86_64';
        my $crt  = $abi->{crt}  // '';

        # 1. Disqualify checksums, signatures, SBOMs, source packages
        return -1 if $name =~ /\.(?:sha\d*|md5|asc|sig|pem|txt|sbom|json)\z/i;
        return -1 if $name =~ /\b(?:source|src)\b/i && $name !~ /\b(?:bin|binary)\b/i;

        my $score = 0;

        # 2. OS match / penalty
        if ($os eq 'windows') {
            return -1 if $name =~ /\b(?:linux|darwin|macos|osx|freebsd|android|ios)\b/i;
            if ($name =~ /\b(?:win|windows|win64|win32|pc-windows)\b/i || $name =~ /\.exe\z/i) {
                $score += 40;
            }
            else {
                return -1;
            }
        }
        elsif ($os eq 'linux') {
            return -1 if $name =~ /\b(?:win|windows|darwin|macos|osx|freebsd|android|ios)\b/i;
            if ($name =~ /\b(?:linux|unknown-linux)\b/i) {
                $score += 40;
            }
            else {
                return -1;
            }
        }
        elsif ($os eq 'darwin') {
            return -1 if $name =~ /\b(?:win|windows|linux|freebsd|android)\b/i;
            if ($name =~ /\b(?:darwin|macos|osx|apple-darwin)\b/i) {
                $score += 40;
            }
            else {
                return -1;
            }
        }

        # 3. Architecture match / penalty
        if ($arch eq 'x86_64') {
            return -1 if $name =~ /\b(?:aarch64|arm64|armv\d|i[3-6]86|x86_32)\b/i;
            if ($name =~ /\b(?:x86_64|amd64|x64|64[-_]?bit)\b/i) {
                $score += 40;
            }
        }
        elsif ($arch eq 'arm64') {
            return -1 if $name =~ /\b(?:x86_64|amd64|x64|i[3-6]86)\b/i;
            if ($name =~ /\b(?:arm64|aarch64)\b/i) {
                $score += 40;
            }
            else {
                return -1;
            }
        }
        elsif ($arch eq 'x86') {
            return -1 if $name =~ /\b(?:x86_64|amd64|x64|arm64|aarch64)\b/i;
            if ($name =~ /\b(?:i[3-6]86|x86\b|32[-_]?bit|win32)\b/i) {
                $score += 40;
            }
        }

        # 4. Format & libc preferences
        if ($name =~ /\.(?:tar\.gz|tgz|zip|tar\.xz|tar\.bz2|7z)\z/i) {
            $score += 15;
            $score += 5 if $os eq 'windows' && $name =~ /\.zip\z/i;
            $score += 5 if $os ne 'windows' && $name =~ /\.(?:tar\.gz|tgz)\z/i;
        }
        elsif ($name =~ /\.exe\z/i || $name !~ /\./) {
            $score += 10;
        }
#
        if ($crt eq 'musl') {
                    $score += 10 if $name =~ /musl/i;
                    $score -= 10 if $name =~ /gnu/i;
                }
                elsif ($crt eq 'gnu') {
                    $score += 10 if $name =~ /gnu/i;
                    $score -= 10 if $name =~ /musl/i;
                }
                elsif ($crt eq 'msvc') {
                    $score += 10 if $name =~ /msvc/i;
                    $score -= 5  if $name =~ /(?:gnu|mingw)/i;
                }
                elsif ($crt eq 'mingw') {
                    $score += 10 if $name =~ /(?:gnu|mingw)/i;
                    $score -= 5  if $name =~ /msvc/i;
                }
                #
        return $score;
    }

    my sub clean_tag_version ($tag) {
        return undef unless defined $tag && $tag =~ /\S/;
        my $v = $tag;
        $v =~ s/\A[^\d]*//; # strip leading non-digit characters e.g. "v" or "release-"
        return $v =~ /\A\d/ ? $v : $tag;
    }

    method _fetch_releases ($repo) {
        my $url = "https://api.github.com/repos/$repo/releases";
        my $res = $self->client_for->get($url, { headers => api_headers($token) });

        if (!$res->{success}) {
            die "GitHub API error for '$repo': HTTP $res->{status} " . ($res->{reason} // '') . "\n";
        }

        my $releases;
        try { $releases = decode_json($res->{content}) } catch ($e) {
            die "Failed to parse GitHub API JSON for '$repo': $e\n";
        };
        die "Unexpected GitHub API response for '$repo'\n" unless ref($releases) eq 'ARRAY';
        return $releases;
    }

    method info ($spec, %opts) {
        my $repo = $spec->name;
        die "github:: provider expects 'owner/repo' (got '$repo')\n"
            unless $repo =~ m{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z};

        my $abi = $opts{abi} // Exotic::Store->detect_abi;
        my $releases = $self->_fetch_releases($repo);
        return undef unless $releases->@*;

        # Find compatible releases matching version constraint
        my @matched_releases;
        for my $rel ($releases->@*) {
            next if $rel->{draft};
            my $tag = $rel->{tag_name} // next;
            my $ver = clean_tag_version($tag);
            next unless defined $ver;

            if (!$spec->has_version || $spec->matches_version($ver)) {
                push @matched_releases, { release => $rel, version => $ver };
            }
        }
        return undef unless @matched_releases;

        @matched_releases = sort {
            Exotic::Version::compare($b->{version}, $a->{version})
        } @matched_releases;

        # Find best matching asset for target ABI
        for my $m (@matched_releases) {
            my $rel    = $m->{release};
            my $ver    = $m->{version};
            my $assets = $rel->{assets} // [];
            next unless @$assets;

            my $best_asset;
            my $best_score = -1;

            for my $ast (@$assets) {
                my $score = $self->score_asset($ast->{name}, $abi);
                if ($score > $best_score) {
                    $best_score = $score;
                    $best_asset = $ast;
                }
            }

            if ($best_score > 0 && defined $best_asset) {
                return Exotic::Receipt->new(
                    name     => $repo,
                    version  => $ver,
                    kind     => 'binary',
                    source   => 'sandbox',
                    provider => $self->id,
                    env      => {
                        EXOTIC_ASSET_NAME => $best_asset->{name},
                        EXOTIC_ASSET_URL  => $best_asset->{browser_download_url},
                        EXOTIC_HOMEPAGE   => $rel->{html_url} // "https://github.com/$repo",
                    },
                );
            }
        }

        return undef;
    }

    method install ($spec, %opts) {
        my $repo = $spec->name;
        my $abi  = $opts{abi} // Exotic::Store->detect_abi;

        my $info = $self->info($spec, %opts)
            // die "No compatible GitHub release asset found for '$repo' on $abi->{os}-$abi->{arch}\n";

        my $url   = $info->env->{EXOTIC_ASSET_URL}  // die "Missing asset URL\n";
        my $fname = $info->env->{EXOTIC_ASSET_NAME} // basename($url);

        my (undef, $pkg_short) = split m{/}, $repo, 2;

        return $store->install(
            name     => $repo,
            version  => $info->version,
            kind     => 'binary',
            provider => $self->id,
            abi      => $abi,
            force    => $opts{force} // false,
            pin      => $opts{pin}   // true,
            builder  => sub ($stage_dir, $final_prefix) {
                my $work_dir = File::Spec->catdir($store->work_root, "gh-$$-" . int(rand(1_000_000)));
                make_path($work_dir);

                try {
                    my $bin_dir = File::Spec->catdir($stage_dir, 'bin');
                    make_path($bin_dir);

                    if ($fname =~ /\.(?:tar\.gz|tgz|zip|tar\.xz|tar\.bz2|7z)\z/i) {
                        $fetch->fetch_and_extract($url, $work_dir, filename => $fname);

                        # Un-nest single directory wrapper if present
                        my @top = do {
                            opendir my $dh, $work_dir or die $!;
                            my @e = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
                            closedir $dh;
                            @e;
                        };
                        my $content_root = (@top == 1 && -d File::Spec->catdir($work_dir, $top[0]))
                            ? File::Spec->catdir($work_dir, $top[0])
                            : $work_dir;

                        my @bins;
                        opendir my $cdh, $content_root or die $!;
                        my @entries = readdir $cdh;
                        closedir $cdh;

                        for my $e (@entries) {
                            next if $e eq '.' || $e eq '..';
                            my $p = File::Spec->catfile($content_root, $e);
                            if (-f $p && ($e =~ /\.exe\z/i || -x $p || $e eq $pkg_short)) {
                                my $dst = File::Spec->catfile($bin_dir, $e);
                                copy($p, $dst) or die "Copy failed: $!\n";
                                chmod 0755, $dst if $abi->{os} ne 'windows';
                                push @bins, $dst;
                            }
                        }
                    }
                    else {
                        # Bare executable download
                        my $target_bin = File::Spec->catfile($bin_dir, ($abi->{os} eq 'windows' && $pkg_short !~ /\.exe\z/i ? "$pkg_short.exe" : $pkg_short));
                        $fetch->download($url, $target_bin);
                        chmod 0755, $target_bin if $abi->{os} ne 'windows';
                    }

                    File::Path::remove_tree($work_dir) if -d $work_dir;
                    return {
                        bin_dirs => [ File::Spec->catdir($final_prefix, 'bin') ],
                    };
                }
                catch ($err) {
                    File::Path::remove_tree($work_dir) if -d $work_dir;
                    die $err;
                }
            },
        );
    }
}
