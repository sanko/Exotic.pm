use v5.40;
use experimental qw(class builtin);

class Exotic::Provider {
    use Config     qw(%Config);
    use File::Spec ();
    #
    field $cmd_runner : param = undef;
    field $bin_path : param : reader = undef;
    #
    method id ()                    { die "Provider subclass must implement id()\n" }
    method is_system_mutating ()    {false}
    method supports_cross ()        {false}
    method search ( $query, %opts ) { () }
    #
    method available () {false}
    method info    ( $spec, %opts ) {undef}
    method install ( $spec, %opts ) { die $self->id . " does not implement install()\n" }

    method find_bin ($bin) {
        return $bin_path if defined $bin_path && $bin_path ne '';
        #
        my $sep  = $^O eq 'MSWin32' ? ';' : ':';
        my @exts = ('');
        if ( $^O eq 'MSWin32' && $bin !~ /\.[A-Za-z0-9]+\z/ ) {
            my $pathext = $ENV{PATHEXT} // '.COM;.EXE;.BAT;.CMD';
            @exts = ( '', split /;/, $pathext );
        }
        for my $dir ( split /\Q$sep\E/, ( $ENV{PATH} // '' ) ) {
            next unless defined $dir && $dir ne '';
            for my $ext (@exts) {
                my $p = File::Spec->catfile( $dir, "$bin$ext" );
                return $p if -f $p && !-d $p && ( -x $p || ( $^O eq 'MSWin32' && $ext ne '' ) );
            }
        }
        return undef;
    }

    method capture (@cmd) {
        if ( ref($cmd_runner) eq 'CODE' ) {
            return $cmd_runner->( 'capture', \@cmd );
        }
        open my $old_err, '>&', \*STDERR;
        open STDERR,      '>',  File::Spec->devnull;
        my $ok = open my $fh, '-|', @cmd;
        open STDERR, '>&', $old_err if $old_err;
        return ( '', -1 ) unless $ok;
        #
        local $/;
        my $out = <$fh> // '';
        close $fh;
        return ( $out, $? >> 8 );
    }

    method run_cmd (@cmd) {
        if ( ref($cmd_runner) eq 'CODE' ) {
            return $cmd_runner->( 'run', \@cmd );
        }
        return system(@cmd) == 0;
    }
    my sub norm_os_name ($raw) {
        my $o = lc( $raw // $^O );
        return 'windows' if $o eq 'mswin32' || $o eq 'win32';
        return 'darwin'  if $o eq 'macos';
        return $o;
    }
    method supported_oses () { () }    # empty list = supported on all OSes

    method supports_os ( $target_os = undef ) {
        my @allowed = $self->supported_oses;
        return true unless @allowed;
        my $check = norm_os_name( $target_os // $^O );
        return ( grep { $_ eq $check } @allowed ) ? true : false;
    }
}
