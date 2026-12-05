use v5.40;
use experimental qw[class builtin];

class Exotic::Provider::Brew : isa(Exotic::Provider) {
    use JSON::PP        qw[decode_json];
    use Exotic::Receipt ();
    #
    method id ()                 {'brew'}
    method is_system_mutating () {true}
    method supported_oses ()     {qw(darwin linux)}
    method available ()          { return false unless $self->supports_os; defined $self->find_bin('brew') }

    method info ( $spec, %opts ) {
        my $brew = $self->find_bin('brew') // return undef;
        my ( $out, $rc ) = $self->capture( $brew, 'info', '--json=v2', $spec->name );
        return undef if $rc != 0 || $out !~ /\S/;
        #
        my $data;
        try { $data = decode_json($out) } catch ($e) {
            return undef
        };
        my $entry = ( $data->{formulae} // [] )->[0] // ( $data->{casks} // [] )->[0] // return undef;
        my $ver   = $entry->{versions}{stable} // $entry->{version};
        #
        return undef if $spec->has_version && ( !defined($ver) || !$spec->matches_version($ver) );
        #
        return Exotic::Receipt->new( name => $spec->name, version => $ver, kind => 'library', source => 'system', provider => 'brew' );
    }
    method search ($query, %opts) {
          my $bin = $self->find_bin('brew') // return ();
          (my $q = $query) =~ s/[*?]//g;
          my ($out, $rc) = $self->capture($bin, 'search', $q);
          return () if $rc != 0 || $out !~ /\S/;

          my @hits;
          for my $line (split /\r?\n/, $out) {
              if ($line =~ /\A([A-Za-z0-9_-]+)\s*=\s*"([^"]+)"(?:\s*#\s*(.*))?/) {
                  push @hits, { name => $1, version => $2, description => ($3 // ''), provider => 'brew' };
              }
          }
          return @hits;
      }
    method install ( $spec, %opts ) {
        my $brew = $self->find_bin('brew')     // die "Provider 'brew' is not available\n";
        my $info = $self->info( $spec, %opts ) // die "Package '" . $spec->to_string . "' is unavailable or fails version constraint in brew\n";
        $self->run_cmd( $brew, 'install', $spec->name ) or die "brew failed to install '" . $spec->name . "'\n";
        return $info;
    }
}
