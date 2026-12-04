use v5.40;
use experimental qw(class builtin);

class Exotic::Probe {
    use Config          qw(%Config);
    use File::Basename  qw(dirname);
    use File::Spec      ();
    use Exotic::Version ();
    use Exotic::Spec    ();
    use Exotic::Receipt ();
    #
    my sub norm_os ($raw) {
        my $o = lc( $raw // $^O );
        return 'windows' if $o eq 'mswin32' || $o eq 'win32';
        return 'darwin'  if $o eq 'macos';
        return $o;
    }
    my sub norm_arch ($raw) {
        return undef unless defined $raw;
        return 'x86_64' if $raw =~ /x86[_-]?64|amd64|x64/i;
        return 'arm64'  if $raw =~ /aarch64|arm64/i;
        return 'x86'    if $raw =~ /i[3-6]86|\bx86\b/i;
        return 'arm'    if $raw =~ /\Aarm/i;
        return lc($raw);
    }
    #
    my $HOST_OS   = norm_os($^O);
    my $HOST_ARCH = norm_arch( $Config{archname} );
    #
    field $pkgconfig_dirs    : param = undef;
    field $path_dirs         : param = undef;
    field $include_dirs      : param = undef;
    field $lib_dirs          : param = undef;
    field $use_default_paths : param = true;
    field $os                : param = $^O;
    field $arch              : param = undef;
    field $sysroot           : param = undef;
    #
    ADJUST {
        $os      = norm_os($os);
        $arch    = norm_arch($arch);
        $sysroot = File::Spec->canonpath($sysroot) if defined $sysroot && $sysroot ne '';
    }
    #
    method is_cross () {
        return true if $os ne $HOST_OS;
        return true if defined($arch) && defined($HOST_ARCH) && $arch ne $HOST_ARCH;
        return false;
    }
    #
    my sub dedup_dirs (@dirs) {
        my %seen;
        return grep { defined($_) && $_ ne '' && -d $_ && !$seen{$_}++ } @dirs;
    }
    my sub path_sep_for ($target_os) {
        return $target_os eq 'windows' ? ';' : $Config{path_sep};
    }
    my sub split_env_paths ( $val, $sep ) {
        return () unless defined $val && $val ne '';
        return grep { defined($_) && $_ ne '' } split /\Q$sep\E/, $val;
    }
    my sub to_spec ($target) {
        return $target if $target isa Exotic::Spec;
        return Exotic::Spec->parse($target);
    }
    my sub apply_sysroot ( $path, $root ) {
        return File::Spec->canonpath($path) unless defined $root && $root ne '' && defined $path && $path ne '';
        my $canon_path = File::Spec->canonpath($path);
        return $canon_path                     if index( lc($canon_path), lc($root) ) == 0;
        return File::Spec->catdir( $root, $1 ) if $path =~ m{\A[\\/]+(.*)\z};
        return $canon_path;
    }
    my sub gnu_arch_for ($target_arch) {
        return undef unless defined $target_arch;
        return 'aarch64' if $target_arch eq 'arm64';
        return $target_arch;
    }
    my sub version_satisfies ( $spec, $raw_ver ) {
        return true  unless $spec->has_version;
        return false unless defined $raw_ver && $raw_ver =~ /\S/;
        #
        my $norm = Exotic::Version->normalize_distro($raw_ver);
        return false unless defined $norm && $norm ne '';
        #
        my $ok = false;
        try {
            $ok = $spec->matches_version($norm);
        }
        catch ($e) {
            $ok = $spec->matches_version($raw_ver);
        }
        return $ok;
    }

    # Quote-aware token splitter that preserves Windows backslashes in paths
    my sub split_flags ($str) {
        return () unless defined $str && $str =~ /\S/;
        my @tokens;
        my $cur    = '';
        my $in_tok = false;
        my $quote  = undef;
        my $len    = length($str);
        #
        for ( my $i = 0; $i < $len; $i++ ) {
            my $ch = substr( $str, $i, 1 );
            if ( defined $quote ) {
                if ( $ch eq '\\' && $quote eq '"' && $i + 1 < $len ) {
                    my $next = substr( $str, $i + 1, 1 );
                    if ( $next eq '"' || $next eq '\\' ) {
                        $cur .= $next;
                        $i++;
                        next;
                    }
                }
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
    my sub expand_pc_vars ( $text, $vars ) {
        return $text unless defined $text;
        my $out = $text;
        for ( 1 .. 16 ) {
            my $changed = (
                $out =~ s/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/
                exists $vars->{$1} ? $vars->{$1} : ''
            /ge
            );
            last unless $changed;
        }
        return $out;
    }
    my sub parse_pc_requires ($raw) {
        return () unless defined $raw && $raw =~ /\S/;
        my @reqs;
        my $s = trim($raw);
        #
        while ( $s ne '' ) {
            $s =~ s/\A[\s,]+//;
            last if $s eq '';
            if ( $s =~ s/\A([^\s,<>=!]+)\s*(?:(>=|<=|!=|=|>|<)\s*([^\s,]+))?// ) {
                my ( $pkg, $op, $ver ) = ( $1, $2, $3 );
                if ( defined $op && defined $ver ) {
                    push @reqs, "$pkg\@$op$ver";
                }
                else {
                    push @reqs, $pkg;
                }
            }
            else {
                last;
            }
        }
        return @reqs;
    }
    my sub parse_pc_file ( $path, $root = undef ) {
        open my $fh, '<:raw', $path or return undef;
        local $/;
        my $raw = <$fh> // '';
        close $fh;
        #
        $raw =~ s/\r\n/\n/g;
        $raw =~ s/\\\n[ \t]*/ /g;
        #
        my %vars = ( pcfiledir => File::Spec->canonpath( dirname($path) ) );
        my %fields;
        #
        for my $line ( split /\n/, $raw ) {
            next if $line =~ /\A\s*(?:#|\z)/;
            $line =~ s/\s+#.*\z//;
            $line = trim($line);
            next if $line eq '';
            #
            if ( $line =~ /\A([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)\z/ ) {
                my ( $k, $v ) = ( $1, $2 );
                $vars{$k} = trim($v);
            }
            elsif ( $line =~ /\A([A-Za-z_][A-Za-z0-9_.]*)\s*:\s*(.*)\z/ ) {
                my ( $k, $v ) = ( $1, $2 );
                $fields{ lc($k) } = trim($v);
            }
        }
        #
        for my $k ( keys %fields ) {
            $fields{$k} = expand_pc_vars( $fields{$k}, \%vars );
        }
        #
        my ( @inc, @def, @cflags );
        for my $tok ( split_flags( $fields{cflags} // '' ) ) {
            if ( $tok =~ /\A-I(.+)\z/ ) {
                push @inc, apply_sysroot( $1, $root );
            }
            elsif ( $tok =~ /\A-D(.+)\z/ ) {
                push @def, $1;
            }
            else {
                push @cflags, $tok;
            }
        }
        #
        my ( @ldirs, @libs, @ldflags );
        for my $tok ( split_flags( $fields{libs} // '' ) ) {
            if ( $tok =~ /\A-L(.+)\z/ ) {
                push @ldirs, apply_sysroot( $1, $root );
            }
            elsif ( $tok =~ /\A-l(.+)\z/ ) {
                push @libs, $1;
            }
            else {
                push @ldflags, $tok;
            }
        }
        #
        my $prefix = defined $vars{prefix} ? apply_sysroot( expand_pc_vars( $vars{prefix}, \%vars ), $root ) : undef;
        #
        return {
            file         => $path,
            pc_dir       => $vars{pcfiledir},
            prefix       => $prefix,
            pc_name      => $fields{name},
            version      => $fields{version},
            include_dirs => \@inc,
            defines      => \@def,
            cflags       => \@cflags,
            lib_dirs     => \@ldirs,
            libs         => \@libs,
            ldflags      => \@ldflags,
            requires     => [ parse_pc_requires( $fields{requires} ) ]
        };
    }
    my sub capture_quiet (@cmd) {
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

    method effective_pkgconfig_dirs (%opts) {
        my $sep = path_sep_for($os);
        my @dirs;
        push @dirs, ( $opts{pkgconfig_dirs} // [] )->@*;
        push @dirs, $pkgconfig_dirs->@* if defined $pkgconfig_dirs;
        #
        if ( $opts{use_default_paths} // $use_default_paths ) {
            if ( defined $sysroot ) {
                if ( $os ne 'windows' ) {
                    push @dirs, File::Spec->catdir( $sysroot, 'usr', 'local', 'lib', 'pkgconfig' ),
                        File::Spec->catdir( $sysroot, 'usr', 'local', 'share', 'pkgconfig' ),
                        File::Spec->catdir( $sysroot, 'usr', 'lib',   'pkgconfig' ), File::Spec->catdir( $sysroot, 'usr', 'share', 'pkgconfig' ),
                        File::Spec->catdir( $sysroot, 'usr', 'lib64', 'pkgconfig' );
                    if ( $os eq 'linux' && ( my $ga = gnu_arch_for($arch) ) ) {
                        push @dirs, File::Spec->catdir( $sysroot, 'usr', 'lib', "$ga-linux-gnu", 'pkgconfig' ),
                            File::Spec->catdir( $sysroot, 'usr', 'lib', "$ga-linux-musl", 'pkgconfig' );
                    }
                }
            }
            elsif ( !$self->is_cross ) {
                push @dirs, split_env_paths( $ENV{PKG_CONFIG_PATH},   $sep );
                push @dirs, split_env_paths( $ENV{PKG_CONFIG_LIBDIR}, $sep );
                #
                if ( $os ne 'windows' ) {
                    my @std = (
                        '/usr/local/lib/pkgconfig', '/usr/local/share/pkgconfig', '/usr/lib/pkgconfig', '/usr/share/pkgconfig',
                        '/usr/lib64/pkgconfig'
                    );
                    if ( $os eq 'darwin' ) {
                        unshift @std, '/opt/homebrew/lib/pkgconfig', '/opt/homebrew/share/pkgconfig';
                    }
                    if ( defined $Config{archname} && $Config{archname} =~ /\A([a-z0-9_]+)-linux/i ) {
                        push @std, "/usr/lib/$1-linux-gnu/pkgconfig";
                    }
                    for my $lp ( split /\s+/, ( $Config{libpth} // '' ) ) {
                        push @std, File::Spec->catdir( $lp, 'pkgconfig' ) if -d $lp;
                    }
                    push @dirs, @std;
                }
            }
        }
        return dedup_dirs(@dirs);
    }

    method effective_path_dirs (%opts) {
        my $sep = path_sep_for($os);
        my @dirs;
        push @dirs, ( $opts{path_dirs} // [] )->@*;
        push @dirs, $path_dirs->@* if defined $path_dirs;
        if ( ( $opts{use_default_paths} // $use_default_paths ) && !$self->is_cross && !defined($sysroot) ) {
            push @dirs, split_env_paths( $ENV{PATH}, $sep );
        }
        return dedup_dirs(@dirs);
    }

    method effective_include_dirs (%opts) {
        my @dirs;
        push @dirs, ( $opts{include_dirs} // [] )->@*;
        push @dirs, $include_dirs->@* if defined $include_dirs;
        #
        if ( $opts{use_default_paths} // $use_default_paths ) {
            if ( defined $sysroot ) {
                if ( $os ne 'windows' ) {
                    push @dirs, File::Spec->catdir( $sysroot, 'usr', 'local', 'include' ), File::Spec->catdir( $sysroot, 'usr', 'include' );
                    if ( $os eq 'linux' && ( my $ga = gnu_arch_for($arch) ) ) {
                        push @dirs, File::Spec->catdir( $sysroot, 'usr', 'include', "$ga-linux-gnu" );
                    }
                }
            }
            elsif ( !$self->is_cross && $os ne 'windows' ) {
                push @dirs, '/usr/local/include', ( $Config{usrinc} // '/usr/include' );
            }
        }
        return dedup_dirs(@dirs);
    }

    method effective_lib_dirs (%opts) {
        my @dirs;
        push @dirs, ( $opts{lib_dirs} // [] )->@*;
        push @dirs, $lib_dirs->@* if defined $lib_dirs;
        #
        if ( $opts{use_default_paths} // $use_default_paths ) {
            if ( defined $sysroot ) {
                if ( $os ne 'windows' ) {
                    push @dirs, File::Spec->catdir( $sysroot, 'usr', 'local', 'lib' ), File::Spec->catdir( $sysroot, 'usr', 'lib' ),
                        File::Spec->catdir( $sysroot, 'usr', 'lib64' );
                    if ( $os eq 'linux' && ( my $ga = gnu_arch_for($arch) ) ) {
                        push @dirs, File::Spec->catdir( $sysroot, 'usr', 'lib', "$ga-linux-gnu" ),
                            File::Spec->catdir( $sysroot, 'usr', 'lib', "$ga-linux-musl" );
                    }
                }
            }
            elsif ( !$self->is_cross && $os ne 'windows' ) {
                push @dirs, split /\s+/, ( $Config{libpth} // '' );
                push @dirs, '/usr/local/lib', '/usr/lib', '/usr/lib64';
            }
        }
        return dedup_dirs(@dirs);
    }

    method probe_pkgconfig ( $target, %opts ) {
        my $spec         = to_spec($target);
        my $resolve_deps = $opts{resolve_deps} // true;
        my $visited      = $opts{_visited}     // {};
        my $pc_name      = $spec->name;
        #
        return undef if $visited->{$pc_name};
        local $visited->{$pc_name} = true;
        #
        my @dirs = $self->effective_pkgconfig_dirs(%opts);
        for my $dir (@dirs) {
            my $pc_file = File::Spec->catfile( $dir, "$pc_name.pc" );
            next unless -f $pc_file;
            #
            my $pc = parse_pc_file( $pc_file, $sysroot ) // next;
            next unless version_satisfies( $spec, $pc->{version} );
            #
            my @dep_receipts;
            if ( $resolve_deps && $pc->{requires}->@* ) {
                my $deps_ok = true;
                for my $req_spec ( $pc->{requires}->@* ) {
                    my $dep_r = $self->probe_pkgconfig( $req_spec, %opts, _visited => $visited );
                    if ( !$dep_r ) {
                        $deps_ok = false;
                        last;
                    }
                    push @dep_receipts, $dep_r;
                }
                next unless $deps_ok;
            }
            #
            my $kind    = ( $pc->{libs}->@* || $pc->{ldflags}->@* ) ? 'library' : 'header_only';
            my $receipt = Exotic::Receipt->new(
                name           => $pc_name,
                version        => $pc->{version},
                kind           => $kind,
                source         => 'system',
                provider       => 'pkgconfig',
                prefix         => $pc->{prefix},
                include_dirs   => $pc->{include_dirs},
                defines        => $pc->{defines},
                cflags         => $pc->{cflags},
                lib_dirs       => $pc->{lib_dirs},
                libs           => $pc->{libs},
                ldflags        => $pc->{ldflags},
                pkgconfig_dirs => [ $pc->{pc_dir} ],
                dependencies   => [ map { $_->name . ( defined $_->version ? '@' . $_->version : '' ) } @dep_receipts ]
            );
            #
            return @dep_receipts ? $receipt->combine(@dep_receipts) : $receipt;
        }
        #
        return undef;
    }

    method probe_binary ( $target, %opts ) {

        # Cannot execute foreign-OS binaries on the host to probe versions
        return undef if $os ne $HOST_OS;
        #
        my $spec         = to_spec($target);
        my $bin_name     = $spec->name;
        my $version_args = $opts{version_args}  // ['--version'];
        my $version_re   = $opts{version_regex} // qr/\b[vV]?(\d+\.\d+(?:\.\d+)?(?:-[A-Za-z0-9._-]+)?)\b/;
        #
        my @exts = ('');
        if ( $os eq 'windows' && $bin_name !~ /\.[A-Za-z0-9]+\z/ ) {
            my $pathext = $ENV{PATHEXT} // '.COM;.EXE;.BAT;.CMD';
            @exts = ( '', split /;/, $pathext );
        }
        #
        for my $dir ( $self->effective_path_dirs(%opts) ) {
            for my $ext (@exts) {
                my $candidate = File::Spec->catfile( $dir, "$bin_name$ext" );
                next unless -f $candidate && !-d $candidate;
                next unless -x $candidate || ( $os eq 'windows' && $ext ne '' );
                #
                my $detected_ver;
                if ( ref( $opts{version_extractor} ) eq 'CODE' ) {
                    $detected_ver = $opts{version_extractor}->($candidate);
                }
                elsif ( $spec->has_version || ( $opts{check_version} // true ) ) {
                    my ( $out, $rc ) = capture_quiet( $candidate, $version_args->@* );
                    if ( $rc == 0 && $out =~ $version_re ) {
                        $detected_ver = $1;
                    }
                }
                #
                next if $spec->has_version && !version_satisfies( $spec, $detected_ver );
                #
                my $prefix;
                my $parent   = dirname($dir);
                my $norm_dir = File::Spec->canonpath($dir);
                my $exp_bin  = File::Spec->catdir( $parent, 'bin' );
                $prefix = $parent if $os eq 'windows' ? ( lc($exp_bin) eq lc($norm_dir) ) : ( $exp_bin eq $norm_dir );
                #
                return Exotic::Receipt->new(
                    name     => $bin_name,
                    version  => $detected_ver,
                    kind     => $opts{kind} // 'binary',
                    source   => 'system',
                    provider => 'system',
                    prefix   => $prefix,
                    bin_dirs => [$norm_dir]
                );
            }
        }
        #
        return undef;
    }

    method probe_files ( $target, %opts ) {
        my $spec = to_spec($target);

        # Raw file probing cannot reliably verify version constraints without compiler support
        return undef if $spec->has_version;
        #
        my @req_headers = ( $opts{headers}   // [] )->@*;
        my @req_libs    = ( $opts{lib_names} // [] )->@*;
        return undef unless @req_headers || @req_libs;
        #
        my @found_inc;
        for my $h (@req_headers) {
            my $matched;
            for my $dir ( $self->effective_include_dirs(%opts) ) {
                if ( -f File::Spec->catfile( $dir, $h ) ) {
                    $matched = $dir;
                    last;
                }
            }
            return undef unless defined $matched;
            push @found_inc, $matched unless grep { $_ eq $matched } @found_inc;
        }
        #
        my ( @found_lib_dirs, @found_shared, @found_static );
        my @lib_prefixes = $os eq 'windows' ? ( '', 'lib' )    : ('lib');
        my @shared_exts  = $os eq 'windows' ? ('.dll')         : ( $os eq 'darwin' ? ('.dylib') : ('.so') );
        my @static_exts  = $os eq 'windows' ? ( '.lib', '.a' ) : ('.a');
        #
        for my $lib (@req_libs) {
            my ( $ldir, $s_path, $a_path );
        DIR: for my $dir ( $self->effective_lib_dirs(%opts) ) {
                for my $pfx (@lib_prefixes) {
                    for my $ext (@shared_exts) {
                        my $p = File::Spec->catfile( $dir, "$pfx$lib$ext" );
                        if ( -f $p ) {
                            $ldir   = $dir;
                            $s_path = $p;
                            last DIR;
                        }
                    }
                    for my $ext (@static_exts) {
                        my $p = File::Spec->catfile( $dir, "$pfx$lib$ext" );
                        if ( -f $p ) {
                            $ldir   = $dir;
                            $a_path = $p;
                            last DIR;
                        }
                    }
                }
            }
            return undef unless defined $ldir;
            push @found_lib_dirs, $ldir unless grep { $_ eq $ldir } @found_lib_dirs;
            push @found_shared,   $s_path if defined $s_path;
            push @found_static,   $a_path if defined $a_path;
        }
        #
        my $kind = @req_libs ? 'library' : 'header_only';
        return Exotic::Receipt->new(
            name         => $spec->name,
            kind         => $kind,
            source       => 'system',
            provider     => 'system',
            include_dirs => \@found_inc,
            lib_dirs     => \@found_lib_dirs,
            libs         => \@req_libs,
            shared_libs  => \@found_shared,
            static_libs  => \@found_static
        );
    }

    method probe ( $target, %opts ) {
        my $spec = to_spec($target);
        my $prov = $spec->provider;
        my $kind = $opts{kind} // 'auto';
        #
        return $self->probe_pkgconfig( $spec, %opts ) if defined $prov && $prov eq 'pkgconfig';
        return $self->probe_binary( $spec, %opts ) if $kind eq 'binary' || $kind eq 'toolchain';
        return $self->probe_pkgconfig( $spec, %opts ) // $self->probe_files( $spec, %opts ) if $kind eq 'library' || $kind eq 'header_only';
        return $self->probe_pkgconfig( $spec, %opts ) // $self->probe_binary( $spec, %opts ) // $self->probe_files( $spec, %opts );
    }
}
1;
