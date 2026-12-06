use v5.40;
use experimental     qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Go : isa(Exotic::Provider) {
    use File::Path      qw(make_path);
    use File::Spec      ();
    use Exotic::Receipt ();
    use Exotic::Store   ();
    use Exotic::Version ();
    field $store : param = undef;
    ADJUST {
        $store //= Exotic::Store->new;
    }
    method id ()             {'go'}
    method supports_cross () {true}
    method available ()      { defined $self->find_bin('go') }
    my sub go_env_for ($abi) {
        return () unless defined $abi;
        my %os_map   = ( linux  => 'linux', windows => 'windows', darwin => 'darwin', freebsd => 'freebsd' );
        my %arch_map = ( x86_64 => 'amd64', arm64   => 'arm64',   x86    => '386',    arm     => 'arm' );
        my %env;
        $env{GOOS}   = $os_map{ $abi->{os} }     // $abi->{os}   if defined $abi->{os};
        $env{GOARCH} = $arch_map{ $abi->{arch} } // $abi->{arch} if defined $abi->{arch};
        return %env;
    }

    method info ( $spec, %opts ) {
        my $bin = $self->find_bin('go') // return undef;
        my $mod = $spec->name;
        if ( $spec->has_version && $spec->version->is_ref ) {
            return Exotic::Receipt->new(
                name     => $mod,
                version  => $spec->version->git_ref,
                kind     => 'binary',
                source   => 'sandbox',
                provider => $self->id,
                env      => { EXOTIC_GO_TAG => $spec->version->git_ref }
            );
        }
        my ( $out, $rc ) = $self->capture( $bin, 'list', '-m', '-versions', $mod );
        return undef if $rc != 0 || $out !~ /\S/;
        my ( undef, @tags ) = split /\s+/, trim($out);
        if ( !@tags ) {
            my ( $lout, $lrc ) = $self->capture( $bin, 'list', '-m', $mod . '@latest' );
            return undef if $lrc != 0;
            if ( $lout =~ /\A\S+\s+(\S+)/ ) {
                push @tags, $1;
            }
        }
        return undef unless @tags;
        my @compat;
        for my $tag (@tags) {
            ( my $clean = $tag ) =~ s/\A[vV](?=\d)//;
            if ( !$spec->has_version || $spec->matches_version($clean) ) {
                push @compat, { raw => $tag, clean => $clean };
            }
        }
        return undef unless @compat;
        my ($best) = sort { Exotic::Version::compare( $b->{clean}, $a->{clean} ) } @compat;
        return Exotic::Receipt->new(
            name     => $mod,
            version  => $best->{clean},
            kind     => 'binary',
            source   => 'sandbox',
            provider => $self->id,
            env      => { EXOTIC_GO_TAG => $best->{raw} }
        );
    }

    method install ( $spec, %opts ) {
        my $bin  = $self->find_bin('go')       // die "Provider 'go' is not available\n";
        my $info = $self->info( $spec, %opts ) // die "Go module '" . $spec->to_string . "' not found\n";
        my $abi  = $opts{abi}                  // Exotic::Store->detect_abi;
        my $host = Exotic::Store->detect_abi;
        my $tag  = $info->env->{EXOTIC_GO_TAG} // ( 'v' . $info->version );
        return $store->install(
            name     => $spec->name,
            version  => $info->version,
            kind     => 'binary',
            provider => $self->id,
            abi      => $abi,
            force    => $opts{force} // false,
            pin      => $opts{pin}   // true,
            builder  => sub ( $stage_dir, $final_prefix ) {
                my $bin_dir = File::Spec->catdir( $stage_dir, 'bin' );
                make_path($bin_dir);
                my %extra = ( GOBIN => $bin_dir );
                if ( $abi->{os} ne $host->{os} || $abi->{arch} ne $host->{arch} ) {
                    %extra = ( %extra, go_env_for($abi) );
                }
                local %ENV = ( %ENV, %extra );
                $self->run_cmd( $bin, 'install', $spec->name . '@' . $tag ) or die "go install failed for '" . $spec->to_string . "'\n";
                return { bin_dirs => [ File::Spec->catdir( $final_prefix, 'bin' ) ] };
            }
        );
    }
}
