use v5.40;
use experimental qw[class builtin];

class Exotic::Receipt {
    use Config         qw[%Config];
    use File::Basename qw[dirname];
    use File::Path     qw[make_path];
    use File::Spec     ();
    use JSON::PP       ();
    #
    my %VALID_KINDS   = map { $_ => true } qw[library header_only binary toolchain meta];
    my %VALID_SOURCES = map { $_ => true } qw[sandbox system];
    #
    field $schema_version : param : reader = 1;
    field $name        : param : reader;
    field $version     : param : reader = undef;
    field $kind        : param : reader = 'library';
    field $source      : param : reader = 'sandbox';
    field $provider    : param : reader = 'recipe';
    field $abi_key     : param : reader = undef;
    field $digest      : param : reader = undef;
    field $recipe_hash : param : reader = undef;
    field $commit      : param : reader = undef;
    field $prefix      : param : reader = undef;
    #
    field $bin_dirs          : param = [];
    field $include_dirs      : param = [];
    field $lib_dirs          : param = [];
    field $pkgconfig_dirs    : param = [];
    field $cmake_prefix_dirs : param = [];
    #
    field $cflags      : param = [];
    field $defines     : param = [];
    field $ldflags     : param = [];
    field $frameworks  : param = [];
    field $libs        : param = [];
    field $shared_libs : param = [];
    field $static_libs : param = [];
    #
    field $options      : param = {};
    field $dependencies : param = [];
    field $env          : param = {};
    #
    field $components        : param = {};
    field $active_components : param = [];
    #
    my sub copy_list ( $ref, $field_name ) {
        die "Receipt field '$field_name' must be an ARRAY ref\n" unless ref($ref) eq 'ARRAY';
        return [ $ref->@* ];
    }
    my sub dedup_first (@items) {
        my %seen;
        return grep { defined $_ && $_ ne '' && !$seen{$_}++ } @items;
    }
    my sub dedup_last (@items) {
        my %seen;
        reverse grep { defined $_ && $_ ne '' && !$seen{$_}++ } reverse @items;
    }
    my sub is_windows ($os) {
        return $os eq 'MSWin32' || $os eq 'windows' || $os eq 'win32';
    }
    my sub quote_flag ($flag) {
        return $flag unless $flag =~ /[\s"]/;
        my $escaped = $flag =~ s/"/\\"/gr;
        return qq{"$escaped"};
    }
    my sub json_codec ( $pretty = false ) {
        state %j;
        return $j{$pretty} if defined $j{$pretty};
        $j{$pretty} = JSON::PP->new->utf8(1)->canonical(1)->core_bools(1);
        $j{$pretty}->pretty(1)->indent_length(2) if $pretty;
        return $j{$pretty};
    }
    #
    ADJUST {
        die "Unsupported receipt schema_version '$schema_version'\n"
            unless defined $schema_version && $schema_version =~ /\A\d+\z/ && $schema_version >= 1;
        die "Receipt 'name' must be a non-empty string\n" unless defined $name   && $name =~ /\S/;
        die "Invalid receipt kind '$kind'\n"              unless defined $kind   && $VALID_KINDS{$kind};
        die "Invalid receipt source '$source'\n"          unless defined $source && $VALID_SOURCES{$source};
        #
        $provider = lc($provider) if defined $provider;
        #
        $bin_dirs          = copy_list( $bin_dirs,          'bin_dirs' );
        $include_dirs      = copy_list( $include_dirs,      'include_dirs' );
        $lib_dirs          = copy_list( $lib_dirs,          'lib_dirs' );
        $pkgconfig_dirs    = copy_list( $pkgconfig_dirs,    'pkgconfig_dirs' );
        $cmake_prefix_dirs = copy_list( $cmake_prefix_dirs, 'cmake_prefix_dirs' );
        #
        $cflags            = copy_list( $cflags,       'cflags' );
        $defines           = copy_list( $defines,      'defines' );
        $ldflags           = copy_list( $ldflags,      'ldflags' );
        $frameworks        = copy_list( $frameworks,   'frameworks' );
        $libs              = copy_list( $libs,         'libs' );
        $shared_libs       = copy_list( $shared_libs,  'shared_libs' );
        $static_libs       = copy_list( $static_libs,  'static_libs' );
        $dependencies      = copy_list( $dependencies, 'dependencies' );
        $components        = { $components->%* };
        $active_components = [ $active_components->@* ];
        #
        die "Receipt field 'options' must be a HASH ref\n" unless ref($options) eq 'HASH';
        die "Receipt field 'env' must be a HASH ref\n"     unless ref($env) eq 'HASH';
        #
        $options = { $options->%* };
        $env     = {
            map {
                my $v = $env->{$_};
                $_ => ( ref($v) eq 'ARRAY' ? [ $v->@* ] : $v )
            } keys $env->%*
        };
    }

    # Array accessors
    method bin_dirs ()          { $bin_dirs->@* }
    method include_dirs ()      { $include_dirs->@* }
    method lib_dirs ()          { $lib_dirs->@* }
    method pkgconfig_dirs ()    { $pkgconfig_dirs->@* }
    method cmake_prefix_dirs () { $cmake_prefix_dirs->@* }
    #
    method cflags ()       { $cflags->@* }
    method defines ()      { $defines->@* }
    method ldflags ()      { $ldflags->@* }
    method frameworks ()   { $frameworks->@* }
    method libs ()         { $libs->@* }
    method shared_libs ()  { $shared_libs->@* }
    method static_libs ()  { $static_libs->@* }
    method dependencies () { $dependencies->@* }

    # Hash accessors
    method options () { +{ $options->%* } }

    method env () {
        return {
            map {
                my $v = $env->{$_};
                $_ => ( ref($v) eq 'ARRAY' ? [ $v->@* ] : $v )
            } keys $env->%*
        };
    }

    # FFI helpers
    method ffi_libs ()           { $shared_libs->@* }
    method primary_shared_lib () { $shared_libs->[0] }

    # Compiler / linker projections
    method cflags_list (%opts) {
        my $msvc     = $opts{msvc}     // false;
        my $external = $opts{external} // false;
        my @flags;
        #
        for my $dir ( $include_dirs->@* ) {
            if ($msvc) {
                push @flags, $external ? "/external:I$dir" : "/I$dir";
            }
            else {
                push @flags, $external ? "-isystem$dir" : "-I$dir";
            }
        }
        for my $def ( $defines->@* ) {
            if ( $def =~ /\A[-\\\/]D/i ) {
                push @flags, $def;
            }
            else {
                push @flags, ( $msvc ? "/D$def" : "-D$def" );
            }
        }
        push @flags, $cflags->@*;
        return @flags;
    }

    method cflags_string (%opts) {
        join ' ', map { quote_flag($_) } $self->cflags_list(%opts);
    }
    my sub static_archive_stem ($path) {
        my $base = $path;
        $base =~ s{\A.*[\\/]}{};
        $base =~ s/\.(?:a|lib)\z/i/;
        $base =~ s/\Alib//;
        return lc($base);
    }

    method ldflags_list (%opts) {
        my $msvc   = $opts{msvc}   // false;
        my $static = $opts{static} // false;
        my $raw_os = $opts{os}     // ( defined($abi_key) && $abi_key =~ /\A([^-]+)/ ? $1 : $^O );
        my $os     = lc($raw_os);
        my $rpath  = $opts{rpath} // ( $source eq 'sandbox' && !$msvc && !$static && !is_windows($os) );
        my @flags;
        for my $dir ( $lib_dirs->@* ) {
            push @flags, ( $msvc ? "/LIBPATH:$dir" : "-L$dir" );
            push @flags, "-Wl,-rpath,$dir" if $rpath;
        }
        push @flags, $ldflags->@*;
        if ( !$msvc && ( $os eq 'darwin' || $os eq 'macos' || $os eq 'ios' || $os eq 'iphoneos' ) ) {
            for my $fw ( $frameworks->@* ) {
                if ( $fw =~ /\A-/ ) {
                    push @flags, $fw;
                }
                else {
                    push @flags, '-framework', $fw;
                }
            }
        }
        return @flags;
    }

    method libs_list (%opts) {
        my $msvc   = $opts{msvc}   // false;
        my $static = $opts{static} // false;
        my @out;
        my %covered;
        if ( $static && $static_libs->@* ) {
            push @out, $static_libs->@*;
            %covered = map { static_archive_stem($_) => true } $static_libs->@*;
        }
        for my $lib ( $libs->@* ) {
            ( my $short = $lib )   =~ s/\A-l//;
            ( my $stem  = $short ) =~ s/\.(?:a|lib)\z//i;
            $stem =~ s/\Alib//;
            next if $covered{ lc($stem) };
            if ($msvc) {
                push @out, ( $short =~ /\.lib\z/i ? $short : "$short.lib" );
            }
            else {
                push @out, "-l$short";
            }
        }
        return @out;
    }

    method link_flags_list (%opts) {
        return ( $self->ldflags_list(%opts), $self->libs_list(%opts) );
    }

    method libs_string (%opts) {
        return join( ' ', map { quote_flag($_) } $self->link_flags_list(%opts) );
    }

    # ExtUtils::MakeMaker / XS helper
    method xs_args (%opts) {
        return ( INC => $self->cflags_string(%opts), LIBS => [ $self->libs_string(%opts) ] );
    }

    # Runtime environment merger (non-destructive; returns a new hashref)
    method build_env ( $base = \%ENV, %opts ) {
        my $os     = $opts{os}       // $^O;
        my $sep    = $opts{path_sep} // ( is_windows($os) ? ';' : $Config{path_sep} );
        my %merged = $base->%*;
        my sub prepend_path ( $var, @dirs ) {
            return unless @dirs;
            my @cur = defined( $merged{$var} ) && $merged{$var} ne '' ? split( /\Q$sep\E/, $merged{$var} ) : ();
            $merged{$var} = join( $sep, dedup_first( @dirs, @cur ) );
        }
        prepend_path( 'PATH', $bin_dirs->@*, ( is_windows($os) ? $lib_dirs->@* : () ) );
        if ( $os eq 'darwin' || $os eq 'macos' ) {
            prepend_path( 'DYLD_LIBRARY_PATH', $lib_dirs->@* );
        }
        elsif ( !is_windows($os) ) {
            prepend_path( 'LD_LIBRARY_PATH', $lib_dirs->@* );
        }
        prepend_path( 'PKG_CONFIG_PATH',   $pkgconfig_dirs->@* );
        prepend_path( 'CMAKE_PREFIX_PATH', $cmake_prefix_dirs->@* );
        for my ( $k, $v )( $env->%* ) {
            if ( ref($v) eq 'ARRAY' ) {
                prepend_path( $k, $v->@* );
            }
            else {
                $merged{$k} = $v;
            }
        }
        return \%merged;
    }

    # Merge this receipt with its transitive dependencies (dependent-first link order)
    method combine (@deps) {
        my @chain = ( $self, @deps );
        return __CLASS__->new(
            schema_version    => $schema_version,
            name              => $name,
            version           => $version,
            kind              => $kind,
            source            => $source,
            provider          => $provider,
            abi_key           => $abi_key,
            digest            => $digest,
            recipe_hash       => $recipe_hash,
            commit            => $commit,
            prefix            => $prefix,
            bin_dirs          => [ dedup_first( map { $_->bin_dirs } @chain ) ],
            include_dirs      => [ dedup_first( map { $_->include_dirs } @chain ) ],
            lib_dirs          => [ dedup_first( map { $_->lib_dirs } @chain ) ],
            pkgconfig_dirs    => [ dedup_first( map { $_->pkgconfig_dirs } @chain ) ],
            cmake_prefix_dirs => [ dedup_first( map { $_->cmake_prefix_dirs } @chain ) ],
            cflags            => [ dedup_first( map { $_->cflags } @chain ) ],
            defines           => [ dedup_first( map { $_->defines } @chain ) ],
            ldflags           => [ dedup_first( map { $_->ldflags } @chain ) ],
            frameworks        => [ dedup_first( map { $_->frameworks } @chain ) ],
            libs              => [ dedup_last( map { $_->libs } @chain ) ],
            shared_libs       => [ dedup_first( map { $_->shared_libs } @chain ) ],
            static_libs       => [ dedup_last( map { $_->static_libs } @chain ) ],
            options           => $options,
            dependencies      => $dependencies,
            env               => $env,
            components        => $components,
            active_components => $active_components
        );
    }

    method to_hash () {
        return {
            schema_version    => int($schema_version),
            name              => $name,
            version           => $version,
            kind              => $kind,
            source            => $source,
            provider          => $provider,
            abi_key           => $abi_key,
            digest            => $digest,
            recipe_hash       => $recipe_hash,
            commit            => $commit,
            prefix            => $prefix,
            bin_dirs          => [ $bin_dirs->@* ],
            include_dirs      => [ $include_dirs->@* ],
            lib_dirs          => [ $lib_dirs->@* ],
            pkgconfig_dirs    => [ $pkgconfig_dirs->@* ],
            cmake_prefix_dirs => [ $cmake_prefix_dirs->@* ],
            cflags            => [ $cflags->@* ],
            defines           => [ $defines->@* ],
            ldflags           => [ $ldflags->@* ],
            frameworks        => [ $frameworks->@* ],
            libs              => [ $libs->@* ],
            shared_libs       => [ $shared_libs->@* ],
            static_libs       => [ $static_libs->@* ],
            options           => +{ $options->%* },
            dependencies      => [ $dependencies->@* ],
            env               => $self->env,
            components        => +{ $components->%* },
            active_components => [ $active_components->@* ]
        };
    }
    method to_json (%opts) { json_codec( $opts{pretty} // false )->encode( $self->to_hash ) }

    sub from_hash ( $class, $hash ) {
        die "Receipt data must be a HASH ref\n" unless ref($hash) eq 'HASH';
        return $class->new( $hash->%* );
    }
    sub from_json ( $class, $json_bytes ) { $class->from_hash( json_codec(false)->decode($json_bytes) ) }

    method write_file ($path) {
        my $dir = dirname($path);
        make_path($dir) unless -d $dir;
        my $tmp = "$path.tmp.$$";
        open my $fh, '>:raw', $tmp or die "Failed to open '$tmp' for writing: $!\n";
        print {$fh} $self->to_json( pretty => true );
        close $fh or die "Failed to close '$tmp': $!\n";
        rename $tmp, $path or do {
            my $err = $!;
            unlink $tmp;
            die "Failed to move '$tmp' to '$path': $err\n";
        };
        return $path;
    }

    sub read_file ( $class, $path ) {
        open my $fh, '<:raw', $path or die "Failed to open receipt '$path': $!\n";
        local $/;
        my $bytes = <$fh>;
        close $fh;
        return $class->from_json($bytes);
    }
    #
    method components ()        { $components->%* }
    method has_components ()    { scalar( keys $components->%* ) > 0 }
    method active_components () { $active_components->@* }

    method for_components (@names) {
        return $self unless @names && keys $components->%*;
        my @queue = @names;
        my %active;
        my @ordered_active;
        while ( my $cn = shift @queue ) {
            next if $active{$cn};
            $active{$cn} = true;
            push @ordered_active, $cn;
            my $cinfo = $components->{$cn};
            die "Component '$cn' not found in package '$name'\n" unless defined $cinfo;
            for my $req ( ( $cinfo->{requires} // [] )->@* ) {
                push @queue, $req unless $active{$req};
            }
        }
        my ( @proj_libs, @proj_def, @proj_inc, @proj_lib_dirs, @proj_fw );
        for my $cn (@ordered_active) {
            my $cinfo = $components->{$cn};
            push @proj_libs,     ( $cinfo->{links}        // [] )->@*;
            push @proj_def,      ( $cinfo->{defines}      // [] )->@*;
            push @proj_inc,      ( $cinfo->{include_dirs} // [] )->@*;
            push @proj_lib_dirs, ( $cinfo->{lib_dirs}     // [] )->@*;
            push @proj_fw,       ( $cinfo->{frameworks}   // [] )->@*;
        }

        # Deduplicate while preserving link order
        my %seen_l;
        my @uniq_libs = grep { defined && $_ ne '' && !$seen_l{$_}++ } @proj_libs;
        my %seen_d;
        my @uniq_def = grep { defined && $_ ne '' && !$seen_d{$_}++ } ( @proj_def, $defines->@* );
        my %seen_f;
        my @uniq_fw = grep { defined && $_ ne '' && !$seen_f{$_}++ } ( @proj_fw, $frameworks->@* );
        return __CLASS__->new(
            schema_version    => $schema_version,
            name              => $name,
            version           => $version,
            kind              => $kind,
            source            => $source,
            provider          => $provider,
            abi_key           => $abi_key,
            digest            => $digest,
            recipe_hash       => $recipe_hash,
            commit            => $commit,
            prefix            => $prefix,
            bin_dirs          => [ $bin_dirs->@* ],
            include_dirs      => [ @proj_inc      ? @proj_inc      : $include_dirs->@* ],
            lib_dirs          => [ @proj_lib_dirs ? @proj_lib_dirs : $lib_dirs->@* ],
            pkgconfig_dirs    => [ $pkgconfig_dirs->@* ],
            cmake_prefix_dirs => [ $cmake_prefix_dirs->@* ],
            cflags            => [ $cflags->@* ],
            defines           => \@uniq_def,
            ldflags           => [ $ldflags->@* ],
            frameworks        => \@uniq_fw,
            libs              => [ @uniq_libs ? @uniq_libs : $libs->@* ],
            shared_libs       => [ $shared_libs->@* ],
            static_libs       => [ $static_libs->@* ],
            options           => $options,
            dependencies      => $dependencies,
            env               => $env,
            components        => $components,
            active_components => [ sort keys %active ]
        );
    }
};
#
1;
