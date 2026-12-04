use v5.40;
use experimental qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Dnf :isa(Exotic::Provider) {
    use Exotic::Receipt ();
    use Exotic::Version ();

    method id                 () { 'dnf' }
    method is_system_mutating () { true }
    method supports_cross     () { false }
    method supported_oses () { qw[linux] }
    method available          () {return false unless $self->supports_os;
        defined $self->find_bin('dnf') || defined $self->find_bin('yum');
    }

    method dnf_bin () {
        return $self->bin_path if defined $self->bin_path;
        return $self->find_bin('dnf') // $self->find_bin('yum');
    }

    method info ($spec, %opts) {
        my $bin = $self->dnf_bin // return undef;
        my $pkg = $spec->name;

        my ($out, $rc) = $self->capture($bin, 'info', $pkg);
        return undef if $rc != 0 || $out !~ /\S/;

        my ($raw_ver) = $out =~ /^(?:Version)\s*:\s*(\S+)/m;
        my ($raw_rel) = $out =~ /^(?:Release)\s*:\s*(\S+)/m;
        return undef unless defined $raw_ver;

        my $full_ver = defined($raw_rel) ? "$raw_ver-$raw_rel" : $raw_ver;

        if ($spec->has_version) {
            my $norm = Exotic::Version->normalize_distro($full_ver);
            return undef unless defined($norm) && $spec->matches_version($norm);
        }

        return Exotic::Receipt->new(
            name     => $pkg,
            version  => $full_ver,
            kind     => 'library',
            source   => 'system',
            provider => $self->id,
        );
    }

    method install ($spec, %opts) {
        my $bin = $self->dnf_bin
            // die "Provider 'dnf'/'yum' is not available\n";

        my $info = $self->info($spec, %opts)
            // die "Package '" . $spec->to_string . "' not found in dnf repositories\n";

        my @prefix = ($> == 0 ? () : ($self->find_bin('sudo') // ()));
        $self->run_cmd(@prefix, $bin, 'install', '-y', $spec->name)
            or die "dnf failed to install '" . $spec->name . "'\n";

        return $info;
    }
}
