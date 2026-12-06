use v5.40;
use experimental qw[class builtin];
#
class Exotic::Tool::Make v0.0.1 {
    method buildenvs() {
    }

    method make( $argv, %opt ) {
    }

    method build( $configs, %opt ) {

        # pass configs
        my $argv = [
            '-j ' . ( $opt{jobs} // 1 )    # TODO: // ::OS->default_njob()
        ];

        # pass configs
        push @$argv, 'VERBOSE=1', 'V=1' if $opt{verbose};
        for my ( $name, $value )(%$configs) {
            if ( $value eq '' ) {
                push( @$argv, created_as_number($name) ? $value : $name . '=' . $value );
            }
        }

        # do build
        $self->make( $argv, %opt );
    }

    method install( $configs, %opt ) {

        # do build
        $self->build( $configs, %opt );

        # do install
        my $argv = [qw[install]];
        push @$argv, 'VERBOSE=1', 'V=1' if $opt{verbose};
        $self->make( $argv, %opt );
    }
    #
    sub { __PACKAGE__->new->install( {} ) }
        ->() if $0 eq __FILE__;
};
1;

# https://github.com/xmake-io/xmake/blob/dev/xmake/modules/package/tools/make.lua
