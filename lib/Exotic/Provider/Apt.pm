use v5.40;
use experimental qw(class builtin);

class Exotic::Provider::Apt : isa(Exotic::Provider) {
    use Exotic::Receipt ();
    use Exotic::Version ();
    #
    method id ()                 {'apt'}
    method is_system_mutating () {true}
    method supported_oses ()     {qw[linux]}

    method available () {
        return false unless $self->supports_os;
        defined( $self->find_bin('apt-cache') ) && defined( $self->find_bin('apt-get') );
    }

    method info ( $spec, %opts ) {
        my $cache = $self->find_bin('apt-cache') // return undef;
        my ( $out, $rc ) = $self->capture( $cache, 'show', $spec->name );
        return undef if $rc != 0 || $out !~ /\S/;
        #
        my ($raw_ver) = $out =~ /^Version:\s*(\S+)/m;
        if ( $spec->has_version ) {
            return undef unless defined $raw_ver;
            my $norm = Exotic::Version->normalize_distro($raw_ver);
            return undef unless defined($norm) && $spec->matches_version($norm);
        }
        #
        return Exotic::Receipt->new( name => $spec->name, version => $raw_ver, kind => 'library', source => 'system', provider => 'apt' );
    }
    method search ($query, %opts) {
          my $bin = $self->find_bin('apt-cache') // return ();
          (my $q = $query) =~ s/[*?]//g;
          my ($out, $rc) = $self->capture($bin, 'search', $q);
          return () if $rc != 0 || $out !~ /\S/;

          my @hits;
          for my $line (split /\r?\n/, $out) {
              if ($line =~ /\A([A-Za-z0-9_-]+)\s*=\s*"([^"]+)"(?:\s*#\s*(.*))?/) {
                  push @hits, { name => $1, version => $2, description => ($3 // ''), provider => 'apt'};
              }
          }
          return @hits;
      }
    method install ( $spec, %opts ) {
        my $apt    = $self->find_bin('apt-get')  // die "Provider 'apt' is not available\n";
        my $info   = $self->info( $spec, %opts ) // die "Package '" . $spec->to_string . "' is unavailable or fails version constraint in apt\n";
        my @prefix = ( $> == 0 ? () : ( $self->find_bin('sudo') // () ) );
        $self->run_cmd( @prefix, $apt, 'install', '-y', $spec->name ) or die "apt-get failed to install '" . $spec->name . "'\n";
        return $info;
    }
}
