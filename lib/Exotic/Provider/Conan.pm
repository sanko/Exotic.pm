use v5.40;
use experimental qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Conan :isa(Exotic::Provider) {
    use File::Spec ();
    use JSON::PP   qw(decode_json);
    use Exotic::Receipt ();
    use Exotic::Version ();

    method id             () { 'conan' }
    method supports_cross () { true }
    method available      () { defined $self->find_bin('conan') }

    my sub conan_settings_for ($abi) {
        return () unless defined $abi;
        my @s;
        if ($abi->{os}) {
            my %os_map = (linux => 'Linux', windows => 'Windows', darwin => 'Macos', freebsd => 'FreeBSD');
            push @s, '-s:h', 'os=' . ($os_map{$abi->{os}} // ucfirst($abi->{os}));
        }
        if ($abi->{arch}) {
            my %arch_map = (x86_64 => 'x86_64', arm64 => 'armv8', x86 => 'x86', arm => 'armv7');
            push @s, '-s:h', 'arch=' . ($arch_map{$abi->{arch}} // $abi->{arch});
        }
        return @s;
    }

    method info ($spec, %opts) {
        my $bin = $self->find_bin('conan') // return undef;
        my $pkg = $spec->name;

        # Try Conan 2 JSON list
        my ($out, $rc) = $self->capture($bin, 'list', '--format=json', "$pkg/*");
        my @found_vers;

        if ($rc == 0 && $out =~ /\A\s*\{/) {
            my $data;
            try { $data = decode_json($out) } catch ($e) { $data = undef };
            if (ref($data) eq 'HASH') {
                for my $remote (values %$data) {
                    next unless ref($remote) eq 'HASH';
                    for my $ref_str (keys %$remote) {
                        if ($ref_str =~ m{\A\Q$pkg\E/([^#@]+)}i) {
                            push @found_vers, $1;
                        }
                    }
                }
            }
        }

        # Fallback for Conan 1 or text output
        if (!@found_vers) {
            ($out, $rc) = $self->capture($bin, 'search', '--raw', $pkg);
            if ($rc == 0) {
                while ($out =~ m{\b\Q$pkg\E/([0-9A-Za-z._+-]+)}g) {
                    push @found_vers, $1;
                }
            }
        }

        return undef unless @found_vers;

        my %uniq = map { $_ => true } @found_vers;
        my @compat;
        for my $v (keys %uniq) {
            if (!$spec->has_version || $spec->matches_version($v)) {
                push @compat, $v;
            }
        }
        return undef unless @compat;

        my ($best) = sort { Exotic::Version::compare($b, $a) } @compat;

        return Exotic::Receipt->new(
            name     => $pkg,
            version  => $best,
            kind     => 'library',
            source   => 'sandbox',
            provider => $self->id,
        );
    }

    method install ($spec, %opts) {
        my $bin = $self->find_bin('conan')
            // die "Provider 'conan' is not available\n";

        my $info = $self->info($spec, %opts);
        my $ver  = defined($info) ? $info->version : $spec->version_string;
        die "Cannot resolve version for conan package '" . $spec->to_string . "'\n"
            unless defined $ver;

        my $out_dir = $opts{prefix}
            // File::Spec->catdir($ENV{EXOTIC_STORE} // File::Spec->tmpdir, 'conan', $spec->name, $ver);

            my @cmd = (
                        $bin, 'install',
                        '--requires=' . $spec->name . "/$ver",
                        '-g', 'PkgConfigDeps',
                        '-of=' . $out_dir,
                    );
        push @cmd, conan_settings_for($opts{abi}) if defined $opts{abi};

        $self->run_cmd(@cmd)
            or die "conan install failed for '" . $spec->to_string . "'\n";

        return Exotic::Receipt->new(
            name           => $spec->name,
            version        => $ver,
            kind           => 'library',
            source         => 'sandbox',
            provider       => $self->id,
            prefix         => $out_dir,
            pkgconfig_dirs => (-d $out_dir ? [$out_dir] : []),
        );
    }
}
