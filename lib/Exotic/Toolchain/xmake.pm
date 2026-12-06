use v5.40;
use experimental qw[class builtin];
#
class Exotic::Toolchain v0.0.1 {
    field $name        : param;
    field $kind        : reader;
    field $homepage    : reader;
    field $description : reader;
    field @runtimes    : reader;
    field %toolset     : reader;
    field @on_check;
    field @on_load;
    #
    sub toolchain($name) { warn $name; __PACKAGE__->new( name => $name ) }
    #
    method set_kind($val)             { $kind           = $val;   $self }
    method set_homepage($val)         { $homepage       = $val;   $self }
    method set_description($val)      { $description    = $val;   $self }
    method set_runtimes(@vals)        { @runtimes       = @vals;  $self }
    method set_toolset( $tool, @val ) { $toolset{$tool} = [@val]; $self }
    #
    method on_check($code) { push @on_check, $code; $self }
    method on_load($code)  { push @on_load,  $code; $self }
};

package Exotic::Toolchain::perl v0.0.1 {

    sub toolchain_perl( $version = sprintf '%vd', $^V ) {
        my $suffix = defined $version ? '-' . $version : '';
        Exotic::Toolchain::toolchain( 'perl' . $suffix )
            ->set_kind('standalone')
            ->set_homepage('https://www.perl.org/')
            ->set_description( sprintf 'perl %d, version %d, subversion %d', $^V =~ /[v\.](\d+)/g )
            ->set_runtimes( 'stdc++_static', 'stdc++_shared' )
            ->
            #
            set_toolset( 'cpanm', 'cpanm' )->set_toolset( 'cpan', 'cpan' )->set_toolset( 'perldoc', 'perldoc' )->
            #
            on_check(
            sub ($toolchain) {
                require Exotic;
                Exotic::find_tool( 'perl', { program => 'perl' . $suffix } );
            }
            )->
            #
            on_load(
            sub ($toolchain) {
            }
            );
    }
    toolchain_perl() if $0 eq __FILE__;
}

package Exotic::Toolchain::gcc v0.0.1 {

    sub toolchain_gcc( $version = () ) {
        my $suffix = defined $version ? '-' . $version : '';
        Exotic::Toolchain::toolchain( 'gcc' . $suffix )
            ->set_kind('standalone')
            ->set_homepage('https://gcc.gnu.org/')
            ->set_description( 'GNU Compiler Collection' . ( $version and ( ' (' . $version . ')' ) or '' ) )
            ->set_runtimes( 'stdc++_static', 'stdc++_shared' )->
            #
            set_toolset( 'cc', 'gcc' . $suffix )
            ->set_toolset( 'cxx',     'g++' . $suffix, 'gcc' . $suffix )
            ->set_toolset( 'ld',      'g++' . $suffix, 'gcc' . $suffix )
            ->set_toolset( 'sh',      'g++' . $suffix, 'gcc' . $suffix )
            ->set_toolset( 'ar',      'ar' )
            ->set_toolset( 'strip',   'strip' )
            ->set_toolset( 'objcopy', 'objcopy' )
            ->set_toolset( 'ranlib',  'ranlib' )
            ->set_toolset( 'mm',      'gcc' . $suffix )
            ->set_toolset( 'mxx',     'g++' . $suffix, 'gcc' . $suffix )
            ->set_toolset( "as",      "gcc" . $suffix )->
            #
            on_check(
            sub ($toolchain) {
                require Exotic;
                Exot::Detect::find_tool( 'gcc', { program => 'gcc' . $suffix } );
            }
            )->
            #
            on_load(
            sub ($toolchain) {

                # add march flags
                my $march;
                if ( $toolchain->is_arch( "x86_64", "x64" ) ) {
                    $march = '-m64';
                }
                elsif ( $toolchain->is_arch( "i386", "x86" ) ) {
                    $march = '-m32';
                }
                if ($march) {
                    $toolchain->add( "cxflags", $march );
                    $toolchain->add( "mxflags", $march );
                    $toolchain->add( "asflags", $march );
                    $toolchain->add( "ldflags", $march );
                    $toolchain->add( "shflags", $march );
                }
            }
            );
    }
    toolchain_gcc() if $0 eq __FILE__;
};
#
1;
