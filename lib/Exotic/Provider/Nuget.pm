use v5.40;
use experimental     qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Nuget : isa(Exotic::Provider) {
    use File::Spec      ();
    use HTTP::Tiny      ();
    use JSON::PP        qw(decode_json);
    use Exotic::Fetch   ();
    use Exotic::Receipt ();
    use Exotic::Store   ();
    use Exotic::Version ();
    field $store       : param = undef;
    field $fetch       : param = undef;
    field $http_client : param = undef;
    ADJUST {
        $store //= Exotic::Store->new;
        $fetch //= Exotic::Fetch->new( http_client => $http_client );
    }
    method id ()             {'nuget'}
    method supports_cross () {true}
    method available ()      {true}      # Works via NuGet v3 HTTPS API + pure-Perl zip extraction

    method client_for () {
        return $http_client // HTTP::Tiny->new( verify_SSL => 1, timeout => 15 );
    }
    my sub nuget_rid_for ($abi) {
        return undef unless defined $abi;
        my $os       = $abi->{os}   // 'linux';
        my $arch     = $abi->{arch} // 'x86_64';
        my %arch_map = ( x86_64 => 'x64', arm64 => 'arm64', x86 => 'x86', arm => 'arm' );
        my $na       = $arch_map{$arch} // $arch;
        return "win-$na"   if $os eq 'windows';
        return "osx-$na"   if $os eq 'darwin';
        return "linux-$na" if $os eq 'linux';
        return "$os-$na";
    }

    method info ( $spec, %opts ) {
        my $pkg     = $spec->name;
        my $lc_pkg  = lc($pkg);
        my $idx_url = "https://api.nuget.org/v3-flatcontainer/$lc_pkg/index.json";
        my $res     = $self->client_for->get( $idx_url, { headers => { Accept => 'application/json' } } );
        return undef unless $res->{success} && defined $res->{content};
        my $data;
        try { $data = decode_json( $res->{content} ) } catch ($e) {
            return undef
        };
        return undef unless ref($data) eq 'HASH' && ref( $data->{versions} ) eq 'ARRAY';
        my @compat;
        for my $v ( $data->{versions}->@* ) {
            my $ok = false;
            try { $ok = !$spec->has_version || $spec->matches_version($v) } catch ($e) {
                $ok = false
            };
            push @compat, $v if $ok;
        }
        return undef unless @compat;
        my ($best)    = sort { Exotic::Version::compare( $b, $a ) } @compat;
        my $lc_ver    = lc($best);
        my $nupkg_url = "https://api.nuget.org/v3-flatcontainer/$lc_pkg/$lc_ver/$lc_pkg.$lc_ver.nupkg";
        return Exotic::Receipt->new(
            name     => $pkg,
            version  => $best,
            kind     => 'library',
            source   => 'sandbox',
            provider => $self->id,
            env      => { EXOTIC_NUPKG_URL => $nupkg_url }
        );
    }

    method install ( $spec, %opts ) {
        my $info = $self->info( $spec, %opts ) // die "NuGet package '" . $spec->to_string . "' not found\n";
        my $abi  = $opts{abi}                  // Exotic::Store->detect_abi;
        my $ver  = $info->version;
        my $url  = $info->env->{EXOTIC_NUPKG_URL};
        my $rid  = nuget_rid_for($abi);
        return $store->install(
            name     => $spec->name,
            version  => $ver,
            kind     => 'library',
            provider => $self->id,
            abi      => $abi,
            force    => $opts{force} // false,
            pin      => $opts{pin}   // true,
            builder  => sub ( $stage_dir, $final_prefix ) {
                $fetch->fetch_and_extract( $url, $stage_dir, format => 'zip' );
                my ( @inc_dirs, @lib_dirs, @bin_dirs, @shared_libs, @static_libs );
                for my $inc_sub ( [ 'build', 'native', 'include' ], ['include'] ) {
                    my $s = File::Spec->catdir( $stage_dir, @$inc_sub );
                    push @inc_dirs, File::Spec->catdir( $final_prefix, @$inc_sub ) if -d $s;
                }
                for my $lib_sub ( ( $rid ? [ 'runtimes', $rid, 'native' ] : () ), [ 'build', 'native', 'lib' ], ['lib'] ) {
                    my $s = File::Spec->catdir( $stage_dir, @$lib_sub );
                    next unless -d $s;
                    my $f = File::Spec->catdir( $final_prefix, @$lib_sub );
                    push @lib_dirs, $f;
                    opendir my $dh, $s or next;
                    for my $entry ( sort readdir $dh ) {
                        next if $entry eq '.' || $entry eq '..';
                        next unless -f File::Spec->catfile( $s, $entry );
                        if ( $entry =~ /\.(?:so(?:\..*)?|dylib|dll)\z/i ) {
                            push @shared_libs, File::Spec->catfile( $f, $entry );
                        }
                        elsif ( $entry =~ /\.(?:a|lib)\z/i ) {
                            push @static_libs, File::Spec->catfile( $f, $entry );
                        }
                    }
                    closedir $dh;
                }
                my $tools_s = File::Spec->catdir( $stage_dir, 'tools' );
                push @bin_dirs, File::Spec->catdir( $final_prefix, 'tools' ) if -d $tools_s;
                return {
                    bin_dirs     => \@bin_dirs,
                    include_dirs => \@inc_dirs,
                    lib_dirs     => \@lib_dirs,
                    shared_libs  => \@shared_libs,
                    static_libs  => \@static_libs
                };
            }
        );
    }
}
