use v5.40;
use experimental qw[class builtin];

package Exotic::Recipe::_Eval {

    sub run ($code) {
        local $@;
        eval $code;
        return $@;
    }
}

class Exotic::Recipe::Context {
    use Config        qw(%Config);
    use Exotic::Store ();
    field $recipe           : param : reader;
    field $abi              : param : reader;
    field $host_abi         : param : reader = undef;
    field $version          : param : reader = undef;
    field $source           : param : reader = undef;
    field $options          : param  = {};
    field $explicit_opts    : param  = {};
    field $added_deps       : reader = [];
    field $added_tools      : reader = [];
    field $added_syslinks   : reader = [];
    field $added_frameworks : reader = [];
    field $added_cflags     : reader = [];
    field $added_cxxflags   : reader = [];
    field $added_ldflags    : reader = [];
    field $policies         : reader = {};
    field $changed_opts = {};
    ADJUST {
        $host_abi //= Exotic::Store->detect_abi;
        $options       = { $options->%* };
        $explicit_opts = { $explicit_opts->%* };
    }
    method os ()         { $abi->{os} }
    method arch ()       { $abi->{arch} }
    method crt ()        { $abi->{crt} }
    method linkage ()    { $abi->{linkage} }
    method host_os ()    { $host_abi->{os} }
    method host_arch ()  { $host_abi->{arch} }
    method is_linux ()   { $abi->{os} eq 'linux' }
    method is_windows () { $abi->{os} eq 'windows' }
    method is_darwin ()  { $abi->{os} eq 'darwin' }
    method is_bsd ()     { $abi->{os} =~ /\A(?:freebsd|openbsd|netbsd|dragonfly)\z/ }
    method is_android () { $abi->{os} eq 'android' }
    method is_wasm ()    { $abi->{os} eq 'wasm' }
    method is_mingw ()   { $abi->{os} eq 'windows' && ( $abi->{crt} // '' ) eq 'mingw' }
    method is_msvc ()    { $abi->{os} eq 'windows' && ( $abi->{crt} // '' ) eq 'msvc' }
    method is_debug ()   { lc( $options->{build_type} // 'Release' ) eq 'debug' }
    method is_shared ()  { exists( $options->{shared} ) ? !!$options->{shared} : ( ( $abi->{linkage} // 'shared' ) eq 'shared' ) }
    method is_cross ()   { $abi->{os} ne $host_abi->{os} || $abi->{arch} ne $host_abi->{arch} }

    method is_plat (@plats) {
        for my $raw (@plats) {
            my $p = lc($raw);
            return true if $p eq 'all';
            return true if $p eq $abi->{os};
            return true if ( $p eq 'macosx' || $p eq 'macos' )    && $self->is_darwin;
            return true if ( $p eq 'ios' || $p eq 'iphoneos' )    && ( $abi->{os} eq 'iphoneos' || $abi->{os} eq 'ios' );
            return true if ( $p eq 'wasm' || $p eq 'emscripten' ) && $self->is_wasm;
            return true if $p eq 'mingw'                          && $self->is_mingw;
            return true if $p eq 'msvc'                           && $self->is_msvc;
            return true if $p eq 'bsd'                            && $self->is_bsd;
            return true if $p eq 'cross'                          && $self->is_cross;
        }
        return false;
    }

    method is_arch (@arches) {
        my $cur = lc( $abi->{arch} // '' );
        for my $raw (@arches) {
            my $a = lc($raw);
            $a = 'x86_64' if $a eq 'x64' || $a eq 'amd64';
            $a = 'arm64'  if $a eq 'aarch64';
            return true if $cur eq $a;
            return true if $cur =~ /\A\Q$raw\E\z/i;
        }
        return false;
    }
    method config_changed ($k) { $changed_opts->{$k} ? true : false }

    method is_subhost (@hosts) {
        for my $raw (@hosts) {
            my $h = lc($raw);
            return true if $h eq 'msys'   && $^O eq 'MSWin32' && ( ( $ENV{MSYSTEM} // '' ) ne '' );
            return true if $h eq 'cygwin' && $^O eq 'cygwin';
            return true if $h eq $host_abi->{os};
            return true if ( $h eq 'macosx' || $h eq 'macos' ) && $host_abi->{os} eq 'darwin';
        }
        return false;
    }
    method options () { +{ $options->%* } }
    method option         ($k) { $options->{$k} }
    method config         ($k) { $options->{$k} }
    method config_was_set ($k) { exists $explicit_opts->{$k} ? true : false }

    method config_set ( $k, $val ) {
        my $schema = $recipe->option_schema;
        if ( exists $schema->{$k} ) {
            my $t = $schema->{$k}{type};
            if ( $t eq 'bool' ) {
                $options->{$k} = $val ? true : false;
            }
            elsif ( $t eq 'tristate' ) {
                $options->{$k} = ( defined($val) && lc($val) eq 'auto' ) ? 'auto' : ( $val ? 'on' : 'off' );
            }
            else {
                $options->{$k} = $val;
            }
        }
        else {
            $options->{$k} = $val;
        }
        $changed_opts->{$k} = true;
        return $self;
    }
    method set_option ( $k, $val ) { $self->config_set( $k, $val ) }

    method add_dep ( $raw_spec, @rest ) {
        my %args = ( @rest == 1 && ref( $rest[0] ) eq 'HASH' ) ? $rest[0]->%* : ( @rest == 1 && !defined( $rest[0] ) ) ? () : @rest;
        my %ov;
        $ov{opts}    = $args{configs} // $args{opts} if defined( $args{configs} ) || defined( $args{opts} );
        $ov{with}    = $args{with}                   if defined $args{with};
        $ov{without} = $args{without}                if defined $args{without};
        $ov{version} = $args{version}                if defined $args{version};
        my $spec = $raw_spec isa Exotic::Spec ? ( %ov ? $raw_spec->with_overrides(%ov) : $raw_spec ) : Exotic::Spec->parse( $raw_spec, %ov );
        push $added_deps->@*, { spec => $spec, private => ( $args{private} ? true : false ) };
        return $self;
    }

    method add_tool ( $raw_spec, @rest ) {
        my %args = ( @rest == 1 && ref( $rest[0] ) eq 'HASH' ) ? $rest[0]->%* : ( @rest == 1 && !defined( $rest[0] ) ) ? () : @rest;
        my %ov;
        $ov{opts}    = $args{configs} // $args{opts} if defined( $args{configs} ) || defined( $args{opts} );
        $ov{with}    = $args{with}                   if defined $args{with};
        $ov{without} = $args{without}                if defined $args{without};
        $ov{version} = $args{version}                if defined $args{version};
        my $spec = $raw_spec isa Exotic::Spec ? ( %ov ? $raw_spec->with_overrides(%ov) : $raw_spec ) : Exotic::Spec->parse( $raw_spec, %ov );
        push $added_tools->@*, { spec => $spec };
        return $self;
    }
    method add_syslinks   (@libs)  { push $added_syslinks->@*,   @libs;  $self }
    method add_frameworks (@fws)   { push $added_frameworks->@*, @fws;   $self }
    method add_cflags     (@flags) { push $added_cflags->@*,     @flags; $self }
    method add_cxflags    (@flags) { push $added_cflags->@*,     @flags; push $added_cxxflags->@*, @flags; $self }
    method add_cxxflags   (@flags) { push $added_cxxflags->@*,   @flags; $self }
    method add_ldflags    (@flags) { push $added_ldflags->@*,    @flags; $self }

    method add_links (@links) {

        # Maps xmake's package:add("links", ...) into recipe receipt link flags
        push $recipe->{links}->@*, @links if ref($recipe) eq 'HASH' || $recipe->can('add_links');    # or push to a local array

        #push $added_deps->@*, map { +{ spec => Exotic::Spec->parse($_), private => false } } @links; # or record link names                $self;
    }

    method set_policy ( $name, $val = true ) {
        $policies->{$name} = $val;
        return $self;
    }
}

class Exotic::Recipe::Resolution {
    field $recipe            : param : reader;
    field $abi               : param : reader;
    field $host_abi          : param : reader;
    field $version           : param : reader;
    field $source            : param : reader = undef;
    field $driver            : param : reader = 'custom';
    field $options           : param = {};
    field $requires          : param = [];
    field $requires_tool     : param = [];
    field $recommends        : param = [];
    field $conflicts         : param = [];
    field $private_deps      : param = {};
    field $extsources        : param = [];
    field $patches           : param = [];
    field $syslinks          : param = [];
    field $frameworks        : param = [];
    field $cflags            : param = [];
    field $cxxflags          : param = [];
    field $ldflags           : param = [];
    field $policies          : param = {};
    field $active_components : param = [];
    method options ()             { +{ $options->%* } }
    method requires ()            { $requires->@* }
    method requires_tool ()       { $requires_tool->@* }
    method recommends ()          { $recommends->@* }
    method conflicts ()           { $conflicts->@* }
    method private_deps ()        { +{ $private_deps->%* } }
    method is_private_dep ($name) { $private_deps->{$name} ? true : false }
    method extsources ()          { $extsources->@* }
    method patches ()             { $patches->@* }
    method syslinks ()            { $syslinks->@* }
    method frameworks ()          { $frameworks->@* }
    method cflags ()              { $cflags->@* }
    method cxxflags ()            { $cxxflags->@* }
    method ldflags ()             { $ldflags->@* }
    method policies ()            { +{ $policies->%* } }
    method policy ($name)         { $policies->{$name} }
    method active_components ()   { $active_components->@* }

    method to_info_hash () {
        return {
            name               => $recipe->name,
            kind               => $recipe->kind,
            description        => $recipe->description,
            homepage           => $recipe->homepage,
            license            => $recipe->license,
            file               => $recipe->file,
            recipe_hash        => $recipe->recipe_hash,
            version            => $version,
            versions           => [ $recipe->declared_versions ],
            git_url            => $recipe->git_url,
            option_schema      => $recipe->option_schema,
            driver             => $driver,
            source             => $source,
            abi                => $abi,
            options            => +{ $options->%* },
            requires           => [ map { $_->to_string } $requires->@* ],
            requires_tool      => [ map { $_->to_string } $requires_tool->@* ],
            recommends         => [ map { $_->to_string } $recommends->@* ],
            conflicts          => [ map { $_->to_string } $conflicts->@* ],
            private_deps       => [ sort keys $private_deps->%* ],
            extsources         => [ map { $_->to_string } $extsources->@* ],
            patches            => [ map { +{ $_->%* } } $patches->@* ],
            syslinks           => [ $syslinks->@* ],
            frameworks         => [ $frameworks->@* ],
            cflags             => [ $cflags->@* ],
            cxxflags           => [ $cxxflags->@* ],
            ldflags            => [ $ldflags->@* ],
            policies           => +{ $policies->%* },
            components         => [ $recipe->declared_components ],
            default_components => [ $recipe->default_components ],
            component_schema   => $recipe->component_schema,
            active_components  => [ $active_components->@* ]
        };
    }
}

class Exotic::Recipe {
    use builtin         qw[is_bool];
    use Digest::SHA     qw[sha256_hex];
    use File::Basename  qw[dirname];
    use File::Spec      ();
    use Exotic::Version ();
    use Exotic::Spec    ();
    use Exotic::Store   ();
    my %VALID_KINDS   = map { $_ => true } qw(library header_only binary toolchain meta);
    my %VALID_OPT_T   = map { $_ => true } qw(bool tristate enum path string);
    my %VALID_DRIVERS = map { $_ => true } qw(archive binary header_only cmake meson autotools make cargo zig custom);
    my @HOOK_NAMES    = qw(load prepare configure build install test);
    my %PREREQ_OPTS   = map { $_ => true } qw(when private configs opts with without version);
    my %BY_PACKAGE;
    my %BY_FILE;
    my $SANDBOX_SEQ = 0;
    field $package            : param : reader = undef;
    field $file               : param : reader = undef;
    field $recipe_hash        : param : reader = undef;
    field $name               : param = undef;
    field $kind               : param = 'library';
    field $description        : param = undef;
    field $homepage           : param = undef;
    field $license            : param = undef;
    field $driver             : param = 'custom';
    field $git_url            : param = undef;
    field $github             : param : reader = undef;
    field $urls               : param = [];
    field $url_aliases        : param = {};
    field $url_alias_ord      : param = [];
    field $option_defs        : param = {};
    field $option_ord         : param = [];
    field $versions           : param = {};    # ver => { entries => { alias => val }, order => [...] }
    field $version_ord        : param = [];
    field $prereqs            : param = { requires => [], requires_tool => [], recommends => [], conflicts => [] };
    field $hooks              : param = {};
    field $extsources         : param = [];
    field $patches            : param = [];
    field $components         : param = {};
    field $component_ord      : param = [];
    field $default_components : param = [];
    field $cmake_args_defs    : param = [];
    field $syslinks_defs      : param = [];
    field $frameworks_defs    : param = [];
    my sub coerce_bool ( $val, $opt_name ) {
        return $val ? true : false if is_bool($val);
        return true                if defined $val && $val =~ /\A(?:1|true|yes|on)\z/i;
        return false               if defined $val && $val =~ /\A(?:0|false|no|off)\z/i;
        die "Option '$opt_name' expects a boolean value (got '" . ( $val // 'undef' ) . "')\n";
    }
    my sub coerce_tristate ( $val, $opt_name ) {
        return ( $val ? 'on' : 'off' ) if is_bool($val);
        return 'auto'                  if defined $val && lc($val) eq 'auto';
        return 'on'                    if defined $val && $val =~ /\A(?:1|true|yes|on)\z/i;
        return 'off'                   if defined $val && $val =~ /\A(?:0|false|no|off)\z/i;
        die "Option '$opt_name' expects on/off/auto (got '" . ( $val // 'undef' ) . "')\n";
    }
    my sub eval_when ( $when, $ctx ) {
        return true unless defined $when;
        return !!$when->($ctx) if ref($when) eq 'CODE';
        if ( $when =~ /\A\+(.+)\z/ ) {
            my $v = $ctx->option($1);
            return defined($v) && ( is_bool($v) ? $v : ( $v ne 'off' && $v ne '0' && $v ne '' ) );
        }
        if ( $when =~ /\A-(.+)\z/ ) {
            my $v = $ctx->option($1);
            return !defined($v) || ( is_bool($v) ? !$v : ( $v eq 'off' || $v eq '0' || $v eq '' ) );
        }
        if ( $when =~ /\A([^=]+)=(.+)\z/ ) {
            my ( $k, $expected ) = ( trim($1), trim($2) );
            my $actual = $ctx->option($k);
            return defined($actual) && "$actual" eq $expected;
        }
        die "Unsupported 'when' condition '$when'\n";
    }
    my sub looks_like_git_url ($u) {
        return false unless defined $u;
        return true if $u =~ m{\Agit(?:[+][a-z0-9_-]+)?://}i || $u =~ m{\.git\z}i || $u =~ m{\Agit@[^:]+:}i;
        return false;
    }
    my sub expand_url_templates ( $templates_aref, $ver ) {
        return map {s/\$\((?:version|ver)\)/$ver/gr} $templates_aref->@*;
    }
    my sub eval_single_source ( $entry, $ctx, $alias = 'default' ) {
        if ( ref($entry) eq 'CODE' ) {
            my $res = $entry->($ctx);
            return undef unless defined $res;
            return __SUB__->( $res, $ctx, $alias );
        }
        if ( ref($entry) eq 'ARRAY' ) {
            for my $candidate ( $entry->@* ) {
                my $resolved = __SUB__->( $candidate, $ctx, $alias );
                return $resolved if defined $resolved;
            }
            return undef;
        }
        if ( !ref($entry) && defined($entry) && $entry =~ /\S/ ) {
            my $recipe    = $ctx->recipe;
            my @templates = $recipe->urls_for($alias);
            if ( !@templates && $alias eq 'github' && defined( $recipe->github ) ) {
                @templates = ( 'https://github.com/' . $recipe->github . '.git' );
            }
            if ( !@templates && $alias eq 'default' ) {
                @templates = $recipe->urls_for('archive');
                if ( !@templates ) {
                    my @all     = $recipe->urls;
                    my @non_git = grep { !looks_like_git_url($_) } @all;
                    @templates = @non_git ? @non_git : @all;
                }
            }
            die "Version '" . $ctx->version . "' (alias '$alias') has no matching urls(...)\n" unless @templates;
            my @expanded = expand_url_templates( \@templates, $ctx->version );

            # Git alias (or git URL templates): scalar value is the tag/branch/commit ref
            if ( $alias eq 'github' || $alias eq 'git' || looks_like_git_url( $expanded[0] ) ) {
                return { git_url => $expanded[0], ref => $entry };
            }

            # Archive / HTTP mirror alias: scalar value is SHA-256 checksum
            return { url => $expanded[0], mirror_urls => \@expanded, sha256 => $entry, strip_components => 1 };
        }
        if ( ref($entry) eq 'HASH' ) {
            my %copy = $entry->%*;
            my $repo = $copy{github} // $ctx->recipe->github;
            if ( exists $copy{release} || exists $copy{github_release} ) {
                die "github release source requires 'github \"owner/repo\"' in recipe\n" unless defined $repo;
                my $fn  = delete $copy{release} // delete $copy{github_release};
                my $tag = delete $copy{tag}     // ( 'v' . $ctx->version );
                $copy{url} //= "https://github.com/$repo/releases/download/$tag/$fn";
            }
            elsif ( exists $copy{github_archive} || ( exists $copy{tag} && !exists $copy{url} && !exists $copy{git} && !exists $copy{git_url} ) ) {
                die "github archive source requires 'github \"owner/repo\"' in recipe\n" unless defined $repo;
                delete $copy{github_archive};
                my $tag = delete $copy{tag} // ( 'v' . $ctx->version );
                $copy{url}              //= "https://github.com/$repo/archive/refs/tags/$tag.tar.gz";
                $copy{strip_components} //= 1;
            }
            return \%copy;
        }
        die "Invalid source entry '$entry'\n";
    }
    my sub eval_version_bucket ( $bucket, $ctx ) {
        my @order   = $bucket->{order}->@*;
        my $entries = $bucket->{entries};

        # Single direct entry (default or unaliased)
        if ( @order == 1 ) {
            return eval_single_source( $entries->{ $order[0] }, $ctx, $order[0] );
        }

        # Multiple aliased entries (e.g., archive + github): primary archive + git_fallback
        my ( $primary, $git_fb );
        for my $al (@order) {
            my $resolved = eval_single_source( $entries->{$al}, $ctx, $al );
            next unless defined $resolved;
            if ( defined( $resolved->{git_url} ) || defined( $resolved->{git} ) ) {
                $git_fb //= {
                    git_url => $resolved->{git_url} // $resolved->{git},
                    ref => $resolved->{ref} // $resolved->{tag} // $resolved->{branch} // $resolved->{commit}
                };
                $primary //= $resolved;
            }
            elsif ( !defined($primary) || defined( $primary->{git_url} ) || defined( $primary->{git} ) ) {
                $primary = $resolved;
            }
        }
        return undef unless defined $primary;
        if ( defined $git_fb && !defined( $primary->{git_url} ) ) {
            $primary->{git_fallback} = $git_fb;
        }
        return $primary;
    }

    sub import ( $class, @ ) {
        my ( $caller, $file ) = caller(0);
        my $canon = defined($file) && -f $file ? File::Spec->canonpath($file) : $file;
        my $rhash;
        if ( defined $canon && -f $canon ) {
            open my $fh, '<:raw', $canon or die "Cannot read '$canon': $!\n";
            local $/;
            $rhash = sha256_hex( <$fh> // '' );
            close $fh;
        }
        my $recipe = $class->new( package => $caller, file => $canon, recipe_hash => $rhash );
        $BY_PACKAGE{$caller} = $recipe;
        $BY_FILE{$canon}     = $recipe if defined $canon;
        no strict 'refs';
        no warnings 'redefine';
        *{"${caller}::name"}           = sub ( $v = undef ) { $recipe->set_name($v)        if defined $v; $recipe->name };
        *{"${caller}::kind"}           = sub ( $v = undef ) { $recipe->set_kind($v)        if defined $v; $recipe->kind };
        *{"${caller}::description"}    = sub ( $v = undef ) { $recipe->set_description($v) if defined $v; $recipe->description };
        *{"${caller}::homepage"}       = sub ( $v = undef ) { $recipe->set_homepage($v)    if defined $v; $recipe->homepage };
        *{"${caller}::license"}        = sub ( $v = undef ) { $recipe->set_license($v)     if defined $v; $recipe->license };
        *{"${caller}::driver"}         = sub ( $v = undef ) { $recipe->set_driver($v)      if defined $v; $recipe->driver };
        *{"${caller}::git_url"}        = sub ( $v = undef ) { $recipe->set_git_url($v)     if defined $v; $recipe->git_url };
        *{"${caller}::github"}         = sub ( $v = undef ) { $recipe->set_github($v)      if defined $v; $recipe->github };
        *{"${caller}::github_release"} = sub ( $fn, %o ) { $recipe->make_github_release( $fn, %o ) };
        *{"${caller}::github_archive"} = sub (%o) { $recipe->make_github_archive(%o) };
        *{"${caller}::urls"}           = sub (@args) { $recipe->add_urls(@args) };
        *{"${caller}::cmake_args"}     = sub (@args) { $recipe->add_cmake_args(@args) };
        *{"${caller}::syslinks"}       = sub (@args) { $recipe->add_syslinks(@args) };
        *{"${caller}::frameworks"}     = sub (@args) { $recipe->add_frameworks(@args) };
        *{"${caller}::option"}         = sub ( $opt_name, %spec ) { $recipe->add_option( $opt_name, %spec ) };
        *{"${caller}::version"}        = sub ( $ver,      $src ) { $recipe->add_version( $ver, $src ) };
        *{"${caller}::extsources"}     = sub (@args) { $recipe->add_extsources(@args) };
        my $patch_cb = sub ( $ver_pat, $src, @rest ) {
            my %o = ( @rest == 1 && !ref( $rest[0] ) ) ? ( sha256 => $rest[0] ) : @rest;
            $recipe->add_patch( $ver_pat, $src, %o );
        };
        *{"${caller}::patch"}              = $patch_cb;
        *{"${caller}::patches"}            = $patch_cb;
        *{"${caller}::component"}          = sub ( $name, %spec ) { $recipe->add_component( $name, %spec ) };
        *{"${caller}::components"}         = sub ( $name, %spec ) { $recipe->add_component( $name, %spec ) };
        *{"${caller}::default_components"} = sub (@names) { $recipe->set_default_components(@names) };
        for my $ptype (qw[requires requires_tool recommends conflicts]) {
            *{"${caller}::$ptype"} = sub (@args) {
                $recipe->add_prereq_list( $ptype, @args );
            };
        }
        for my $h (@HOOK_NAMES) {
            *{"${caller}::on_${h}"} = sub ($cb) {
                $recipe->add_hook( $h, $cb );
            };
        }
    }

    sub load_file ( $class, $path, %opts ) {
        die "Recipe file '$path' does not exist\n" unless defined $path && -f $path;
        my $canon = File::Spec->canonpath($path);
        open my $fh, '<:raw', $canon or die "Cannot read recipe '$canon': $!\n";
        local $/;
        my $bytes = <$fh> // '';
        close $fh;
        my $bytes_hash = sha256_hex($bytes);
        if ( exists $BY_FILE{$canon} && !$opts{reload} && ( $BY_FILE{$canon}->recipe_hash // '' ) eq $bytes_hash ) {
            return $BY_FILE{$canon};
        }
        $SANDBOX_SEQ++;
        my $sandbox_pkg = "Exotic::Recipe::_Sandbox::R${SANDBOX_SEQ}";
        ( my $line_file = $canon ) =~ s{\\}{/}g;
        $line_file =~ s{"}{}g;
        my $wrapped = "package $sandbox_pkg;\n# line 1 \"$line_file\"\n$bytes\n";
        my $err     = Exotic::Recipe::_Eval::run($wrapped);
        die "Failed to load recipe '$canon': $err\n" if $err;
        my $recipe = $BY_FILE{$canon} // $BY_PACKAGE{$sandbox_pkg} // die "Recipe '$canon' did not use Exotic::Recipe\n";
        $recipe->set_recipe_hash($bytes_hash);
        $BY_FILE{$canon} = $recipe;
        return $recipe;
    }
    sub for_package ( $class, $pkg )  { $BY_PACKAGE{$pkg} }
    sub for_file    ( $class, $file ) { $BY_FILE{ File::Spec->canonpath($file) } }
    method name ()        {$name}
    method kind ()        {$kind}
    method description () {$description}
    method homepage ()    {$homepage}
    method license ()     {$license}
    method driver ()      {$driver}
    method git_url ()     {$git_url}

    method urls () {
        return $urls->@* if $urls->@*;
        my @all;
        for my $al ( $url_alias_ord->@* ) {
            push @all, $url_aliases->{$al}->@*;
        }
        return @all;
    }

    method urls_for ( $alias = 'default' ) {
        return ( $url_aliases->{$alias} // [] )->@* if exists $url_aliases->{$alias};
        return $urls->@*                            if $alias eq 'default' || $alias eq 'archive';
        return ();
    }
    method set_name        ($v) { $name        = $v; $self }
    method set_description ($v) { $description = $v; $self }
    method set_homepage    ($v) { $homepage    = $v; $self }
    method set_license     ($v) { $license     = $v; $self }
    method set_git_url     ($v) { $git_url     = $v; $self }
    method set_recipe_hash ($v) { $recipe_hash = $v; $self }

    method add_urls (@args) {
        return $self unless @args;
        if ( ref( $args[-1] ) eq 'HASH' && defined $args[-1]{alias} ) {
            my $meta = pop @args;
            my $al   = $meta->{alias};
            push $url_alias_ord->@*,      $al unless exists $url_aliases->{$al};
            push $url_aliases->{$al}->@*, @args;
            return $self;
        }
        if ( @args >= 2 &&
            !ref( $args[0] )   &&
            $args[0] !~ m{://} &&
            ( ref( $args[1] ) eq 'ARRAY' || ( defined( $args[1] ) && $args[1] =~ m{://|git@} ) ) ) {
            die "Aliased urls(...) expects key => value pairs\n" unless @args % 2 == 0;
            for ( my $i = 0; $i < @args; $i += 2 ) {
                my ( $al, $val ) = ( $args[$i], $args[ $i + 1 ] );
                my @list = ref($val) eq 'ARRAY' ? $val->@* : ($val);
                push $url_alias_ord->@*,      $al unless exists $url_aliases->{$al};
                push $url_aliases->{$al}->@*, @list;
            }
        }
        else {
            push $urls->@*,                   @args;
            push $url_alias_ord->@*,          'default' unless exists $url_aliases->{default};
            push $url_aliases->{default}->@*, @args;
        }
        return $self;
    }

    method add_cmake_args (@args) {
        my $when;
        if ( @args >= 2 && defined( $args[-2] ) && !ref( $args[-2] ) && $args[-2] eq 'when' ) {
            $when = pop @args;
            pop @args;
        }
        push $cmake_args_defs->@*, { items => \@args, when => $when };
        return $self;
    }

    method add_syslinks (@args) {
        my $when;
        if ( @args >= 2 && defined( $args[-2] ) && !ref( $args[-2] ) && $args[-2] eq 'when' ) {
            $when = pop @args;
            pop @args;
        }
        push $syslinks_defs->@*, { items => \@args, when => $when };
        return $self;
    }

    method add_frameworks (@args) {
        my $when;
        if ( @args >= 2 && defined( $args[-2] ) && !ref( $args[-2] ) && $args[-2] eq 'when' ) {
            $when = pop @args;
            pop @args;
        }
        push $frameworks_defs->@*, { items => \@args, when => $when };
        return $self;
    }

    method set_github ($v) {
        die "Invalid github repo '$v' (expected 'owner/repo')\n" unless defined $v && $v =~ m{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z};
        $github = $v;
        $homepage //= "https://github.com/$v";
        $git_url  //= "https://github.com/$v.git";
        return $self;
    }

    method make_github_release ( $filename, %opts ) {
        return { github_release => $filename, %opts };
    }

    method make_github_archive (%opts) {
        return { github_archive => true, strip_components => 1, %opts };
    }

    method set_kind ($v) {
        die "Invalid recipe kind '$v'\n" unless defined $v && $VALID_KINDS{$v};
        $kind = $v;
        return $self;
    }

    method set_driver ($v) {
        die "Invalid build driver '$v'\n" unless defined $v && $VALID_DRIVERS{$v};
        $driver = $v;
        return $self;
    }

    method add_option ( $opt_name, %spec ) {
        die "Option name must match [A-Za-z_][A-Za-z0-9_-]*\n" unless defined $opt_name && $opt_name =~ /\A[A-Za-z_][A-Za-z0-9_-]*\z/;
        my $type = $spec{type} // 'bool';
        die "Invalid option type '$type' for '$opt_name'\n" unless $VALID_OPT_T{$type};
        if ( $type eq 'enum' ) {
            die "Enum option '$opt_name' requires 'values' ARRAY ref\n" unless ref( $spec{values} ) eq 'ARRAY' && $spec{values}->@*;
        }
        push $option_ord->@*, $opt_name unless exists $option_defs->{$opt_name};
        $option_defs->{$opt_name} = {
            name    => $opt_name,
            type    => $type,
            default => $spec{default},
            values  => ( $spec{values} ? [ $spec{values}->@* ] : undef ),
            desc    => $spec{desc}
        };
        return $self;
    }

    method option_schema () {
        +{ map { $_ => +{ $option_defs->{$_}->%* } } $option_ord->@* };
    }

    method add_version ( $ver_key, $src ) {
        die "Version string must be non-empty\n" unless defined $ver_key && $ver_key =~ /\S/;
        my ( $alias, $ver ) = ( $ver_key =~ /\A([A-Za-z_][A-Za-z0-9_-]*):(.+)\z/ ) ? ( $1, $2 ) : ( 'default', $ver_key );
        if ( !exists $versions->{$ver} ) {
            push $version_ord->@*, $ver;
            $versions->{$ver} = { entries => {}, order => [] };
        }
        my $bucket = $versions->{$ver};
        push $bucket->{order}->@*, $alias unless exists $bucket->{entries}{$alias};
        $bucket->{entries}{$alias} = $src;
        return $self;
    }
    method declared_versions () { $version_ord->@* }

    method add_prereq ( $ptype, $raw_spec, %args ) {
        die "Invalid prereq type '$ptype'\n" unless exists $prereqs->{$ptype};
        my %ov;
        $ov{opts}    = $args{configs} // $args{opts} if defined( $args{configs} ) || defined( $args{opts} );
        $ov{with}    = $args{with}                   if defined $args{with};
        $ov{without} = $args{without}                if defined $args{without};
        $ov{version} = $args{version}                if defined $args{version};
        my $spec = $raw_spec isa Exotic::Spec ? ( %ov ? $raw_spec->with_overrides(%ov) : $raw_spec ) : Exotic::Spec->parse( $raw_spec, %ov );
        push $prereqs->{$ptype}->@*, { spec => $spec, when => $args{when}, private => ( $args{private} ? true : false ) };
        return $self;
    }

    method add_prereq_list ( $ptype, @args ) {
        my ( @specs, %opts );
        while (@args) {
            my $item = shift @args;
            if ( ref($item) eq 'HASH' ) {
                die "Unexpected extra arguments after option hashref in $ptype\n" if @args;
                %opts = ( %opts, $item->%* );
                last;
            }
            if ( !ref($item) && defined($item) && $PREREQ_OPTS{$item} ) {
                die "Option '$item' in $ptype expects a value\n" unless @args;
                $opts{$item} = shift @args;
                die "Odd number of option arguments in $ptype\n" unless @args % 2 == 0;
                while ( @args >= 2 ) {
                    my ( $k, $v ) = ( shift @args, shift @args );
                    $opts{$k} = $v;
                }
                last;
            }
            push @specs, $item;
        }
        for my $s (@specs) {
            $self->add_prereq( $ptype, $s, %opts );
        }
        return $self;
    }

    method add_hook ( $step, $cb ) {
        die "Invalid hook '$step'\n"        unless grep { $_ eq $step } @HOOK_NAMES;
        die "on_$step expects a CODE ref\n" unless ref($cb) eq 'CODE';
        push $hooks->{$step}->@*, $cb;
        return $self;
    }
    method hooks ($step) { ( $hooks->{$step} // [] )->@* }

    method resolve_options ( $raw_opts = {}, $ctx_abi = undef, $host_abi = undef ) {
        my %known = ( build_type => { name => 'build_type', type => 'string', default => 'Release' }, $option_defs->%* );
        for my $k ( sort keys $raw_opts->%* ) {
            die "Unknown option '$k' for recipe '" . ( $name // '<unnamed>' ) . "'\n" unless exists $known{$k};
        }
        my $tmp_ctx = Exotic::Recipe::Context->new(
            recipe   => $self,
            abi      => $ctx_abi  // Exotic::Store->detect_abi,
            host_abi => $host_abi // Exotic::Store->detect_abi
        );
        my %resolved;
        my @all_keys = ( $option_ord->@* );
        push @all_keys, 'build_type' unless exists $option_defs->{build_type};
        for my $k (@all_keys) {
            my $def = $known{$k};
            my $val;
            if ( exists $raw_opts->{$k} ) {
                $val = $raw_opts->{$k};
            }
            else {
                $val = ref( $def->{default} ) eq 'CODE' ? $def->{default}->($tmp_ctx) : $def->{default};
            }
            my $t = $def->{type};
            if ( $t eq 'bool' ) {
                $val //= false;
                $resolved{$k} = coerce_bool( $val, $k );
            }
            elsif ( $t eq 'tristate' ) {
                $val //= 'auto';
                $resolved{$k} = coerce_tristate( $val, $k );
            }
            elsif ( $t eq 'enum' ) {
                $val //= $def->{values}[0];
                my %allowed = map { $_ => true } $def->{values}->@*;
                die "Invalid value '$val' for enum option '$k' (allowed: " . join( ', ', $def->{values}->@* ) . ")\n"
                    unless defined $val && $allowed{$val};
                $resolved{$k} = "$val";
            }
            elsif ( $t eq 'path' ) {
                if ( defined $val ) {
                    die "Path option '$k' must be a non-empty string\n" unless $val =~ /\S/;
                    $resolved{$k} = "$val";
                }
                else {
                    $resolved{$k} = undef;
                }
            }
            else {
                $resolved{$k} = defined $val ? "$val" : undef;
            }
        }
        return \%resolved;
    }

    method add_extsources (@args) {
        my $when;
        if ( @args >= 2 && defined( $args[-2] ) && !ref( $args[-2] ) && $args[-2] eq 'when' ) {
            $when = pop @args;
            pop @args;
        }
        for my $raw (@args) {
            my $spec = $raw isa Exotic::Spec ? $raw : Exotic::Spec->parse($raw);
            die "extsources entry '$raw' must specify a provider:: prefix\n" unless $spec->has_provider;
            push $extsources->@*, { spec => $spec, when => $when };
        }
        return $self;
    }

    method add_patch ( $ver_pat, $src, %opts ) {
        die "Patch version pattern must be non-empty\n" unless defined $ver_pat && $ver_pat =~ /\S/;
        my $constraint = ( $ver_pat eq '*' )  ? undef    : Exotic::Version::Constraint->parse($ver_pat);
        my @entries    = ref($src) eq 'ARRAY' ? $src->@* : ($src);
        for my $e (@entries) {
            my %p = ref($e) eq 'HASH' ? $e->%* : ( path => $e );
            $p{strip}  //= $opts{strip} // 1;
            $p{when}   //= $opts{when};
            $p{sha256} //= $opts{sha256} if defined $opts{sha256};
            die "Patch entry requires 'url', 'path', or 'content'\n" unless defined( $p{url} ) || defined( $p{path} ) || defined( $p{content} );
            push $patches->@*, { ver_pattern => $ver_pat, constraint => $constraint, spec => \%p };
        }
        return $self;
    }

    method add_component ( $name, %spec ) {
        die "Component name must match [A-Za-z0-9._+-]+\n" unless defined $name && $name =~ /\A[A-Za-z0-9._+-]+\z/;
        push $component_ord->@*, $name unless exists $components->{$name};
        $components->{$name} = {
            name         => $name,
            links        => ( $spec{links}        ? [ $spec{links}->@* ]        : [] ),
            defines      => ( $spec{defines}      ? [ $spec{defines}->@* ]      : [] ),
            include_dirs => ( $spec{include_dirs} ? [ $spec{include_dirs}->@* ] : [] ),
            lib_dirs     => ( $spec{lib_dirs}     ? [ $spec{lib_dirs}->@* ]     : [] ),
            requires     => ( $spec{requires}     ? [ $spec{requires}->@* ]     : [] ),
            desc         => $spec{desc}
        };
        return $self;
    }

    method set_default_components (@names) {
        $default_components = [@names];
        return $self;
    }
    method declared_components () { $component_ord->@* }
    method default_components ()  { $default_components->@* }

    method component_schema () {
        +{ map { $_ => +{ $components->{$_}->%* } } $component_ord->@* };
    }

    method resolve_extsources ( $abi = undef, $host_abi = undef, $raw_opts = {} ) {
        my $eff_abi       = $abi      // Exotic::Store->detect_abi;
        my $eff_host      = $host_abi // Exotic::Store->detect_abi;
        my $resolved_opts = $self->resolve_options( $raw_opts, $eff_abi, $eff_host );
        my $ctx           = Exotic::Recipe::Context->new( recipe => $self, abi => $eff_abi, host_abi => $eff_host, options => $resolved_opts );
        my @out;
        for my $entry ( $extsources->@* ) {
            next unless eval_when( $entry->{when}, $ctx );
            push @out, $entry->{spec};
        }
        return @out;
    }

    method select_version ( $spec = undef ) {
        my @all = $self->declared_versions;
        if ( defined $spec && $spec->has_version ) {
            my $c = $spec->version;
            if ( $c->is_ref ) {
                die "Recipe '" . ( $name // '' ) . "' does not declare git_url for ref '#" . $c->git_ref . "'\n" unless defined $git_url;
                return '#' . $c->git_ref;
            }
            my $best = $c->select_best(@all);
            return defined $best ? $best->raw : undef;
        }
        return undef unless @all;
        my @parsed = map  { Exotic::Version->parse($_) } @all;
        my @stable = grep { !$_->is_prerelease } @parsed;
        my @pool   = @stable ? @stable : @parsed;
        my $best   = ( sort { Exotic::Version::compare( $b, $a ) } @pool )[0];
        return $best->raw;
    }

    method resolve (%args) {
        my $spec     = defined $args{spec} ? ( $args{spec} isa Exotic::Spec ? $args{spec} : Exotic::Spec->parse( $args{spec} ) ) : undef;
        my $host_abi = $args{host_abi} // Exotic::Store->detect_abi;
        my $abi;
        if ( defined $args{target} ) {
            $abi = Exotic::Store->parse_target( $args{target} );
        }
        elsif ( defined $args{abi} ) {
            $abi = $args{abi};
        }
        else {
            $abi = Exotic::Store->detect_abi;
        }
        my $raw_opts      = { ( $spec ? $spec->options->%* : () ), ( $args{options} ? $args{options}->%* : () ) };
        my $resolved_opts = $self->resolve_options( $raw_opts, $abi, $host_abi );
        my $ver           = $self->select_version($spec);
        die "No matching version found in recipe '" .
            ( $name // '' ) . "'" .
            ( $spec && $spec->has_version ? " for constraint '" . $spec->version_string . "'" : '' ) . "\n"
            unless defined $ver;

        # 1. Run `on_load` hooks first so recipes can adjust options, deps, flags, and policies
        my $load_ctx = Exotic::Recipe::Context->new(
            recipe        => $self,
            abi           => $abi,
            host_abi      => $host_abi,
            version       => $ver,
            options       => $resolved_opts,
            explicit_opts => $raw_opts
        );
        for my $cb ( $self->hooks('load') ) {
            $cb->($load_ctx);
        }
        $resolved_opts = $load_ctx->options;

        # Sync ABI linkage with resolved `shared` option (unless explicit target triple chose linkage and user/on_load didn't override `shared`)
        my $explicit_target_linkage = defined( $args{target} ) && $args{target} =~ /(?:^|-)(?:static|shared)(?:-|$)/i;
        if ( exists $resolved_opts->{shared} ) {
            if ( exists( $raw_opts->{shared} ) || $load_ctx->config_changed('shared') || !$explicit_target_linkage ) {
                $abi = { $abi->%*, linkage => ( $resolved_opts->{shared} ? 'shared' : 'static' ) };
            }
            else {
                $resolved_opts = { $resolved_opts->%*, shared => ( $abi->{linkage} eq 'shared' ? true : false ) };
            }
        }
        my $ctx = Exotic::Recipe::Context->new(
            recipe        => $self,
            abi           => $abi,
            host_abi      => $host_abi,
            version       => $ver,
            options       => $resolved_opts,
            explicit_opts => $raw_opts
        );

        # 2. Resolve source (with aliased mirror + git fallback support)
        my $source;
        if ( $ver =~ /\A#(.+)\z/ ) {
            $source = { git_url => $git_url, ref => $1 };
        }
        else {
            $source = eval_version_bucket( $versions->{$ver}, $ctx );
            die "Version '$ver' of '" . ( $name // '' ) . "' is not supported on target $abi->{os}-$abi->{arch}\n" unless defined $source;
        }
        my $effective_driver = $source->{driver} // ( $driver ne 'custom' ? $driver : undef );
        if ( !defined $effective_driver || $effective_driver eq 'custom' ) {

            # XXX - Auto-infer driver from source files when extracted
            # (handled during build setup)
        }
        my $full_ctx = Exotic::Recipe::Context->new(
            recipe        => $self,
            abi           => $abi,
            host_abi      => $host_abi,
            version       => $ver,
            source        => $source,
            options       => $resolved_opts,
            explicit_opts => $raw_opts
        );

        # 3. Evaluate declarative cmake_args, syslinks, frameworks + merge on_load additions
        my @extra_cmake;
        for my $ce ( $cmake_args_defs->@* ) {
            next unless eval_when( $ce->{when}, $full_ctx );
            for my $item ( $ce->{items}->@* ) {
                if ( ref($item) eq 'CODE' ) {
                    for my $r ( $item->($full_ctx) ) {
                        push @extra_cmake, ( ref($r) eq 'ARRAY' ? $r->@* : ( defined($r) ? ($r) : () ) );
                    }
                }
                elsif ( ref($item) eq 'ARRAY' ) {
                    push @extra_cmake, $item->@*;
                }
                elsif ( defined $item ) {
                    push @extra_cmake, $item;
                }
            }
        }
        if (@extra_cmake) {
            my @base = ref( $source->{cmake_args} ) eq 'ARRAY' ? $source->{cmake_args}->@* : ();
            $source = { $source->%*, cmake_args => [ @base, @extra_cmake ] };
        }
        my @eval_syslinks = $load_ctx->added_syslinks->@*;
        for my $se ( $syslinks_defs->@* ) {
            next unless eval_when( $se->{when}, $full_ctx );
            for my $item ( $se->{items}->@* ) {
                if ( ref($item) eq 'CODE' ) {
                    for my $r ( $item->($full_ctx) ) {
                        push @eval_syslinks, ( ref($r) eq 'ARRAY' ? $r->@* : ( defined($r) ? ($r) : () ) );
                    }
                }
                elsif ( ref($item) eq 'ARRAY' ) {
                    push @eval_syslinks, $item->@*;
                }
                elsif ( defined $item ) {
                    push @eval_syslinks, $item;
                }
            }
        }
        my @eval_frameworks = $load_ctx->added_frameworks->@*;
        for my $fe ( $frameworks_defs->@* ) {
            next unless eval_when( $fe->{when}, $full_ctx );
            for my $item ( $fe->{items}->@* ) {
                if ( ref($item) eq 'CODE' ) {
                    for my $r ( $item->($full_ctx) ) {
                        push @eval_frameworks, ( ref($r) eq 'ARRAY' ? $r->@* : ( defined($r) ? ($r) : () ) );
                    }
                }
                elsif ( ref($item) eq 'ARRAY' ) {
                    push @eval_frameworks, $item->@*;
                }
                elsif ( defined $item ) {
                    push @eval_frameworks, $item;
                }
            }
        }

        # 4. Evaluate prerequisites + merge on_load dynamic deps/tools
        my %eval_prereqs = ( requires => [], requires_tool => [], recommends => [], conflicts => [] );
        my %private_deps;
        for my $ptype (qw[requires requires_tool recommends conflicts]) {
            for my $entry ( $prereqs->{$ptype}->@* ) {
                next unless eval_when( $entry->{when}, $full_ctx );
                push $eval_prereqs{$ptype}->@*, $entry->{spec};
                $private_deps{ $entry->{spec}->name } = true if $ptype eq 'requires' && $entry->{private};
            }
        }
        for my $d ( $load_ctx->added_deps->@* ) {
            push $eval_prereqs{requires}->@*, $d->{spec};
            $private_deps{ $d->{spec}->name } = true if $d->{private};
        }
        for my $t ( $load_ctx->added_tools->@* ) {
            push $eval_prereqs{requires_tool}->@*, $t->{spec};
        }
        my @eval_ext;
        for my $entry ( $extsources->@* ) {
            next unless eval_when( $entry->{when}, $full_ctx );
            push @eval_ext, $entry->{spec};
        }
        my @eval_patches;
        my $base_dir = defined($file) ? dirname($file) : undef;
        for my $pe ( $patches->@* ) {
            if ( defined $pe->{constraint} ) {
                next unless $ver !~ /\A#/ && $pe->{constraint}->satisfies($ver);
            }
            next unless eval_when( $pe->{spec}{when}, $full_ctx );
            my %ps = $pe->{spec}->%*;
            delete $ps{when};
            if ( defined $ps{path} && defined $base_dir && !File::Spec->file_name_is_absolute( $ps{path} ) ) {
                $ps{path} = File::Spec->canonpath( File::Spec->catfile( $base_dir, $ps{path} ) );
            }
            if ( defined $ps{path} && -f $ps{path} && !defined $ps{sha256} ) {
                open my $pfh, '<:raw', $ps{path} or die "Cannot read patch '$ps{path}': $!\n";
                local $/;
                $ps{sha256} = sha256_hex( <$pfh> // '' );
                close $pfh;
            }
            elsif ( defined $ps{content} && !defined $ps{sha256} ) {
                $ps{sha256} = sha256_hex( $ps{content} );
            }
            push @eval_patches, \%ps;
        }
        return Exotic::Recipe::Resolution->new(
            recipe        => $self,
            abi           => $abi,
            host_abi      => $host_abi,
            version       => $ver,
            source        => $source,
            driver        => $effective_driver,
            options       => $resolved_opts,
            requires      => $eval_prereqs{requires},
            requires_tool => $eval_prereqs{requires_tool},
            recommends    => $eval_prereqs{recommends},
            conflicts     => $eval_prereqs{conflicts},
            private_deps  => \%private_deps,
            extsources    => \@eval_ext,
            patches       => \@eval_patches,
            syslinks      => \@eval_syslinks,
            frameworks    => \@eval_frameworks,
            cflags        => [ $load_ctx->added_cflags->@* ],
            cxxflags      => [ $load_ctx->added_cxxflags->@* ],
            ldflags       => [ $load_ctx->added_ldflags->@* ],
            policies      => $load_ctx->policies
        );
    }
}
