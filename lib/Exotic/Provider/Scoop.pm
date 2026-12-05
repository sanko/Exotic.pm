use v5.40;
use experimental     qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Scoop : isa(Exotic::Provider) {
    use File::Spec      ();
    use JSON::PP        qw(decode_json);
    use Exotic::Receipt ();
    use Exotic::Version ();
    method id ()                 {'scoop'}
    method is_system_mutating () {false}         # Installs locally into ~/scoop without admin rights
    method supports_cross ()     {false}
    method supported_oses ()     {qw[windows]}

    method scoop_bin () {
        return $self->bin_path if defined $self->bin_path;
        return undef unless $^O eq 'MSWin32';
        my $bin = $self->find_bin('scoop');
        return $bin if defined $bin;
        if ( my $user = $ENV{USERPROFILE} ) {
            my $shim = File::Spec->catfile( $user, 'scoop', 'shims', 'scoop.cmd' );
            return $shim if -f $shim;
        }
        return undef;
    }

    method scoop_root () {
        return $ENV{SCOOP}                                      if defined $ENV{SCOOP} && $ENV{SCOOP} ne '';
        return File::Spec->catdir( $ENV{USERPROFILE}, 'scoop' ) if $ENV{USERPROFILE};
        return undef;
    }
    method available () { defined $self->scoop_bin }

    method info ( $spec, %opts ) {
        my $bin = $self->scoop_bin // return undef;
        my ( $out, $rc ) = $self->capture( $bin, 'cat', $spec->name );
        my ( $ver, $desc, $home );
        if ( $rc == 0 && $out =~ /\A\s*\{/ ) {
            my $manifest;
            try { $manifest = decode_json($out) } catch ($e) {
                $manifest = undef
            };
            if ( ref($manifest) eq 'HASH' ) {
                $ver  = $manifest->{version};
                $desc = $manifest->{description};
                $home = $manifest->{homepage};
            }
        }

        # Fallback to scoop info parsing
        if ( !defined $ver ) {
            ( $out, $rc ) = $self->capture( $bin, 'info', $spec->name );
            return undef if $rc != 0 || $out !~ /\S/;
            ($ver)  = $out =~ /Version\s*:\s*(\S+)/i;
            ($desc) = $out =~ /Description\s*:\s*(.+)/i;
            ($home) = $out =~ /Website\s*:\s*(\S+)/i;
        }
        return undef unless defined $ver;
        return undef if $spec->has_version && !$spec->matches_version($ver);
        my $root          = $self->scoop_root;
        my $installed_dir = defined($root) ? File::Spec->catdir( $root, 'apps', $spec->name, 'current' ) : undef;
        return Exotic::Receipt->new(
            name     => $spec->name,
            version  => $ver,
            kind     => 'binary',
            source   => 'sandbox',
            provider => $self->id,
            prefix   => ( -d ( $installed_dir // '' ) ? $installed_dir : undef ),
            env      => $home ? { EXOTIC_HOMEPAGE => $home } : {}
        );
    }
    method search ($query, %opts) {
          my $bin = $self->scoop_bin // return ();
          (my $q = $query) =~ s/[*?]//g;
          my ($out, $rc) = $self->capture($bin, 'search', $q);
          return () if $rc != 0 || $out !~ /\S/;
    #
          my @hits;
          for my $line (split /\r?\n/, $out) {
              next if $line =~ /\A\s*(?:Name|----|\z|Results from)/i;
              if ($line =~ /\A\s*([A-Za-z0-9._-]+)\s+(\S+)\s+(\S+)/) {
                  push @hits, { name => $1, version => $2, provider => 'scoop', repo => $3 };
              }
          }
          return @hits;
      }
    method install ( $spec, %opts ) {
        my $bin  = $self->scoop_bin            // die "Provider 'scoop' is not available\n";
        my $info = $self->info( $spec, %opts ) // die "Package '" . $spec->to_string . "' not found in scoop\n";
        $self->run_cmd( $bin, 'install', $spec->name ) or die "scoop install failed for '" . $spec->name . "'\n";
        my $root    = $self->scoop_root;
        my $app_dir = defined($root) ? File::Spec->catdir( $root, 'apps', $spec->name, 'current' ) : undef;
        my $shims   = defined($root) ? File::Spec->catdir( $root, 'shims' ) : undef;
        my @bin_dirs;
        push @bin_dirs, $app_dir if defined $app_dir && -d $app_dir;
        push @bin_dirs, $shims   if defined $shims   && -d $shims;
        return Exotic::Receipt->new(
            name     => $spec->name,
            version  => $info->version,
            kind     => 'binary',
            source   => 'sandbox',
            provider => $self->id,
            prefix   => $app_dir,
            bin_dirs => \@bin_dirs
        );
    }
}
