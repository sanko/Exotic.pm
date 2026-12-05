use v5.40;
use experimental qw[class builtin];

package Exotic::Recipe::_Eval{

sub run ($code) {
    local $@;
    eval $code;
    return $@;
}
};

class Exotic::Recipe::Context {
    use Config        qw(%Config);
    use Exotic::Store ();
    field $recipe   : param : reader;
    field $abi      : param : reader;
    field $host_abi : param : reader = undef;
    field $version  : param : reader = undef;
    field $source   : param : reader = undef;
    field $options  : param = {};
    ADJUST {
        $host_abi //= Exotic::Store->detect_abi;
        $options = { $options->%* };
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
    method is_cross ()   { $abi->{os} ne $host_abi->{os} || $abi->{arch} ne $host_abi->{arch} }
    method options ()    { +{ $options->%* } }
    method option ($k)   { $options->{$k} }
}

class Exotic::Recipe::Resolution {
    field $recipe        : param : reader;
    field $abi           : param : reader;
    field $host_abi      : param : reader;
    field $version       : param : reader;
    field $source        : param : reader = undef;
    field $driver        : param : reader = 'custom';
    field $options       : param = {};
    field $requires      : param = [];
    field $requires_tool : param = [];
    field $recommends    : param = [];
    field $conflicts     : param = [];
    field $extsources :param = [];
        field $patches    :param = [];

    method options ()       { +{ $options->%* } }
    method requires ()      { $requires->@* }
    method requires_tool () { $requires_tool->@* }
    method recommends ()    { $recommends->@* }
    method conflicts ()     { $conflicts->@* }
    method extsources () { $extsources->@* }
    method patches    () { $patches->@* }

    method to_info_hash () {
        return {
            name          => $recipe->name,
            kind          => $recipe->kind,
            description   => $recipe->description,
            homepage      => $recipe->homepage,
            license       => $recipe->license,
            file          => $recipe->file,
            recipe_hash   => $recipe->recipe_hash,
            version       => $version,
            versions      => [ $recipe->declared_versions ],
                        git_url       => $recipe->git_url,
                        option_schema => $recipe->option_schema,
            driver        => $driver,
            source        => $source,
            abi           => $abi,
            options       => +{ $options->%* },
            requires      => [ map { $_->to_string } $requires->@* ],
            requires_tool => [ map { $_->to_string } $requires_tool->@* ],
            recommends    => [ map { $_->to_string } $recommends->@* ],
            conflicts     => [ map { $_->to_string } $conflicts->@* ],
            extsources    => [ map { $_->to_string } $extsources->@* ],
                        patches       => [ map { +{ $_->%* } }  $patches->@* ],
                        components         => [ $recipe->declared_components ],
                                    default_components => [ $recipe->default_components ],
                                    component_schema   => $recipe->component_schema,
        };
    }
}

class Exotic::Recipe {
    use builtin         qw[is_bool];
    use Digest::SHA     qw[sha256_hex];
    use File::Basename qw[dirname];

    use File::Spec      ();
    use Exotic::Version ();
    use Exotic::Spec    ();
    use Exotic::Store   ();

    #
    my %VALID_KINDS   = map { $_ => true } qw(library header_only binary toolchain meta);
    my %VALID_OPT_T   = map { $_ => true } qw(bool tristate enum path string);
    my %VALID_DRIVERS = map { $_ => true } qw(archive binary header_only cmake meson autotools make cargo zig custom);
    my @HOOK_NAMES    = qw(prepare configure build install test);
    my %BY_PACKAGE;
    my %BY_FILE;
    my $SANDBOX_SEQ = 0;
    #
    field $package     : param : reader = undef;
    field $file        : param : reader = undef;
    field $recipe_hash : param : reader = undef;
    field $name        : param = undef;
    field $kind        : param = 'library';
    field $description : param = undef;
    field $homepage    : param = undef;
    field $license     : param = undef;
    field $driver      : param = 'custom';
    field $git_url     : param = undef;
    field $github      : param : reader = undef;
    field $option_defs : param = {};
    field $option_ord  : param = [];
    field $versions    : param = {};
    field $version_ord : param = [];
    field $prereqs     : param = { requires => [], requires_tool => [], recommends => [], conflicts => [] };
    field $hooks       : param = {};
    field $extsources :param = [];
    field $patches    :param = [];
    field $components         :param = {};
        field $component_ord     :param = [];
        field $default_components :param = [];
    #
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
    my sub eval_source_spec ( $entry, $ctx ) {
        if ( ref($entry) eq 'CODE' ) {
            my $res = $entry->($ctx);
            return undef unless defined $res;
            return __SUB__->( $res, $ctx );
        }
        if ( ref($entry) eq 'ARRAY' ) {
            for my $candidate ( $entry->@* ) {
                my $resolved = __SUB__->( $candidate, $ctx );
                return $resolved if defined $resolved;
            }
            return undef;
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
        *{"${caller}::option"}         = sub ( $opt_name, %spec ) { $recipe->add_option( $opt_name, %spec ) };
        *{"${caller}::version"}        = sub ( $ver,      $src ) { $recipe->add_version( $ver, $src ) };
        *{"${caller}::extsources"} = sub (@args) { $recipe->add_extsources(@args) };
        *{"${caller}::patch"}      = sub ($ver_pat, $src, %o) { $recipe->add_patch($ver_pat, $src, %o) };
        *{"${caller}::patches"}    = sub ($ver_pat, $src, %o) { $recipe->add_patch($ver_pat, $src, %o) };
        *{"${caller}::component"}          = sub ($name, %spec) { $recipe->add_component($name, %spec) };
                *{"${caller}::components"}         = sub ($name, %spec) { $recipe->add_component($name, %spec) };
                *{"${caller}::default_components"} = sub (@names)       { $recipe->set_default_components(@names) };
        #
        for my $ptype (qw[requires requires_tool recommends conflicts]) {
            *{"${caller}::$ptype"} = sub ( $spec, %args ) {
                $recipe->add_prereq( $ptype, $spec, %args );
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
    method set_name        ($v) { $name        = $v; $self }
    method set_description ($v) { $description = $v; $self }
    method set_homepage    ($v) { $homepage    = $v; $self }
    method set_license     ($v) { $license     = $v; $self }
    method set_git_url     ($v) { $git_url     = $v; $self }
    method set_recipe_hash ($v) { $recipe_hash = $v; $self }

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

    method add_version ( $ver, $src ) {
        die "Version string must be non-empty\n" unless defined $ver && $ver =~ /\S/;
        push $version_ord->@*, $ver unless exists $versions->{$ver};
        $versions->{$ver} = $src;
        return $self;
    }
    method declared_versions () { $version_ord->@* }

    method add_prereq ( $ptype, $raw_spec, %args ) {
        die "Invalid prereq type '$ptype'\n" unless exists $prereqs->{$ptype};
        my $spec = $raw_spec isa Exotic::Spec ? $raw_spec : Exotic::Spec->parse($raw_spec);
        push $prereqs->{$ptype}->@*, { spec => $spec, when => $args{when} };
        return $self;
    }

    method add_hook ( $step, $cb ) {
        die "Invalid hook '$step'\n"        unless grep { $_ eq $step } @HOOK_NAMES;
        die "on_$step expects a CODE ref\n" unless ref($cb) eq 'CODE';
        push $hooks->{$step}->@*, $cb;
        return $self;
    }

    method hooks ($step) {          ( $hooks->{$step} // [] )->@*    }
    method resolve_options ($raw_opts = {}, $ctx_abi = undef, $host_abi = undef) {
            # Allow standard built-in options even if the recipe didn't explicitly declare them
            my %known = (
                build_type => { name => 'build_type', type => 'string', default => 'Release' },
                $option_defs->%*,
            );
#
            for my $k (sort keys $raw_opts->%*) {
                die "Unknown option '$k' for recipe '" . ($name // '<unnamed>') . "'\n"
                    unless exists $known{$k};
            }
#
            my $tmp_ctx = Exotic::Recipe::Context->new(
                recipe   => $self,
                abi      => $ctx_abi  // Exotic::Store->detect_abi,
                host_abi => $host_abi // Exotic::Store->detect_abi,
            );
#
            my %resolved;
            my @all_keys = ($option_ord->@*);
            push @all_keys, 'build_type' unless exists $option_defs->{build_type};
#
            for my $k (@all_keys) {
                my $def = $known{$k};
                my $val;
                if (exists $raw_opts->{$k}) {
                    $val = $raw_opts->{$k};
                }
                else {
                    $val = ref($def->{default}) eq 'CODE'
                        ? $def->{default}->($tmp_ctx)
                        : $def->{default};
                }
#
                my $t = $def->{type};
                if ($t eq 'bool') {
                    $val //= false;
                    $resolved{$k} = coerce_bool($val, $k);
                }
                elsif ($t eq 'tristate') {
                    $val //= 'auto';
                    $resolved{$k} = coerce_tristate($val, $k);
                }
                elsif ($t eq 'enum') {
                    $val //= $def->{values}[0];
                    my %allowed = map { $_ => true } $def->{values}->@*;
                    die "Invalid value '$val' for enum option '$k' (allowed: "
                        . join(', ', $def->{values}->@*) . ")\n"
                        unless defined $val && $allowed{$val};
                    $resolved{$k} = "$val";
                }
                elsif ($t eq 'path') {
                    if (defined $val) {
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
             if (@args >= 2 && defined($args[-2]) && !ref($args[-2]) && $args[-2] eq 'when') {
                 $when = pop @args;
                 pop @args;
             }
             for my $raw (@args) {
                 my $spec = $raw isa Exotic::Spec ? $raw : Exotic::Spec->parse($raw);
                 die "extsources entry '$raw' must specify a provider:: prefix\n"
                     unless $spec->has_provider;
                 push $extsources->@*, { spec => $spec, when => $when };
             }
             return $self;
         }

         method add_patch ($ver_pat, $src, %opts) {
             die "Patch version pattern must be non-empty\n"
                 unless defined $ver_pat && $ver_pat =~ /\S/;
             my $constraint = ($ver_pat eq '*')
                 ? undef
                 : Exotic::Version::Constraint->parse($ver_pat);
        #
             my @entries = ref($src) eq 'ARRAY' ? $src->@* : ($src);
             for my $e (@entries) {
                 my %p = ref($e) eq 'HASH' ? $e->%* : (path => $e);
                 $p{strip} //= $opts{strip} // 1;
                 $p{when}  //= $opts{when};
                 die "Patch entry requires 'url', 'path', or 'content'\n"
                     unless defined($p{url}) || defined($p{path}) || defined($p{content});
        #
                 push $patches->@*, {
                     ver_pattern => $ver_pat,
                     constraint  => $constraint,
                     spec        => \%p,
                 };
             }
             return $self;
         }
         method add_component ($name, %spec) {
                 die "Component name must match [A-Za-z0-9._+-]+\n"
                     unless defined $name && $name =~ /\A[A-Za-z0-9._+-]+\z/;
                 push $component_ord->@*, $name unless exists $components->{$name};
                 $components->{$name} = {
                     name         => $name,
                     links        => ($spec{links}        ? [ $spec{links}->@* ]        : []),
                     defines      => ($spec{defines}      ? [ $spec{defines}->@* ]      : []),
                     include_dirs => ($spec{include_dirs} ? [ $spec{include_dirs}->@* ] : []),
                     lib_dirs     => ($spec{lib_dirs}     ? [ $spec{lib_dirs}->@* ]     : []),
                     requires     => ($spec{requires}     ? [ $spec{requires}->@* ]     : []),
                     desc         => $spec{desc},
                 };
                 return $self;
             }

             method set_default_components (@names) {
                 $default_components = [ @names ];
                 return $self;
             }

             method declared_components () { $component_ord->@* }
             method default_components  () { $default_components->@* }
             method component_schema    () { +{ map { $_ => +{ $components->{$_}->%* } } $component_ord->@* } }
         method resolve_extsources ($abi = undef, $host_abi = undef, $raw_opts = {}) {
             my $eff_abi  = $abi      // Exotic::Store->detect_abi;
             my $eff_host = $host_abi // Exotic::Store->detect_abi;
             my $resolved_opts = $self->resolve_options($raw_opts, $eff_abi, $eff_host);
        #
             my $ctx = Exotic::Recipe::Context->new(
                 recipe   => $self,
                 abi      => $eff_abi,
                 host_abi => $eff_host,
                 options  => $resolved_opts,
             );
        #
             my @out;
             for my $entry ($extsources->@*) {
                 next unless eval_when($entry->{when}, $ctx);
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
        if ( exists $resolved_opts->{shared} && ( exists $raw_opts->{shared} || !( $args{abi} && exists $args{abi}{linkage} ) ) ) {
            $abi = { $abi->%*, linkage => ( $resolved_opts->{shared} ? 'shared' : 'static' ) };
        }
        my $ver = $self->select_version($spec);
        die "No matching version found in recipe '" .
            ( $name // '' ) . "'" .
            ( $spec && $spec->has_version ? " for constraint '" . $spec->version_string . "'" : '' ) . "\n"
            unless defined $ver;
        my $ctx = Exotic::Recipe::Context->new( recipe => $self, abi => $abi, host_abi => $host_abi, version => $ver, options => $resolved_opts );
        my $source;
        if ( $ver =~ /\A#(.+)\z/ ) {
            $source = { git_url => $git_url, ref => $1 };
        }
        else {
            $source = eval_source_spec( $versions->{$ver}, $ctx );
            die "Version '$ver' of '" . ( $name // '' ) . "' is not supported on target $abi->{os}-$abi->{arch}\n" unless defined $source;
        }
        my $effective_driver = $source->{driver} // $driver;
        die "Invalid build driver '$effective_driver'\n" unless $VALID_DRIVERS{$effective_driver};
        my $full_ctx = Exotic::Recipe::Context->new(
            recipe   => $self,
            abi      => $abi,
            host_abi => $host_abi,
            version  => $ver,
            source   => $source,
            options  => $resolved_opts
        );
        my %eval_prereqs;
        for my $ptype (qw[requires requires_tool recommends conflicts]) {
            my @list;
            for my $entry ( $prereqs->{$ptype}->@* ) {
                next unless eval_when( $entry->{when}, $full_ctx );
                push @list, $entry->{spec};
            }
            $eval_prereqs{$ptype} = \@list;
        }

        my @eval_ext;
             for my $entry ($extsources->@*) {
                 next unless eval_when($entry->{when}, $full_ctx);
                 push @eval_ext, $entry->{spec};
             }

             my @eval_patches;
             my $base_dir = defined($file) ? dirname($file) : undef;
             for my $pe ($patches->@*) {
                 if (defined $pe->{constraint}) {
                     next unless $ver !~ /\A#/ && $pe->{constraint}->satisfies($ver);
                 }
                 next unless eval_when($pe->{spec}{when}, $full_ctx);

                 my %ps = $pe->{spec}->%*;
                 delete $ps{when};
                 if (defined $ps{path} && defined $base_dir && !File::Spec->file_name_is_absolute($ps{path})) {
                     $ps{path} = File::Spec->canonpath(File::Spec->catfile($base_dir, $ps{path}));
                 }
                 if (defined $ps{path} && -f $ps{path} && !defined $ps{sha256}) {
                     open my $pfh, '<:raw', $ps{path} or die "Cannot read patch '$ps{path}': $!\n";
                     local $/;
                     $ps{sha256} = sha256_hex(<$pfh> // '');
                     close $pfh;
                 }
                 elsif (defined $ps{content} && !defined $ps{sha256}) {
                     $ps{sha256} = sha256_hex($ps{content});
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
            extsources => \@eval_ext, patches => \@eval_patches
        );
    }
}
