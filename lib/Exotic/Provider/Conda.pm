use v5.40;
use experimental     qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Conda : isa(Exotic::Provider) {
    use File::Spec      ();
    use JSON::PP        qw(decode_json);
    use Exotic::Receipt ();
    use Exotic::Version ();
    method id ()             {'conda'}
    method supports_cross () {true}
    my sub conda_platform_for ($abi) {
        return undef unless defined $abi && defined $abi->{os};
        my $os   = $abi->{os};
        my $arch = $abi->{arch} // 'x86_64';
        if ( $os eq 'linux' ) {
            return $arch eq 'arm64' ? 'linux-aarch64' : 'linux-64';
        }
        elsif ( $os eq 'windows' ) {
            return $arch eq 'arm64' ? 'win-arm64' : 'win-64';
        }
        elsif ( $os eq 'darwin' ) {
            return $arch eq 'arm64' ? 'osx-arm64' : 'osx-64';
        }
        return "$os-$arch";
    }

    method conda_bin () {
        return $self->bin_path if defined $self->bin_path;
        return $self->find_bin('micromamba') // $self->find_bin('mamba') // $self->find_bin('conda');
    }
    method available () { defined $self->conda_bin }

    method info ( $spec, %opts ) {
        my $bin = $self->conda_bin // return undef;
        my ( $out, $rc ) = $self->capture( $bin, 'search', '--json', '-c', 'conda-forge', $spec->name );
        if ( $rc != 0 || $out !~ /\S/ ) {
            ( $out, $rc ) = $self->capture( $bin, 'repoquery', 'search', '--json', '-c', 'conda-forge', $spec->name );
        }
        return undef if $rc != 0 || $out !~ /\S/;
        my $data;
        try { $data = decode_json($out) } catch ($e) {
            return undef
        };
        return undef unless defined $data;
        my @records;
        if ( ref($data) eq 'HASH' ) {
            if ( ref( $data->{result} ) eq 'HASH' && ref( $data->{result}{pkgs} ) eq 'ARRAY' ) {
                @records = $data->{result}{pkgs}->@*;
            }
            elsif ( ref( $data->{ $spec->name } ) eq 'ARRAY' ) {
                @records = $data->{ $spec->name }->@*;
            }
            else {
                for my $k ( keys %$data ) {
                    push @records, $data->{$k}->@* if ref( $data->{$k} ) eq 'ARRAY';
                }
            }
        }
        elsif ( ref($data) eq 'ARRAY' ) {
            @records = @$data;
        }
        my %versions;
        my %rec_by_ver;
        for my $r (@records) {
            my $v = $r->{version};
            next unless defined $v && $v =~ /\S/;
            $versions{$v} = true;
            $rec_by_ver{$v} //= $r;
        }
        my @compat;
        for my $v ( keys %versions ) {
            if ( !$spec->has_version || $spec->matches_version($v) ) {
                push @compat, $v;
            }
        }
        return undef unless @compat;
        my ($best) = sort { Exotic::Version::compare( $b, $a ) } @compat;
        my $best_rec = $rec_by_ver{$best} // {};
        return Exotic::Receipt->new(
            name     => $spec->name,
            version  => $best,
            kind     => 'library',
            source   => 'sandbox',
            provider => $self->id,
            env      => $best_rec->{home} ? { EXOTIC_HOMEPAGE => $best_rec->{home} } : {}
        );
    }

    method install ( $spec, %opts ) {
        my $bin  = $self->conda_bin // die "Provider 'conda' is not available\n";
        my $info = $self->info( $spec, %opts );
        my $ver  = defined($info) ? $info->version : $spec->version_string;
        my $pfx  = $opts{prefix} // File::Spec->catdir( $ENV{EXOTIC_STORE} // File::Spec->tmpdir, 'conda', $spec->name, ( $ver // 'latest' ) );
        my @cmd  = ( $bin, 'create', '-y', '-c', 'conda-forge', '-p', $pfx );
        if ( defined $opts{abi} ) {
            my $plat = conda_platform_for( $opts{abi} );
            push @cmd, '--platform', $plat if defined $plat;
        }
        my $pkg_req = $spec->name . ( defined $ver ? "=$ver" : '' );
        push @cmd, $pkg_req;
        $self->run_cmd(@cmd) or die "conda create failed for '" . $spec->to_string . "'\n";
        my $target_os = $opts{abi} ? $opts{abi}{os} : ( $^O eq 'MSWin32' ? 'windows' : lc($^O) );
        my ( @bin_dirs, @inc_dirs, @lib_dirs, @pc_dirs );
        if ( $target_os eq 'windows' ) {
            for my $dir ( File::Spec->catdir( $pfx, 'Library', 'bin' ), File::Spec->catdir( $pfx, 'bin' ) ) {
                push @bin_dirs, $dir if -d $dir;
            }
            for my $dir ( File::Spec->catdir( $pfx, 'Library', 'include' ), File::Spec->catdir( $pfx, 'include' ) ) {
                push @inc_dirs, $dir if -d $dir;
            }
            for my $dir ( File::Spec->catdir( $pfx, 'Library', 'lib' ), File::Spec->catdir( $pfx, 'lib' ) ) {
                push @lib_dirs, $dir if -d $dir;
                my $pc = File::Spec->catdir( $dir, 'pkgconfig' );
                push @pc_dirs, $pc if -d $pc;
            }
        }
        else {
            push @bin_dirs, File::Spec->catdir( $pfx, 'bin' )     if -d File::Spec->catdir( $pfx, 'bin' );
            push @inc_dirs, File::Spec->catdir( $pfx, 'include' ) if -d File::Spec->catdir( $pfx, 'include' );
            for my $sub (qw(lib lib64)) {
                my $d = File::Spec->catdir( $pfx, $sub );
                if ( -d $d ) {
                    push @lib_dirs, $d;
                    my $pc = File::Spec->catdir( $d, 'pkgconfig' );
                    push @pc_dirs, $pc if -d $pc;
                }
            }
        }
        return Exotic::Receipt->new(
            name           => $spec->name,
            version        => $ver,
            kind           => 'library',
            source         => 'sandbox',
            provider       => $self->id,
            prefix         => $pfx,
            bin_dirs       => \@bin_dirs,
            include_dirs   => \@inc_dirs,
            lib_dirs       => \@lib_dirs,
            pkgconfig_dirs => \@pc_dirs
        );
    }
}
