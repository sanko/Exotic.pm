use v5.40;
use experimental     qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Cargo : isa(Exotic::Provider) {
    use File::Path      qw(make_path);
    use File::Spec      ();
    use Exotic::Receipt ();
    use Exotic::Store   ();
    use Exotic::Version ();
    field $store : param = undef;
    ADJUST {
        $store //= Exotic::Store->new;
    }
    method id ()             {'cargo'}
    method supports_cross () {true}
    method available ()      { defined $self->find_bin('cargo') }
    my sub rust_triple_for ($abi) {
        return undef unless defined $abi;
        my %arch_map = ( x86_64 => 'x86_64', arm64 => 'aarch64', x86 => 'i686', arm => 'arm' );
        my $arch     = $arch_map{ $abi->{arch} // 'x86_64' } // $abi->{arch};
        my $os       = $abi->{os}                            // '';
        my $crt      = $abi->{crt}                           // 'gnu';
        return "$arch-unknown-linux-$crt"                                            if $os eq 'linux';
        return ( $crt eq 'msvc' ? "$arch-pc-windows-msvc" : "$arch-pc-windows-gnu" ) if $os eq 'windows';
        return "$arch-apple-darwin"                                                  if $os eq 'darwin';
        return "$arch-unknown-$os";
    }

    method info ( $spec, %opts ) {
        my $bin = $self->find_bin('cargo') // return undef;
        my $pkg = $spec->name;
        my ( $out, $rc ) = $self->capture( $bin, 'search', '--limit', '5', $pkg );
        my @found;
        if ( $rc == 0 ) {
            while ( $out =~ /^\Q$pkg\E\s*=\s*"([^"]+)"/mg ) {
                push @found, $1;
            }
        }
        my @compat = grep { !$spec->has_version || $spec->matches_version($_) } @found;
        my ($best) = sort { Exotic::Version::compare( $b, $a ) } @compat;

        # Allow exact version pins even when crates.io has a newer latest version
        if ( !defined($best) && $spec->has_version && $spec->version_string =~ /\A=?(\d+\.\d+\.\d+(?:-[A-Za-z0-9._-]+)?)\z/ ) {
            $best = $1;
        }
        return undef unless defined $best;
        return Exotic::Receipt->new( name => $pkg, version => $best, kind => 'binary', source => 'sandbox', provider => $self->id );
    }

    method search ( $query, %opts ) {
        my $bin = $self->find_bin('cargo') // return ();
        ( my $q = $query ) =~ s/[*?]//g;
        my ( $out, $rc ) = $self->capture( $bin, 'search', '--limit', '15', $q );
        return () if $rc != 0 || $out !~ /\S/;
        #
        my @hits;
        for my $line ( split /\r?\n/, $out ) {
            if ( $line =~ /\A([A-Za-z0-9_-]+)\s*=\s*"([^"]+)"(?:\s*#\s*(.*))?/ ) {
                push @hits, { name => $1, version => $2, description => ( $3 // '' ), provider => 'cargo', repo => 'crates.io' };
            }
        }
        return @hits;
    }

    method install ( $spec, %opts ) {
        my $bin  = $self->find_bin('cargo')    // die "Provider 'cargo' is not available\n";
        my $info = $self->info( $spec, %opts ) // die "Package '" . $spec->to_string . "' not found in cargo\n";
        my $abi  = $opts{abi}                  // Exotic::Store->detect_abi;
        my $host = Exotic::Store->detect_abi;
        my $ver  = $info->version;
        return $store->install(
            name     => $spec->name,
            version  => $ver,
            kind     => 'binary',
            provider => $self->id,
            abi      => $abi,
            force    => $opts{force} // false,
            pin      => $opts{pin}   // true,
            builder  => sub ( $stage_dir, $final_prefix ) {
                make_path( File::Spec->catdir( $stage_dir, 'bin' ) );
                my @cmd = ( $bin, 'install', $spec->name, '--version', $ver, '--root', $stage_dir );
                if ( $abi->{os} ne $host->{os} || $abi->{arch} ne $host->{arch} || $abi->{crt} ne $host->{crt} ) {
                    push @cmd, '--target', rust_triple_for($abi);
                }
                $self->run_cmd(@cmd) or die "cargo install failed for '" . $spec->to_string . "'\n";
                return { bin_dirs => [ File::Spec->catdir( $final_prefix, 'bin' ) ] };
            }
        );
    }
}
