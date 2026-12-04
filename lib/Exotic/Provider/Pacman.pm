use v5.40;
use experimental qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Pacman :isa(Exotic::Provider) {
    use Exotic::Receipt ();
    use Exotic::Version ();

    method id                 () { 'pacman' }
    method is_system_mutating () { true }
    method supports_cross     () { false }
    method supported_oses () { qw[linux windows] } # Arch Linux & MSYS2 on Windows
    method available          () { return false unless $self->supports_os;defined $self->find_bin('pacman') }

    method info ($spec, %opts) {
        my $bin = $self->find_bin('pacman') // return undef;
        my $pkg = $spec->name;

        # Check local installation first, then sync DB
        my ($out, $rc) = $self->capture($bin, '-Q', $pkg);
        if ($rc != 0 || $out !~ /\S/) {
            ($out, $rc) = $self->capture($bin, '-Si', $pkg);
        }
        return undef if $rc != 0 || $out !~ /\S/;

        my ($raw_ver) = $out =~ /^(?:Version)\s*:\s*(\S+)/m;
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
        my $bin = $self->find_bin('pacman')
            // die "Provider 'pacman' is not available\n";

        my $info = $self->info($spec, %opts)
            // die "Package '" . $spec->to_string . "' not found in pacman repositories\n";

        my @prefix = ($> == 0 ? () : ($self->find_bin('sudo') // ()));
        $self->run_cmd(@prefix, $bin, '-S', '--noconfirm', $spec->name)
            or die "pacman failed to install '" . $spec->name . "'\n";

        return $info;
    }
}
