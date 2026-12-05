use v5.40;
use experimental qw(class builtin);

class Exotic::Provider::Xrepo : isa(Exotic::Provider) {
    use Exotic::Receipt ();
    #
    method id ()             {'xrepo'}
    method supports_cross () {true}
    method available ()      { defined $self->find_bin('xrepo') }
    #
    my sub target_flags ($abi) {
        return () unless defined $abi;
        my %plat_map = ( windows => 'windows', darwin => 'macosx', linux => 'linux' );
        my $p        = $plat_map{ $abi->{os} // '' } // $abi->{os};
        my @flags;
        push @flags, '-p', $p           if defined $p;
        push @flags, '-a', $abi->{arch} if defined $abi->{arch};
        return @flags;
    }
    my sub xrepo_pkg_arg ($spec) {
        return $spec->has_version ? ( $spec->name . ' ' . $spec->version_string ) : $spec->name;
    }

    method info ( $spec, %opts ) {
        my $bin = $self->find_bin('xrepo') // return undef;
        my @cmd = ( $bin, 'info', target_flags( $opts{abi} ), xrepo_pkg_arg($spec) );
        my ( $out, $rc ) = $self->capture(@cmd);
        return undef if $rc != 0 || $out !~ /\S/;
        #
        my ($ver) = $out =~ /version\s*:\s*(\S+)/i;
        my ($url) = $out =~ /homepage\s*:\s*(\S+)/i;
        if ( defined $ver && $spec->has_version && !$spec->matches_version($ver) ) {
            return undef;
        }
        #
        return Exotic::Receipt->new(
            name     => $spec->name,
            version  => $ver,
            kind     => 'library',
            source   => 'sandbox',
            provider => 'xrepo',
            env      => $url ? { EXOTIC_HOMEPAGE => $url } : {}
        );
    }
    method search ($query, %opts) {
          my $bin = $self->find_bin('xrepo') // return ();
          my ($out, $rc) = $self->capture($bin, 'search', $query);
          return () if $rc != 0 || $out !~ /\S/;
    #
          my @hits;
          for my $line (split /\r?\n/, $out) {
              if ($line =~ /^\s*->\s*([^\s:]+?)-([0-9A-Za-z._+v-]+):\s*(.+?)(?:\s*\(in\s+([^)]+)\))?\s*\z/) {
                  push @hits, {
                      name        => $1,
                      version     => $2,
                      description => $3,
                      provider    => 'xrepo',
                      repo        => $4 // 'xmake-repo',
                  };
              }
          }
          return @hits;
      }
    method install ( $spec, %opts ) {
        my $bin = $self->find_bin('xrepo') // die "Provider 'xrepo' is not available on PATH\n";
        my @cmd = ( $bin, 'install', '-y', target_flags( $opts{abi} ), xrepo_pkg_arg($spec) );
        $self->run_cmd(@cmd) or die "xrepo failed to install '" . $spec->to_string . "'\n";
        #
        return $self->info( $spec, %opts ) // Exotic::Receipt->new(
            name     => $spec->name,
            version  => $spec->version_string,
            kind     => 'library',
            source   => 'sandbox',
            provider => 'xrepo'
        );
    }
}
