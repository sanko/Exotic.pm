use v5.40;
use experimental qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Zypper :isa(Exotic::Provider) {
    use Exotic::Receipt ();
    use Exotic::Version ();

    method id                 () { 'zypper' }
    method is_system_mutating () { true }
    method supports_cross     () { false }
    method supported_oses () { qw[linux] }
    method available          () {return false unless $self->supports_os; defined $self->find_bin('zypper') }

    method info ($spec, %opts) {
        my $bin = $self->find_bin('zypper') // return undef;
        my $pkg = $spec->name;

        my ($out, $rc) = $self->capture($bin, 'info', $pkg);
        return undef if $rc != 0 || $out !~ /\S/;

        my ($raw_ver) = $out =~ /^Version\s*:\s*(\S+)/m;
        return undef unless defined $raw_ver;

        if ($spec->has_version) {
            my $norm = Exotic::Version->normalize_distro($raw_ver);
            return undef unless defined($norm) && $spec->matches_version($norm);
        }

        return Exotic::Receipt->new(
            name     => $pkg,
            version  => $raw_ver,
            kind     => 'library',
            source   => 'system',
            provider => $self->id,
        );
    }

    method install ($spec, %opts) {
        my $bin = $self->find_bin('zypper')
            // die "Provider 'zypper' is not available\n";

        my $info = $self->info($spec, %opts)
            // die "Package '" . $spec->to_string . "' not found in zypper repositories\n";

        my @prefix = ($> == 0 ? () : ($self->find_bin('sudo') // ()));
        $self->run_cmd(@prefix, $bin, 'install', '-y', $spec->name)
            or die "zypper failed to install '" . $spec->name . "'\n";

        return $info;
    }
}
