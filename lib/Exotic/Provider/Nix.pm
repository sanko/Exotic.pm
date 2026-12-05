use v5.40;
use experimental qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Nix :isa(Exotic::Provider) {
    use File::Spec ();
    use JSON::PP   qw(decode_json);
    use Exotic::Receipt ();
    use Exotic::Version ();

    method id                 () { 'nix' }
    method is_system_mutating () { false } # Evaluates/builds into /nix/store
    method supports_cross     () { false }
    method supported_oses     () { qw(linux darwin) }

    method available () {
        return false unless $self->supports_os;
        return defined $self->find_bin('nix');
    }

    method info ($spec, %opts) {
        return undef unless $self->supports_os;
        my $bin = $self->find_bin('nix') // return undef;
        my $pkg = $spec->name;

        my ($ver, $desc);
        my ($out, $rc) = $self->capture($bin, 'search', 'nixpkgs#' . $pkg, '--json');
        if ($rc == 0 && $out =~ /\A\s*\{/) {
            my $data;
            try { $data = decode_json($out) } catch ($e) { $data = undef };
            if (ref($data) eq 'HASH') {
                for my $k (sort keys %$data) {
                    my $entry = $data->{$k};
                    next unless ref($entry) eq 'HASH';
                    if (($entry->{pname} // '') eq $pkg || $k =~ /\.\Q$pkg\E\z/) {
                        $ver  = $entry->{version};
                        $desc = $entry->{description};
                        last;
                    }
                }
            }
        }

        if (!defined $ver) {
            ($out, $rc) = $self->capture($bin, 'eval', '--raw', "nixpkgs#$pkg.version");
            $ver = trim($out) if $rc == 0 && $out =~ /\S/;
        }
        return undef unless defined $ver && $ver ne '';

        if ($spec->has_version) {
            my $norm = Exotic::Version->normalize_distro($ver) // $ver;
            return undef unless $spec->matches_version($norm);
        }

        return Exotic::Receipt->new(
            name     => $pkg,
            version  => $ver,
            kind     => 'library',
            source   => 'sandbox',
            provider => $self->id,
        );
    }

    method install ($spec, %opts) {
        my $bin = $self->find_bin('nix')
            // die "Provider 'nix' is not available\n";

        my $info = $self->info($spec, %opts)
            // die "Nix package '" . $spec->to_string . "' not found or fails version constraint\n";

        my ($out, $rc) = $self->capture($bin, 'build', '--no-link', '--print-out-paths', 'nixpkgs#' . $spec->name);
        die "nix build failed for '" . $spec->name . "'\n" unless $rc == 0 && $out =~ /\S/;

        my ($prefix) = split /\r?\n/, trim($out);
        my (@bin_dirs, @inc_dirs, @lib_dirs, @pc_dirs);

        if (defined $prefix && -d $prefix) {
            push @bin_dirs, File::Spec->catdir($prefix, 'bin')     if -d File::Spec->catdir($prefix, 'bin');
            push @inc_dirs, File::Spec->catdir($prefix, 'include') if -d File::Spec->catdir($prefix, 'include');
            my $lib = File::Spec->catdir($prefix, 'lib');
            if (-d $lib) {
                push @lib_dirs, $lib;
                my $pc = File::Spec->catdir($lib, 'pkgconfig');
                push @pc_dirs, $pc if -d $pc;
            }
        }

        return Exotic::Receipt->new(
            name           => $spec->name,
            version        => $info->version,
            kind           => (@lib_dirs || @inc_dirs) ? 'library' : 'binary',
            source         => 'sandbox',
            provider       => $self->id,
            prefix         => $prefix,
            bin_dirs       => \@bin_dirs,
            include_dirs   => \@inc_dirs,
            lib_dirs       => \@lib_dirs,
            pkgconfig_dirs => \@pc_dirs,
        );
    }
}
