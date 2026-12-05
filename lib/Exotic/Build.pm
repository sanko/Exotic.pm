use v5.40;
use experimental qw[class builtin];

class Exotic::Build::Context {
    use Config     qw(%Config);
    use File::Spec ();
    #
    field $recipe       : param : reader;
    field $resolution   : param : reader;
    field $src_dir      : param : reader;
    field $build_dir    : param : reader;
    field $stage_dir    : param : reader;
    field $prefix       : param : reader;
    field $deps         : param = [];
    field $tools        : param = [];
    field $env          : param = {};
    field $jobs         : param : reader = 4;
    field $cmd_runner   : param = undef;
    field $receipt_meta : param = {};
    #
    method abi ()      { $resolution->abi }
    method host_abi () { $resolution->host_abi }
    method version ()  { $resolution->version }
    method source ()   { $resolution->source }
    method driver ()   { $resolution->driver }
    method options ()  { $resolution->options }
    method option ($k) { $resolution->options->{$k} }
    #
    method os ()      { $self->abi->{os} }
    method arch ()    { $self->abi->{arch} }
    method crt ()     { $self->abi->{crt} }
    method linkage () { $self->abi->{linkage} }
    #
    method is_linux ()   { $self->os eq 'linux' }
    method is_windows () { $self->os eq 'windows' }
    method is_darwin ()  { $self->os eq 'darwin' }
    #
    method is_cross () {
        return true if $self->os ne $self->host_abi->{os};
        return true if $self->arch ne $self->host_abi->{arch};
        return true if defined( $self->crt ) && defined( $self->host_abi->{crt} ) && $self->crt ne $self->host_abi->{crt};
        return false;
    }
    method deps ()  { $deps->@* }
    method tools () { $tools->@* }
    method env ()   { +{ $env->%* } }
    method meta ()  { +{ $receipt_meta->%* } }

    method set_meta (%fields) {
        for my ( $k, $v )(%fields) {
            $receipt_meta->{$k} = $v;
        }
        return $self;
    }

    method combined_deps () {
        return undef unless $deps->@*;
        my ( $first, @rest ) = $deps->@*;
        return @rest ? $first->combine(@rest) : $first;
    }

    method find_tool ($bin) {
        my $host_os = $self->host_abi->{os};
        my $sep     = $host_os eq 'windows' ? ';' : ':';
        my @exts    = ('');
        if ( $host_os eq 'windows' && $bin !~ /\.[A-Za-z0-9]+\z/ ) {
            my $pathext = $env->{PATHEXT} // $ENV{PATHEXT} // '.COM;.EXE;.BAT;.CMD';
            @exts = ( '', split /;/, $pathext );
        }
        for my $dir ( split /\Q$sep\E/, ( $env->{PATH} // '' ) ) {
            next unless defined $dir && $dir ne '';
            for my $ext (@exts) {
                my $p = File::Spec->catfile( $dir, "$bin$ext" );
                return $p if -f $p && !-d $p && ( -x $p || ( $host_os eq 'windows' && $ext ne '' ) );
            }
        }
        return undef;
    }

    method run (@cmd) {
        die "Command must be non-empty\n" unless @cmd;
        if ( ref($cmd_runner) eq 'CODE' ) {
            return $cmd_runner->( \@cmd, $self );
        }
        local %ENV = $env->%*;
        my $rc = system(@cmd);
        die "Command failed (exit " . ( $rc >> 8 ) . "): @cmd\n" unless $rc == 0;
        return true;
    }

    method run_in ( $dir, @cmd ) {
        die "Command must be non-empty\n" unless @cmd;
        if ( ref($cmd_runner) eq 'CODE' ) {
            return $cmd_runner->( \@cmd, $self, dir => $dir );
        }
        local %ENV = $env->%*;
        require Cwd;
        my $orig = Cwd::getcwd();
        chdir $dir or die "Cannot chdir to '$dir': $!\n";
        my $rc = system(@cmd);
        chdir $orig;
        die "Command failed in '$dir' (exit " . ( $rc >> 8 ) . "): @cmd\n" unless $rc == 0;
        return true;
    }
}

class Exotic::Build {
    use Config          qw[%Config];
    use File::Basename  qw[basename dirname];
    use File::Copy      qw[copy];
    use File::Path      qw[make_path remove_tree];
    use Digest::SHA qw[sha256_hex];
    use File::Spec      ();
    use Exotic::Fetch   ();
    use Exotic::Receipt ();
    use Exotic::Store   ();
    use Exotic::Patch ();

    #
    field $store : param : reader = undef;
    field $fetch : param : reader = undef;
    field $jobs  : param : reader = undef;
    field $cmd_runner : param = undef;
    #
    ADJUST {
        $store //= Exotic::Store->new;
        $fetch //= Exotic::Fetch->new;
        $jobs  //= ( $ENV{EXOTIC_JOBS} && $ENV{EXOTIC_JOBS} =~ /\A\d+\z/ ? int( $ENV{EXOTIC_JOBS} ) : 4 );
    }
    #
    my sub gnu_triple_for ($abi) {
        my %arch_map = ( x86_64 => 'x86_64', arm64 => 'aarch64', x86 => 'i686', arm => 'arm' );
        my $arch     = $arch_map{ $abi->{arch} } // $abi->{arch};
        my $os       = $abi->{os};
        my $crt      = $abi->{crt} // 'gnu';
        #
        if ( $os eq 'linux' ) {
            return "$arch-linux-$crt";
        }
        elsif ( $os eq 'windows' ) {
            return $crt eq 'msvc' ? "$arch-pc-windows-msvc" : "$arch-w64-mingw32";
        }
        elsif ( $os eq 'darwin' ) {
            return "$arch-apple-darwin";
        }
        return "$arch-unknown-$os";
    }
    my sub rust_triple_for ($abi) {
        my %arch_map = ( x86_64 => 'x86_64', arm64 => 'aarch64', x86 => 'i686', arm => 'arm' );
        my $arch     = $arch_map{ $abi->{arch} } // $abi->{arch};
        my $os       = $abi->{os};
        my $crt      = $abi->{crt} // 'gnu';
        #
        if ( $os eq 'linux' ) {
            return "$arch-unknown-linux-$crt";
        }
        elsif ( $os eq 'windows' ) {
            return $crt eq 'msvc' ? "$arch-pc-windows-msvc" : "$arch-pc-windows-gnu";
        }
        elsif ( $os eq 'darwin' ) {
            return "$arch-apple-darwin";
        }
        return "$arch-unknown-$os";
    }
    my sub zig_target_for ($abi) {
        my %arch_map = ( x86_64 => 'x86_64', arm64 => 'aarch64', x86 => 'i686', arm => 'arm' );
        my $arch     = $arch_map{ $abi->{arch} } // $abi->{arch};
        my $os       = $abi->{os};
        my $crt      = $abi->{crt} // 'gnu';
        #
        if ( $os eq 'linux' ) {
            return "$arch-linux-$crt";
        }
        elsif ( $os eq 'windows' ) {
            return $crt eq 'msvc' ? "$arch-windows-msvc" : "$arch-windows-gnu";
        }
        elsif ( $os eq 'darwin' ) {
            return "$arch-macos";
        }
        return "$arch-$os";
    }
    my sub copy_tree ( $src, $dst ) {
        die "Source directory '$src' does not exist\n" unless defined $src && -d $src;
        my @stack = ( [ $src, $dst ] );
        #
        while ( my $pair = shift @stack ) {
            my ( $sdir, $ddir ) = $pair->@*;
            make_path($ddir) unless -d $ddir;
            opendir my $dh, $sdir or die "Cannot read directory '$sdir': $!\n";
            my @entries = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
            closedir $dh;
            #
            for my $e (@entries) {
                my $sp = File::Spec->catfile( $sdir, $e );
                my $dp = File::Spec->catfile( $ddir, $e );
                if ( -l $sp && $^O ne 'MSWin32' ) {
                    my $target = readlink $sp;
                    unlink $dp if -l $dp || -e $dp;
                    symlink $target, $dp or die "Symlink '$dp' failed: $!\n";
                }
                elsif ( -d $sp ) {
                    push @stack, [ $sp, $dp ];
                }
                elsif ( -f $sp ) {
                    copy( $sp, $dp ) or die "Copy '$sp' -> '$dp' failed: $!\n";
                    if ( $^O ne 'MSWin32' ) {
                        my $mode = ( stat($sp) )[2];
                        chmod( $mode & 0777, $dp ) if defined $mode;
                    }
                }
            }
        }
    }
    my sub list_files_in_dir ($dir) {
        return () unless defined $dir && -d $dir;
        opendir my $dh, $dir or return ();
        my @files = sort grep { $_ ne '.' && $_ ne '..' && -f File::Spec->catfile( $dir, $_ ) } readdir $dh;
        closedir $dh;
        return @files;
    }
    my sub unnest_destdir ( $stage_dir, $final_prefix ) {
        return unless defined $stage_dir && -d $stage_dir;
        return
            if -d File::Spec->catdir( $stage_dir, 'bin' ) ||
            -d File::Spec->catdir( $stage_dir, 'include' ) ||
            -d File::Spec->catdir( $stage_dir, 'lib' )     ||
            -d File::Spec->catdir( $stage_dir, 'lib64' );
        #
        my $rel = $final_prefix;
        $rel =~ s{\A[A-Za-z]:}{} if $^O eq 'MSWin32';
        $rel =~ s{\A[\\/]+}{};
        #
        my $nested = File::Spec->catdir( $stage_dir, $rel );
        if ( -d $nested ) {
            opendir my $dh, $nested or return;
            my @items = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
            closedir $dh;
            for my $item (@items) {
                my $src = File::Spec->catfile( $nested,    $item );
                my $dst = File::Spec->catfile( $stage_dir, $item );
                if ( !-e $dst ) {
                    rename( $src, $dst ) or copy_tree( $src, $dst );
                }
            }
            my @parts = split m{[\\/]}, $rel;
            remove_tree( File::Spec->catdir( $stage_dir, $parts[0] ) ) if @parts && $parts[0] ne '';
        }
    }
    my sub adopt_prefix_into_stage ( $final_prefix, $stage_dir ) {
        return unless defined($final_prefix) && -d $final_prefix;
        copy_tree( $final_prefix, $stage_dir );
        remove_tree($final_prefix);
    }
    my sub build_env_map ( $base_env, $tool_receipts, $dep_receipts, $host_os, $stage_dir, $final_prefix, $src_dir ) {
        my %env = $base_env->%*;
        my $sep = $host_os eq 'windows' ? ';' : $Config{path_sep};
        #
        if ( $tool_receipts->@* ) {
            my ( $t0, @trest ) = $tool_receipts->@*;
            my $t_merged = @trest ? $t0->combine(@trest) : $t0;
            my $tmp      = $t_merged->build_env( \%env, os => $host_os, path_sep => $sep );
            %env = $tmp->%*;
        }
        #
        if ( $dep_receipts->@* ) {
            my ( $d0, @drest ) = $dep_receipts->@*;
            my $d_merged = @drest ? $d0->combine(@drest) : $d0;
            my @pc_dirs  = $d_merged->pkgconfig_dirs;
            my @cm_dirs  = ( $d_merged->cmake_prefix_dirs, grep {defined} map { $_->prefix } $dep_receipts->@* );
            #
            my sub prepend ( $var, @items ) {
                return unless @items;
                my %seen;
                my @cur  = defined( $env{$var} ) && $env{$var} ne '' ? split( /\Q$sep\E/, $env{$var} ) : ();
                my @uniq = grep { defined($_) && $_ ne '' && !$seen{$_}++ } ( @items, @cur );
                $env{$var} = join( $sep, @uniq );
            }
            prepend( 'PKG_CONFIG_PATH',   @pc_dirs );
            prepend( 'CMAKE_PREFIX_PATH', @cm_dirs );
        }
        #
        $env{EXOTIC_STAGE}  = $stage_dir;
        $env{EXOTIC_PREFIX} = $final_prefix;
        $env{EXOTIC_SRC}    = $src_dir;
        return \%env;
    }
    my sub run_hook_step ( $recipe, $step, $bctx ) {
        for my $cb ( $recipe->hooks($step) ) {
            $cb->($bctx);
        }
    }
    my sub scan_staged_artifacts ( $stage_dir, $final_prefix, $target_os, $linkage, $kind, $meta ) {
        my ( @bin_dirs, @inc_dirs, @lib_dirs, @pc_dirs, @cmake_dirs );
        my ( @shared_libs, @static_libs, @import_libs, @archive_names );
        #
        if ( -d File::Spec->catdir( $stage_dir, 'bin' ) ) {
            push @bin_dirs, File::Spec->catdir( $final_prefix, 'bin' );
        }
        if ( -d File::Spec->catdir( $stage_dir, 'include' ) ) {
            push @inc_dirs, File::Spec->catdir( $final_prefix, 'include' );
        }
        #
        for my $sub (qw(lib lib64)) {
            my $slib = File::Spec->catdir( $stage_dir, $sub );
            next unless -d $slib;
            my $flib = File::Spec->catdir( $final_prefix, $sub );
            push @lib_dirs, $flib;
            #
            for my $f ( list_files_in_dir($slib) ) {
                my $fpath = File::Spec->catfile( $flib, $f );
                if ( $target_os eq 'windows' ) {
                    if ( $f =~ /\.dll\z/i ) {
                        push @shared_libs, $fpath;
                    }
                    elsif ( $f =~ /\A(?:lib)?(.+?)\.dll\.a\z/i ) {
                        push @import_libs, $1 unless grep { $_ eq $1 } @import_libs;
                    }
                    elsif ( $f =~ /\A(?:lib)?(.+?)\.(?:lib|a)\z/i ) {
                        push @static_libs,   $fpath;
                        push @archive_names, $1 unless grep { $_ eq $1 } @archive_names;
                    }
                }
                elsif ( $target_os eq 'darwin' ) {
                    if ( $f =~ /\Alib(.+?)(?:\.\d+)*\.dylib\z/ ) {
                        push @shared_libs,   $fpath;
                        push @archive_names, $1 unless grep { $_ eq $1 } @archive_names;
                    }
                    elsif ( $f =~ /\Alib(.+)\.a\z/ ) {
                        push @static_libs,   $fpath;
                        push @archive_names, $1 unless grep { $_ eq $1 } @archive_names;
                    }
                }
                else {
                    if ( $f =~ /\Alib(.+?)\.so(?:\..*)?\z/ ) {
                        push @shared_libs,   $fpath;
                        push @archive_names, $1 unless grep { $_ eq $1 } @archive_names;
                    }
                    elsif ( $f =~ /\Alib(.+)\.a\z/ ) {
                        push @static_libs,   $fpath;
                        push @archive_names, $1 unless grep { $_ eq $1 } @archive_names;
                    }
                }
            }
            #
            my $pc = File::Spec->catdir( $slib, 'pkgconfig' );
            push @pc_dirs, File::Spec->catdir( $flib, 'pkgconfig' ) if -d $pc;
            #
            my $cm = File::Spec->catdir( $slib, 'cmake' );
            push @cmake_dirs, $final_prefix if -d $cm;
        }
        #
        if ( $target_os eq 'windows' ) {
            my $sbin = File::Spec->catdir( $stage_dir,    'bin' );
            my $fbin = File::Spec->catdir( $final_prefix, 'bin' );
            for my $f ( list_files_in_dir($sbin) ) {
                if ( $f =~ /\.dll\z/i ) {
                    push @shared_libs, File::Spec->catfile( $fbin, $f );
                }
            }
        }
        #
        my $share_pc = File::Spec->catdir( $stage_dir, 'share', 'pkgconfig' );
        push @pc_dirs, File::Spec->catdir( $final_prefix, 'share', 'pkgconfig' ) if -d $share_pc;
        #
        my @inferred_libs;
        if ( $target_os eq 'windows' ) {
            if ( $linkage eq 'shared' && @import_libs ) {
                @inferred_libs = @import_libs;
            }
            else {
                my %seen;
                @inferred_libs = grep { !$seen{$_}++ } ( @import_libs, @archive_names );
            }
        }
        else {
            @inferred_libs = @archive_names;
        }
        #
        my $libs = $meta->{libs} // ( $kind eq 'library' ? \@inferred_libs : [] );
        #
        return {
            bin_dirs          => $meta->{bin_dirs}          // \@bin_dirs,
            include_dirs      => $meta->{include_dirs}      // \@inc_dirs,
            lib_dirs          => $meta->{lib_dirs}          // \@lib_dirs,
            pkgconfig_dirs    => $meta->{pkgconfig_dirs}    // \@pc_dirs,
            cmake_prefix_dirs => $meta->{cmake_prefix_dirs} // \@cmake_dirs,
            cflags            => $meta->{cflags}            // [],
            defines           => $meta->{defines}           // [],
            ldflags           => $meta->{ldflags}           // [],
            libs              => $libs,
            shared_libs       => $meta->{shared_libs} // \@shared_libs,
                        static_libs       => $meta->{static_libs} // \@static_libs,
                        ( defined($meta->{commit}) ? ( commit => $meta->{commit} ) : () ),
                        ( $meta->{env}             ? ( env    => $meta->{env} )    : () ),
        };
    }

    method _driver_archive ($bctx) {
        my $src  = $bctx->source // {};
        my $root = defined $src->{subdir} ? File::Spec->catdir( $bctx->src_dir, $src->{subdir} ) : $bctx->src_dir;
        copy_tree( $root, $bctx->stage_dir );
    }

    method _driver_header_only ($bctx) {
        my $src  = $bctx->source // {};
        my $root = defined $src->{subdir} ? File::Spec->catdir( $bctx->src_dir, $src->{subdir} ) : $bctx->src_dir;
        #
        my $inc_src = defined $src->{include_subdir} ? File::Spec->catdir( $root, $src->{include_subdir} ) :
            ( -d File::Spec->catdir( $root, 'include' ) ? File::Spec->catdir( $root, 'include' ) : $root );
        #
        copy_tree( $inc_src, File::Spec->catdir( $bctx->stage_dir, 'include' ) );
    }

    method _driver_cmake ($bctx) {
        my $src     = $bctx->source // {};
        my $src_dir = defined $src->{subdir} ? File::Spec->catdir( $bctx->src_dir, $src->{subdir} ) : $bctx->src_dir;
        #
        my $cmake = $bctx->find_tool('cmake') // ( $bctx->is_cross || defined($cmd_runner) ? 'cmake' : undef )
            // die "cmake build driver requires 'cmake' tool\n";
        #
        my $shared = ( $bctx->linkage eq 'shared' ) ? 'ON' : 'OFF';
        my $btype  = $bctx->option('build_type') // 'Release';
        #
        my @cfg = (
            $cmake, '-S', $src_dir, '-B', $bctx->build_dir, '-DCMAKE_INSTALL_PREFIX=' . $bctx->prefix,
            "-DCMAKE_BUILD_TYPE=$btype", "-DBUILD_SHARED_LIBS=$shared"
        );
        #
        if ( my $prefix_path = $bctx->env->{CMAKE_PREFIX_PATH} ) {
            push @cfg, "-DCMAKE_PREFIX_PATH=$prefix_path";
        }
        #
        if ( $bctx->is_cross ) {
            my %sys_map  = ( linux => 'Linux', windows => 'Windows', darwin => 'Darwin' );
            my $sys_name = $sys_map{ $bctx->os } // ucfirst( $bctx->os );
            push @cfg, "-DCMAKE_SYSTEM_NAME=$sys_name";
            push @cfg, '-DCMAKE_SYSTEM_PROCESSOR=' . $bctx->arch;
            if ( my $sysroot = $bctx->option('sysroot') ) {
                push @cfg, "-DCMAKE_SYSROOT=$sysroot";
            }
            if ( my $tc = $bctx->option('toolchain_file') ) {
                push @cfg, "-DCMAKE_TOOLCHAIN_FILE=$tc";
            }
        }
        #
        if ( ref( $src->{cmake_args} ) eq 'ARRAY' ) {
            push @cfg, $src->{cmake_args}->@*;
        }
        #
        my $gen = $src->{cmake_generator} // $bctx->option('cmake_generator');
        if ( !defined $gen && !$bctx->is_cross ) {
            if ( defined $bctx->find_tool('ninja') ) {
                $gen = 'Ninja';
            }
            elsif ( $bctx->is_windows && $bctx->crt eq 'mingw' ) {
                $gen = 'MinGW Makefiles';
            }
        }
        if ( defined $gen ) {
            push @cfg, '-G', $gen;
            if ( $gen eq 'MinGW Makefiles' ) {
                push @cfg, '-DCMAKE_SH=CMAKE_SH-NOTFOUND';
                if ( !defined $bctx->find_tool('mingw32-make') ) {
                    if ( my $gm = $bctx->find_tool('gmake') // $bctx->find_tool('make') ) {
                        push @cfg, "-DCMAKE_MAKE_PROGRAM=$gm";
                    }
                }
            }
        }
        #
        $bctx->run(@cfg);
        $bctx->run( $cmake, '--build',   $bctx->build_dir, '--config', $btype, '--parallel', $bctx->jobs );
        $bctx->run( $cmake, '--install', $bctx->build_dir, '--config', $btype, '--prefix',   $bctx->stage_dir );
        adopt_prefix_into_stage( $bctx->prefix, $bctx->stage_dir ) if !defined($cmd_runner) && -d $bctx->prefix;
    }

    method _driver_autotools ($bctx) {
        my $src     = $bctx->source // {};
        my $src_dir = defined $src->{subdir} ? File::Spec->catdir( $bctx->src_dir, $src->{subdir} ) : $bctx->src_dir;
        #
        my $cfg_script = File::Spec->catfile( $src_dir, 'configure' );
        die "autotools driver: missing 'configure' script in '$src_dir'\n" unless -f $cfg_script || defined($cmd_runner);
        #
        my $sh = $bctx->find_tool('sh') // ( $bctx->is_windows ? 'sh' : '/bin/sh' );
        #
        my $shared_flag = ( $bctx->linkage eq 'shared' ) ? '--enable-shared'  : '--disable-shared';
        my $static_flag = ( $bctx->linkage eq 'shared' ) ? '--disable-static' : '--enable-static';
        #
        my @cfg = ( $sh, $cfg_script, '--prefix=' . $bctx->prefix, $shared_flag, $static_flag );
        #
        if ( $bctx->is_cross ) {
            push @cfg, '--host=' . gnu_triple_for( $bctx->abi );
            if ( my $sysroot = $bctx->option('sysroot') ) {
                push @cfg, "--with-sysroot=$sysroot";
            }
        }
        #
        if ( ref( $src->{configure_args} ) eq 'ARRAY' ) {
            push @cfg, $src->{configure_args}->@*;
        }
        elsif ( ref( $src->{autotools_args} ) eq 'ARRAY' ) {
            push @cfg, $src->{autotools_args}->@*;
        }
        #
        my $make = $bctx->find_tool('make') // $bctx->find_tool('gmake') // ( $bctx->is_windows ? 'mingw32-make' : 'make' );
        #
        my $in_source = $src->{in_source} // false;
        my $run_dir   = $in_source ? $src_dir : $bctx->build_dir;
        make_path($run_dir) unless -d $run_dir;
        #
        $bctx->run_in( $run_dir, @cfg );
        $bctx->run_in( $run_dir, $make, '-j' . $bctx->jobs );
        $bctx->run_in( $run_dir, $make, 'install', 'DESTDIR=' . $bctx->stage_dir );
        #
        unnest_destdir( $bctx->stage_dir, $bctx->prefix );
    }

    method _driver_make ($bctx) {
        my $src     = $bctx->source // {};
        my $src_dir = defined $src->{subdir} ? File::Spec->catdir( $bctx->src_dir, $src->{subdir} ) : $bctx->src_dir;
        #
        my $make;
        if ( $bctx->is_windows && $bctx->crt eq 'msvc' ) {
            $make = $bctx->find_tool('nmake') // 'nmake';
        }
        else {
            $make = $bctx->find_tool('make') // $bctx->find_tool('gmake') // ( $bctx->is_windows ? 'mingw32-make' : 'make' );
        }
        #
        my @make_args = ( ref( $src->{make_args} ) eq 'ARRAY' ) ? $src->{make_args}->@* : ();
        my @bld_cmd   = ($make);
        push @bld_cmd, ( '-j', $bctx->jobs ) unless $make =~ /nmake/i;
        push @bld_cmd, @make_args;
        #
        $bctx->run_in( $src_dir, @bld_cmd );
        #
        if ( !$src->{no_install} ) {
            my @inst_args = ( ref( $src->{install_args} ) eq 'ARRAY' ) ? $src->{install_args}->@* :
                ( 'PREFIX=' . $bctx->prefix, 'prefix=' . $bctx->prefix, 'DESTDIR=' . $bctx->stage_dir );
            $bctx->run_in( $src_dir, $make, 'install', @inst_args );
            unnest_destdir( $bctx->stage_dir, $bctx->prefix );
        }
    }

    method _driver_meson ($bctx) {
        my $src     = $bctx->source // {};
        my $src_dir = defined $src->{subdir} ? File::Spec->catdir( $bctx->src_dir, $src->{subdir} ) : $bctx->src_dir;
        #
        my $meson = $bctx->find_tool('meson') // ( $bctx->is_cross || defined($cmd_runner) ? 'meson' : undef )
            // die "meson build driver requires 'meson' tool\n";
        #
        my $lib_type = ( $bctx->linkage eq 'shared' ) ? 'shared' : 'static';
        my $btype    = $bctx->option('build_type') // 'release';
        #
        my @cfg = (
            $meson, 'setup', $bctx->build_dir, $src_dir, '--prefix=' . $bctx->prefix,
            '--libdir=lib', "--default-library=$lib_type", "--buildtype=$btype"
        );
        #
        if ( $bctx->is_cross ) {
            my $cross_file = $src->{cross_file} // $bctx->option('cross_file');
            if ( !defined $cross_file ) {
                $cross_file = File::Spec->catfile( $bctx->build_dir, 'exotic-cross.ini' );
                make_path( $bctx->build_dir ) unless -d $bctx->build_dir;
                open my $cfh, '>:raw', $cross_file or die "Cannot write cross file '$cross_file': $!\n";
                my $abi     = $bctx->abi;
                my %sys_map = ( linux => 'linux', windows => 'windows', darwin => 'darwin' );
                my $sys     = $sys_map{ $abi->{os} } // $abi->{os};
                my %cpu_map = ( x86_64 => 'x86_64', arm64 => 'aarch64', x86 => 'x86', arm => 'arm' );
                my $cpu     = $cpu_map{ $abi->{arch} } // $abi->{arch};
                print {$cfh} <<"INI";
[host_machine]
system = '$sys'
cpu_family = '$cpu'
cpu = '$cpu'
endian = 'little'
INI
                close $cfh;
            }
            push @cfg, "--cross-file=$cross_file";
        }
        #
        if ( ref( $src->{meson_args} ) eq 'ARRAY' ) {
            push @cfg, $src->{meson_args}->@*;
        }
        #
        $bctx->run(@cfg);
        $bctx->run( $meson, 'compile', '-C', $bctx->build_dir, '-j',        $bctx->jobs );
        $bctx->run( $meson, 'install', '-C', $bctx->build_dir, '--destdir', $bctx->stage_dir );
        #
        unnest_destdir( $bctx->stage_dir, $bctx->prefix );
    }

    method _driver_zig ($bctx) {
        my $src     = $bctx->source // {};
        my $src_dir = defined $src->{subdir} ? File::Spec->catdir( $bctx->src_dir, $src->{subdir} ) : $bctx->src_dir;
        #
        my $zig = $bctx->find_tool('zig') // ( $bctx->is_cross || defined($cmd_runner) ? 'zig' : undef )
            // die "zig build driver requires 'zig' tool\n";
        my $opt_mode = $bctx->option('optimize') // 'ReleaseFast';
        my @cmd      = ( $zig, 'build', '--prefix', $bctx->stage_dir, "-Doptimize=$opt_mode" );
        #
        if ( $bctx->is_cross ) {
            push @cmd, '-Dtarget=' . zig_target_for( $bctx->abi );
        }
        if ( ref( $src->{zig_args} ) eq 'ARRAY' ) {
            push @cmd, $src->{zig_args}->@*;
        }
        $bctx->run_in( $src_dir, @cmd );
    }

    method _driver_cargo ($bctx) {
        my $src     = $bctx->source // {};
        my $src_dir = defined $src->{subdir} ? File::Spec->catdir( $bctx->src_dir, $src->{subdir} ) : $bctx->src_dir;
        my $cargo   = $bctx->find_tool('cargo') // ( $bctx->is_cross || defined($cmd_runner) ? 'cargo' : undef )
            // die "cargo build driver requires 'cargo' tool\n";
        my @args = ( ref( $src->{cargo_args} ) eq 'ARRAY' ) ? $src->{cargo_args}->@* : ();
        if ( $bctx->recipe->kind eq 'binary' ) {
            my @cmd = ( $cargo, 'install', '--path', $src_dir, '--root', $bctx->stage_dir );
            push @cmd, '--target', rust_triple_for( $bctx->abi ) if $bctx->is_cross;
            push @cmd, '--locked' if -f File::Spec->catfile( $src_dir, 'Cargo.lock' );
            push @cmd, @args;
            $bctx->run(@cmd);
        }
        else {
            my $use_c = $src->{cargo_c} // false;
            if ($use_c) {
                my @cmd = ( $cargo, 'cinstall', '--destdir=' . $bctx->stage_dir, '--prefix=' . $bctx->prefix );
                push @cmd, '--target', rust_triple_for( $bctx->abi ) if $bctx->is_cross;
                push @cmd, @args;
                $bctx->run_in( $src_dir, @cmd );
                unnest_destdir( $bctx->stage_dir, $bctx->prefix );
            }
            else {
                my @cmd = ( $cargo, 'build', '--release' );
                push @cmd, '--target', rust_triple_for( $bctx->abi ) if $bctx->is_cross;
                push @cmd, @args;
                $bctx->run_in( $src_dir, @cmd );
                my $target_dir = $bctx->is_cross ? File::Spec->catdir( $src_dir, 'target', rust_triple_for( $bctx->abi ), 'release' ) :
                    File::Spec->catdir( $src_dir, 'target', 'release' );
                my $dest_lib = File::Spec->catdir( $bctx->stage_dir, 'lib' );
                make_path($dest_lib);
                for my $f ( list_files_in_dir($target_dir) ) {
                    if ( $f =~ /\.(?:so(?:\..*)?|dylib|dll|a|lib)\z/i ) {
                        copy( File::Spec->catfile( $target_dir, $f ), File::Spec->catfile( $dest_lib, $f ) );
                    }
                }
                my $inc_dir = File::Spec->catdir( $src_dir, 'include' );
                if ( -d $inc_dir ) {
                    copy_tree( $inc_dir, File::Spec->catdir( $bctx->stage_dir, 'include' ) );
                }
            }
        }
    }

    method build ( $resolution, %opts ) {
        die "build() expects an Exotic::Recipe::Resolution\n" unless $resolution isa Exotic::Recipe::Resolution;
        my $recipe        = $resolution->recipe;
        my $dep_receipts  = $opts{dep_receipts}  // [];
        my $tool_receipts = $opts{tool_receipts} // [];
        my $skip_test     = $opts{skip_test}     // false;
        my $force         = $opts{force}         // false;
        my $base_env      = $opts{base_env}      // \%ENV;

        my $effective_rhash = $recipe->recipe_hash // '';
             if (my @plist = $resolution->patches) {
                 $effective_rhash = sha256_hex(
                     join(':', $effective_rhash, map { $_->{sha256} // '' } @plist)
                 );
             }

        return $store->install(
            name         => $recipe->name,
            version      => $resolution->version,
            kind         => $recipe->kind,
            provider     => ( $opts{provider} // 'recipe' ),
            recipe_hash  => $effective_rhash,
            abi          => $resolution->abi,
            options      => $resolution->options,
            dependencies => $dep_receipts,
            force        => $force,
            pin          => ( $opts{pin} // false ),
            builder      => sub ( $stage_dir, $final_prefix ) {
                my $work_tmp = File::Spec->catdir( $store->work_root, "src-$$-" . int( rand(1_000_000) ) );
                my $src_dir  = File::Spec->catdir( $work_tmp,         'src' );
                my $bld_dir  = File::Spec->catdir( $work_tmp,         'build' );
                make_path( $src_dir, $bld_dir );
                try {
                    my $source = $resolution->source // {};
                    my $commit_sha;
                    if ( defined $source->{url} && !$fetch->is_git_url( $source->{url} ) && ( $source->{format} // '' ) ne 'git' ) {
                        $fetch->fetch_and_extract(
                            $source->{url}, $src_dir,
                            sha256           => $source->{sha256},
                            filename         => $source->{filename},
                            strip_components => $source->{strip_components} // 0,
                            format           => $source->{format}
                        );
                    }
                    elsif ( defined( $source->{url} ) || defined( $source->{git_url} ) || defined( $source->{git} ) ) {
                        my $git_url = $source->{git_url} // $source->{git}    // $source->{url};
                        my $git_ref = $source->{ref}     // $source->{commit} // $source->{tag} // $source->{branch};
                        $commit_sha = $fetch->checkout_git(
                            $git_url, $src_dir,
                            ref        => $git_ref,
                            submodules => $source->{submodules} // true,
                            depth      => $source->{depth}      // 1
                        );
                    }
#

                    if (my @plist = $resolution->patches) {
                                         my $patch_dir = defined $source->{subdir}
                                             ? File::Spec->catdir($src_dir, $source->{subdir})
                                             : $src_dir;

                                         for my $p (@plist) {
                                             my $strip = $p->{strip} // 1;
                                             if (defined $p->{content}) {
                                                 Exotic::Patch->apply_text($p->{content}, $patch_dir, strip => $strip);
                                             }
                                             elsif (defined $p->{path}) {
                                                 Exotic::Patch->apply_file($p->{path}, $patch_dir, strip => $strip);
                                             }
                                             elsif (defined $p->{url}) {
                                                 my $pf = $fetch->fetch($p->{url}, sha256 => $p->{sha256});
                                                 Exotic::Patch->apply_file($pf, $patch_dir, strip => $strip);
                                             }
                                         }
                                     }

#
                    my $env_map
                        = build_env_map( $base_env, $tool_receipts, $dep_receipts, $resolution->host_abi->{os}, $stage_dir, $final_prefix, $src_dir );
                    my $bctx = Exotic::Build::Context->new(
                        recipe     => $recipe,
                        resolution => $resolution,
                        src_dir    => $src_dir,
                        build_dir  => $bld_dir,
                        stage_dir  => $stage_dir,
                        prefix     => $final_prefix,
                        deps       => $dep_receipts,
                        tools      => $tool_receipts,
                        env        => $env_map,
                        jobs       => $opts{jobs} // $jobs,
                        cmd_runner => $cmd_runner
                    );
                    $bctx->set_meta( commit => $commit_sha ) if defined $commit_sha;
                    run_hook_step( $recipe, 'prepare', $bctx );
                    my $drv = $resolution->driver;
                    if ( $drv eq 'archive' || $drv eq 'binary' ) {
                        run_hook_step( $recipe, 'configure', $bctx );
                        run_hook_step( $recipe, 'build',     $bctx );
                        $self->_driver_archive($bctx);
                        run_hook_step( $recipe, 'install', $bctx );
                    }
                    elsif ( $drv eq 'header_only' ) {
                        run_hook_step( $recipe, 'configure', $bctx );
                        run_hook_step( $recipe, 'build',     $bctx );
                        $self->_driver_header_only($bctx);
                        run_hook_step( $recipe, 'install', $bctx );
                    }
                    elsif ( $drv eq 'cmake' ) {
                        run_hook_step( $recipe, 'configure', $bctx );
                        $self->_driver_cmake($bctx);
                        run_hook_step( $recipe, 'build',   $bctx );
                        run_hook_step( $recipe, 'install', $bctx );
                    }
                    elsif ( $drv eq 'autotools' ) {
                        run_hook_step( $recipe, 'configure', $bctx );
                        $self->_driver_autotools($bctx);
                        run_hook_step( $recipe, 'build',   $bctx );
                        run_hook_step( $recipe, 'install', $bctx );
                    }
                    elsif ( $drv eq 'make' ) {
                        run_hook_step( $recipe, 'configure', $bctx );
                        $self->_driver_make($bctx);
                        run_hook_step( $recipe, 'build',   $bctx );
                        run_hook_step( $recipe, 'install', $bctx );
                    }
                    elsif ( $drv eq 'meson' ) {
                        run_hook_step( $recipe, 'configure', $bctx );
                        $self->_driver_meson($bctx);
                        run_hook_step( $recipe, 'build',   $bctx );
                        run_hook_step( $recipe, 'install', $bctx );
                    }
                    elsif ( $drv eq 'zig' ) {
                        run_hook_step( $recipe, 'configure', $bctx );
                        $self->_driver_zig($bctx);
                        run_hook_step( $recipe, 'build',   $bctx );
                        run_hook_step( $recipe, 'install', $bctx );
                    }
                    elsif ( $drv eq 'cargo' ) {
                        run_hook_step( $recipe, 'configure', $bctx );
                        $self->_driver_cargo($bctx);
                        run_hook_step( $recipe, 'build',   $bctx );
                        run_hook_step( $recipe, 'install', $bctx );
                    }
                    elsif ( $drv eq 'custom' ) {
                        run_hook_step( $recipe, 'configure', $bctx );
                        run_hook_step( $recipe, 'build',     $bctx );
                        run_hook_step( $recipe, 'install',   $bctx );
                    }
                    else {
                        die "Build driver '$drv' is not implemented\n";
                    }
                    run_hook_step( $recipe, 'test', $bctx ) unless $skip_test;
                    my $scanned = scan_staged_artifacts(
                                            $stage_dir, $final_prefix,
                                            $resolution->abi->{os},
                                            $resolution->abi->{linkage},
                                            $recipe->kind, $bctx->meta
                                        );
                                        $scanned->{components} //= $recipe->component_schema;
                                        remove_tree($work_tmp) if -d $work_tmp;
                                        return $scanned;
                }
                catch ($err) {
                    remove_tree($work_tmp) if -d $work_tmp;
                    die $err;
                }
            }
        );
    }
};
#
1;
