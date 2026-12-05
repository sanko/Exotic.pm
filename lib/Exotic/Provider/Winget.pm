use v5.40;
use experimental qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Winget :isa(Exotic::Provider) {
    use Exotic::Receipt ();
    use Exotic::Version ();

    method id                 () { 'winget' }
    method is_system_mutating () { true }
    method supports_cross     () { false }
    method supported_oses     () { qw(windows) }

    method available () {
        return false unless $self->supports_os;
        return defined $self->find_bin('winget');
    }

    method info ($spec, %opts) {
        return undef unless $self->supports_os;
        my $bin = $self->find_bin('winget') // return undef;
        my $pkg = $spec->name;

        my @id_flag = ($pkg =~ /\./) ? ('--exact', '--id') : ();
        my ($out, $rc) = $self->capture($bin, 'show', '--accept-source-agreements', @id_flag, $pkg);
        return undef if $rc != 0 || $out !~ /\S/;

        $out =~ s/\r\n/\n/g;
        my ($ver)  = $out =~ /^\s*Version:\s*(\S+)/m;
        my ($home) = $out =~ /^\s*Homepage:\s*(\S+)/m;
        return undef unless defined $ver;

        if ($spec->has_version) {
            my $norm = Exotic::Version->normalize_distro($ver) // $ver;
            return undef unless $spec->matches_version($norm);
        }

        return Exotic::Receipt->new(
            name     => $pkg,
            version  => $ver,
            kind     => 'binary',
            source   => 'system',
            provider => $self->id,
            env      => $home ? { EXOTIC_HOMEPAGE => $home } : {},
        );
    }

    method install ($spec, %opts) {
        my $bin = $self->find_bin('winget')
            // die "Provider 'winget' is not available\n";

        my $info = $self->info($spec, %opts)
            // die "Package '" . $spec->to_string . "' not found or fails version constraint in winget\n";

        my $pkg     = $spec->name;
        my @id_flag = ($pkg =~ /\./) ? ('--exact', '--id') : ();
        my @cmd     = (
            $bin, 'install',
            '--accept-package-agreements',
            '--accept-source-agreements',
            '--silent',
            @id_flag, $pkg,
        );
        push @cmd, '--version', $info->version if defined $info->version;

        $self->run_cmd(@cmd)
            or die "winget failed to install '$pkg'\n";

        return $info;
    }
}
