use v5.40;
use experimental     qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::Alien : isa(Exotic::Provider) {
    use builtin         qw(load_module);
    use File::Spec      ();
    use Exotic::Receipt ();
    use Exotic::Version ();
    method id ()                 {'alien'}
    method is_system_mutating () {false}
    method supports_cross ()     {false}
    method available ()          {true}
    my sub split_flags ($str) {
        return () unless defined $str && $str =~ /\S/;
        my @tokens;
        my $cur    = '';
        my $in_tok = false;
        my $quote  = undef;
        my $len    = length($str);
        for ( my $i = 0; $i < $len; $i++ ) {
            my $ch = substr( $str, $i, 1 );
            if ( defined $quote ) {
                if ( $ch eq $quote ) {
                    $quote = undef;
                }
                else {
                    $cur .= $ch;
                }
                $in_tok = true;
            }
            elsif ( $ch eq '"' || $ch eq "'" ) {
                $quote  = $ch;
                $in_tok = true;
            }
            elsif ( $ch =~ /\s/ ) {
                if ($in_tok) {
                    push @tokens, $cur;
                    $cur    = '';
                    $in_tok = false;
                }
            }
            else {
                $cur .= $ch;
                $in_tok = true;
            }
        }
        push @tokens, $cur if $in_tok;
        return @tokens;
    }
    my sub resolve_alien_module ($name) {
        my @candidates = $name =~ /\AAlien::/ ? ($name) : ("Alien::$name");
        if ( $name !~ /::/ && $name =~ /\A[a-z]/ ) {
            push @candidates, 'Alien::' . ucfirst($name);
        }
        for my $mod (@candidates) {
            my $loaded = true;
            try { load_module($mod) } catch ($e) {
                $loaded = false
            };
            return $mod if $loaded && $mod->can('cflags') && $mod->can('libs');
        }
        return undef;
    }

    method info ( $spec, %opts ) {
        my $mod = resolve_alien_module( $spec->name ) // return undef;
        my $ver;
        if ( $mod->can('version') ) {
            my $raw_v = $mod->version;
            $ver = defined($raw_v) && $raw_v =~ /\S/ ? trim("$raw_v") : undef;
        }
        if ( $spec->has_version ) {
            return undef unless defined $ver;
            my $norm = Exotic::Version->normalize_distro($ver) // $ver;
            my $ok   = false;
            try { $ok = $spec->matches_version($norm) } catch ($e) {
                $ok = false
            };
            return undef unless $ok;
        }
        my $itype      = $mod->can('install_type')                      ? ( $mod->install_type // 'system' ) : 'system';
        my $source     = $itype eq 'share'                              ? 'sandbox'                          : 'system';
        my $prefix     = ( $itype eq 'share' && $mod->can('dist_dir') ) ? $mod->dist_dir                     : undef;
        my $cflags_raw = $opts{static} && $mod->can('cflags_static')    ? $mod->cflags_static                : $mod->cflags;
        my $libs_raw   = $opts{static} && $mod->can('libs_static')      ? $mod->libs_static                  : $mod->libs;
        my ( @inc, @def, @cflags );
        for my $tok ( split_flags( $cflags_raw // '' ) ) {
            if ( $tok =~ /\A-I(.+)\z/ ) {
                push @inc, File::Spec->canonpath($1);
            }
            elsif ( $tok =~ /\A-D(.+)\z/ ) {
                push @def, $1;
            }
            else {
                push @cflags, $tok;
            }
        }
        my ( @ldirs, @libs, @ldflags );
        for my $tok ( split_flags( $libs_raw // '' ) ) {
            if ( $tok =~ /\A-L(.+)\z/ ) {
                push @ldirs, File::Spec->canonpath($1);
            }
            elsif ( $tok =~ /\A-l(.+)\z/ ) {
                push @libs, $1;
            }
            else {
                push @ldflags, $tok;
            }
        }
        my @shared = $mod->can('dynamic_libs')    ? grep { defined && $_ ne '' } $mod->dynamic_libs      : ();
        my @bins   = $mod->can('bin_dir')         ? grep { defined && $_ ne '' } $mod->bin_dir           : ();
        my $kind   = ( @libs || @shared || @inc ) ? ( ( @libs || @shared ) ? 'library' : 'header_only' ) : 'binary';
        return Exotic::Receipt->new(
            name         => $spec->name,
            version      => $ver,
            kind         => $kind,
            source       => $source,
            provider     => $self->id,
            prefix       => $prefix,
            bin_dirs     => \@bins,
            include_dirs => \@inc,
            defines      => \@def,
            cflags       => \@cflags,
            lib_dirs     => \@ldirs,
            libs         => \@libs,
            ldflags      => \@ldflags,
            shared_libs  => \@shared
        );
    }

    method install ( $spec, %opts ) {
        return $self->info( $spec, %opts ) // die "Alien module for '" . $spec->to_string . "' is not installed or fails version constraint\n";
    }
}
