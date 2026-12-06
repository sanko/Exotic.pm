use v5.40;
use experimental     qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Pkg : isa(Exotic::Provider) {
    use Exotic::Receipt ();
    use Exotic::Version ();
    method id ()                 {'pkg'}
    method is_system_mutating () {true}
    method supports_cross ()     {false}
    method supported_oses ()     {qw(freebsd dragonfly)}

    method available () {
        return false unless $self->supports_os;
        return defined $self->find_bin('pkg');
    }
    my sub normalize_freebsd_ver ($raw) {
        return undef unless defined $raw && $raw =~ /\S/;
        my $v = trim($raw);
        $v =~ s/,\d+\z//;    # strip PORTEPOCH (e.g. 1.3.1,2)
        $v =~ s/_\d+\z//;    # strip PORTREVISION (e.g. 1.3.1_1)
        return $v;
    }

    method info ( $spec, %opts ) {
        return undef unless $self->supports_os;
        my $bin = $self->find_bin('pkg') // return undef;
        my $pkg = $spec->name;
        my ( $raw_ver, $home );
        my ( $out,     $rc ) = $self->capture( $bin, 'rquery', '%v|%w', $pkg );
        if ( $rc == 0 && $out =~ /\A([^|\r\n]+)(?:\|([^\r\n]*))?/ ) {
            ( $raw_ver, $home ) = ( trim($1), trim( $2 // '' ) );
        }
        else {
            ( $out, $rc ) = $self->capture( $bin, 'info', $pkg );
            return undef if $rc != 0 || $out !~ /\S/;
            ($raw_ver) = $out =~ /^Version\s*:\s*(\S+)/m;
            ($home)    = $out =~ /^WWW\s*:\s*(\S+)/m;
        }
        return undef unless defined $raw_ver && $raw_ver ne '';
        if ( $spec->has_version ) {
            my $norm = normalize_freebsd_ver($raw_ver);
            return undef unless defined($norm) && $spec->matches_version($norm);
        }
        return Exotic::Receipt->new(
            name     => $pkg,
            version  => $raw_ver,
            kind     => 'library',
            source   => 'system',
            provider => $self->id,
            env      => ( $home ? { EXOTIC_HOMEPAGE => $home } : {} )
        );
    }

    method install ( $spec, %opts ) {
        my $bin    = $self->find_bin('pkg')      // die "Provider 'pkg' is not available\n";
        my $info   = $self->info( $spec, %opts ) // die "Package '" . $spec->to_string . "' not found or fails version constraint in FreeBSD pkg\n";
        my @prefix = ( $> == 0 ? () : ( $self->find_bin('sudo') // () ) );
        $self->run_cmd( @prefix, $bin, 'install', '-y', $spec->name ) or die "pkg failed to install '" . $spec->name . "'\n";
        return $info;
    }
}
