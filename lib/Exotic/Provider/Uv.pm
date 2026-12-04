use v5.40;
use experimental qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Uv :isa(Exotic::Provider) {
    use File::Spec ();
    use HTTP::Tiny ();
    use JSON::PP   qw(decode_json);
    use Exotic::Receipt ();
    use Exotic::Store   ();
    use Exotic::Version ();

    field $store       :param = undef;
    field $http_client :param = undef;

    ADJUST {
        $store //= Exotic::Store->new;
    }

    method id             () { 'uv' }
    method supports_cross () { false }

    method uv_bin () {
        return $self->bin_path if defined $self->bin_path;
        return $self->find_bin('uv');
    }

    method python_bin () {
        return $self->find_bin('python3') // $self->find_bin('python');
    }

    method available () {
        return defined($self->uv_bin) || defined($self->python_bin);
    }

    method client_for () {
        return $http_client // HTTP::Tiny->new(verify_SSL => 1, timeout => 15);
    }

    method info ($spec, %opts) {
        return undef unless $self->available;
        my $pkg = $spec->name;

        my $url = "https://pypi.org/pypi/$pkg/json";
        my $res = $self->client_for->get($url, { headers => { Accept => 'application/json' } });
        return undef unless $res->{success} && defined $res->{content};

        my $data;
        try { $data = decode_json($res->{content}) } catch ($e) { return undef };
        return undef unless ref($data) eq 'HASH';

        my @vers = keys(($data->{releases} // {})->%*);
        push @vers, $data->{info}{version} if !@vers && defined $data->{info}{version};

        my @compat;
        for my $v (@vers) {
            my $parsed_ok = true;
            my $matches   = false;
            try {
                $matches = !$spec->has_version || $spec->matches_version($v);
            }
            catch ($e) { $parsed_ok = false };
            push @compat, $v if $parsed_ok && $matches;
        }
        return undef unless @compat;

        my ($best) = sort { Exotic::Version::compare($b, $a) } @compat;

        return Exotic::Receipt->new(
            name     => $pkg,
            version  => $best,
            kind     => 'binary',
            source   => 'sandbox',
            provider => $self->id,
            env      => ($data->{info}{home_page} ? { EXOTIC_HOMEPAGE => $data->{info}{home_page} } : {}),
        );
    }

    method install ($spec, %opts) {
        die "Provider 'uv'/'pip' requires 'uv' or 'python' on PATH\n"
            unless $self->available;

        my $info = $self->info($spec, %opts)
            // die "PyPI package '" . $spec->to_string . "' not found\n";

        my $abi = $opts{abi} // Exotic::Store->detect_abi;
        my $ver = $info->version;

        return $store->install(
            name     => $spec->name,
            version  => $ver,
            kind     => 'binary',
            provider => $self->id,
            abi      => $abi,
            force    => $opts{force} // false,
            pin      => $opts{pin}   // true,
            builder  => sub ($stage_dir, $final_prefix) {
                my $is_win  = $abi->{os} eq 'windows';
                my $bin_sub = $is_win ? 'Scripts' : 'bin';
                my $vpy     = File::Spec->catfile($stage_dir, $bin_sub, ($is_win ? 'python.exe' : 'python'));

                if (my $uv = $self->uv_bin) {
                    $self->run_cmd($uv, 'venv', $stage_dir)
                        or die "uv venv failed\n";
                    $self->run_cmd($uv, 'pip', 'install', '--python', $vpy, $spec->name . "==$ver")
                        or die "uv pip install failed for '" . $spec->to_string . "'\n";
                }
                else {
                    my $py = $self->python_bin;
                    $self->run_cmd($py, '-m', 'venv', $stage_dir)
                        or die "python -m venv failed\n";
                    $self->run_cmd($vpy, '-m', 'pip', 'install', $spec->name . "==$ver")
                        or die "pip install failed for '" . $spec->to_string . "'\n";
                }

                return {
                    bin_dirs => [ File::Spec->catdir($final_prefix, $bin_sub) ],
                };
            },
        );
    }
}
