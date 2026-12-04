use v5.40;
use experimental qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Apk :isa(Exotic::Provider) {
    use Exotic::Receipt ();
    use Exotic::Version ();

    method id                 () { 'apk' }
    method is_system_mutating () { true }
    method supports_cross     () { false }
    method supported_oses () { qw[linux] }
    method available          () { return false unless $self->supports_os;defined $self->find_bin('apk') }

    method info ($spec, %opts) {
        my $bin = $self->find_bin('apk') // return undef;
        my $pkg = $spec->name;

        my ($out, $rc) = $self->capture($bin, 'info', '-W', $pkg);
        if ($rc != 0 || $out !~ /\S/) {
            ($out, $rc) = $self->capture($bin, 'search', '-a', $pkg);
        }
        return undef if $rc != 0 || $out !~ /\S/;

        # Alpine format: pkgname-version-rrelease
        my ($raw_ver) = $out =~ /\b\Q$pkg\E-([0-9][A-Za-z0-9._.-]*)\b/i;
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
        my $bin = $self->find_bin('apk')
            // die "Provider 'apk' is not available\n";

        my $info = $self->info($spec, %opts)
            // die "Package '" . $spec->to_string . "' not found in apk repositories\n";

        my @prefix = ($> == 0 ? () : ($self->find_bin('sudo') // ()));
        $self->run_cmd(@prefix, $bin, 'add', $spec->name)
            or die "apk failed to install '" . $spec->name . "'\n";

        return $info;
    }
}
