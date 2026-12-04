use v5.40;
use experimental qw(class builtin);

class Exotic::Provider::Vcpkg : isa(Exotic::Provider) {
    use Exotic::Receipt ();
    #
    method id ()             {'vcpkg'}
    method supports_cross () {true}
    method available ()      { defined $self->find_bin('vcpkg') }
    #
    my sub vcpkg_triplet ( $spec, $abi ) {
        return $spec->name if $spec->name =~ /:/;
        return $spec->name unless defined $abi;
        my $arch = $abi->{arch} eq 'x86_64' ? 'x64' : $abi->{arch};
        my $os   = $abi->{os} eq 'darwin'   ? 'osx' : $abi->{os};
        return $spec->name . ":$arch-$os";
    }

    method info ( $spec, %opts ) {
        my $bin = $self->find_bin('vcpkg') // return undef;
        my ( $out, $rc ) = $self->capture( $bin, 'search', $spec->name );
        return undef if $rc != 0 || $out !~ /\S/;
        #
        my ($ver) = $out =~ /\A\Q@{[$spec->name]}\E\s+(\S+)/m;
        return undef unless defined $ver;
        return undef if $spec->has_version && !$spec->matches_version($ver);
        #
        return Exotic::Receipt->new( name => $spec->name, version => $ver, kind => 'library', source => 'sandbox', provider => 'vcpkg' );
    }

    method install ( $spec, %opts ) {
        my $bin  = $self->find_bin('vcpkg')    // die "Provider 'vcpkg' is not available\n";
        my $info = $self->info( $spec, %opts ) // die "Package '" . $spec->to_string . "' is unavailable or fails version constraint in vcpkg\n";
        $self->run_cmd( $bin, 'install', vcpkg_triplet( $spec, $opts{abi} ) ) or die "vcpkg failed to install '" . $spec->name . "'\n";
        return $info;
    }
}
