use v5.40;
use experimental     qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Npm : isa(Exotic::Provider) {
    use File::Basename  qw(basename);
    use File::Path      qw(make_path);
    use File::Spec      ();
    use HTTP::Tiny      ();
    use JSON::PP        qw(decode_json);
    use Exotic::Receipt ();
    use Exotic::Store   ();
    use Exotic::Version ();
    field $store       : param = undef;
    field $http_client : param = undef;
    ADJUST {
        $store //= Exotic::Store->new;
    }
    method id ()             {'npm'}
    method supports_cross () {false}

    method node_pm_bin () {
        return $self->bin_path if defined $self->bin_path;
        return $self->find_bin('npm') // $self->find_bin('bun');
    }
    method available () { defined $self->node_pm_bin }

    method client_for () {
        return $http_client // HTTP::Tiny->new( verify_SSL => 1, timeout => 15 );
    }

    method info ( $spec, %opts ) {
        my $bin = $self->node_pm_bin // return undef;
        my $pkg = $spec->name;
        my @vers;
        if ( basename($bin) !~ /\Abun/i ) {
            my ( $out, $rc ) = $self->capture( $bin, 'view', $pkg, 'versions', '--json' );
            if ( $rc == 0 && $out =~ /\S/ ) {
                my $decoded;
                try { $decoded = decode_json($out) } catch ($e) {
                    $decoded = undef
                };
                if ( ref($decoded) eq 'ARRAY' ) {
                    @vers = $decoded->@*;
                }
                elsif ( defined $decoded && !ref($decoded) ) {
                    @vers = ($decoded);
                }
            }
        }
        if ( !@vers ) {
            my $res = $self->client_for->get( "https://registry.npmjs.org/$pkg", { headers => { Accept => 'application/json' } } );
            if ( $res->{success} && defined $res->{content} ) {
                my $data;
                try { $data = decode_json( $res->{content} ) } catch ($e) {
                    $data = undef
                };
                @vers = keys( ( $data->{versions} // {} )->%* ) if ref($data) eq 'HASH';
            }
        }
        return undef unless @vers;
        my @compat;
        for my $v (@vers) {
            my $ok = false;
            try { $ok = !$spec->has_version || $spec->matches_version($v) } catch ($e) {
                $ok = false
            };
            push @compat, $v if $ok;
        }
        return undef unless @compat;
        my ($best) = sort { Exotic::Version::compare( $b, $a ) } @compat;
        return Exotic::Receipt->new( name => $pkg, version => $best, kind => 'binary', source => 'sandbox', provider => $self->id );
    }

    method install ( $spec, %opts ) {
        my $bin  = $self->node_pm_bin          // die "Provider 'npm'/'bun' requires 'npm' or 'bun' on PATH\n";
        my $info = $self->info( $spec, %opts ) // die "npm package '" . $spec->to_string . "' not found\n";
        my $abi  = $opts{abi}                  // Exotic::Store->detect_abi;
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
                make_path($stage_dir);
                if ( basename($bin) =~ /\Abun/i ) {
                    $self->run_cmd( $bin, 'add', '--cwd', $stage_dir, $spec->name . '@' . $ver ) or
                        die "bun add failed for '" . $spec->to_string . "'\n";
                }
                else {
                    $self->run_cmd( $bin, 'install', '--no-save', '--prefix', $stage_dir, $spec->name . '@' . $ver ) or
                        die "npm install failed for '" . $spec->to_string . "'\n";
                }
                return { bin_dirs => [ File::Spec->catdir( $final_prefix, 'node_modules', '.bin' ) ] };
            }
        );
    }
}
