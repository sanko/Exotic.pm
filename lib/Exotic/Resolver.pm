use v5.40;
use experimental qw(class builtin);

class Exotic::Resolver {
    use builtin          qw(is_bool load_module);
    use Cwd              qw(getcwd);
    use File::Basename   qw(dirname);
    use File::Spec       ();
    use Exotic::Build    ();
    use Exotic::Probe    ();
    use Exotic::Provider ();
    use Exotic::Receipt  ();
    use Exotic::Recipe   ();
    use Exotic::Repo     ();
    use Exotic::Spec     ();
    use Exotic::Store    ();
    use Exotic::Version  ();
    my %PROVIDER_CLASSES = (
        xrepo      => 'Exotic::Provider::Xrepo',
        xmake      => 'Exotic::Provider::Xrepo',
        vcpkg      => 'Exotic::Provider::Vcpkg',
        apt        => 'Exotic::Provider::Apt',
        brew       => 'Exotic::Provider::Brew',
        conda      => 'Exotic::Provider::Conda',
        micromamba => 'Exotic::Provider::Conda',
        mamba      => 'Exotic::Provider::Conda',
        conan      => 'Exotic::Provider::Conan',
        scoop      => 'Exotic::Provider::Scoop',
        github     => 'Exotic::Provider::Github',
        cmake      => 'Exotic::Provider::CmakeFind',
        alien      => 'Exotic::Provider::Alien',
        pacman     => 'Exotic::Provider::Pacman',
        dnf        => 'Exotic::Provider::Dnf',
        yum        => 'Exotic::Provider::Dnf',
        apk        => 'Exotic::Provider::Apk',
        zypper     => 'Exotic::Provider::Zypper',
        cargo      => 'Exotic::Provider::Cargo',
        go         => 'Exotic::Provider::Go',
        uv         => 'Exotic::Provider::Uv',
        pip        => 'Exotic::Provider::Uv',
        npm        => 'Exotic::Provider::Npm',
        bun        => 'Exotic::Provider::Npm',
        winget     => 'Exotic::Provider::Winget',
        pkg        => 'Exotic::Provider::Pkg',
        nuget      => 'Exotic::Provider::Nuget',
        nix        => 'Exotic::Provider::Nix'
    );
    field $store             : param : reader = undef;
    field $repo              : param : reader = undef;
    field $build             : param : reader = undef;
    field $probe_factory     : param = undef;
    field $providers         : param = {};
    field $sandbox_providers : param = undef;
    field $dist_dirs         : param = undef;
    ADJUST {
        $store //= Exotic::Store->new;
        $repo  //= Exotic::Repo->new;
        $build //= Exotic::Build->new( store => $store );
        if ( !defined $sandbox_providers ) {
            $sandbox_providers = $ENV{EXOTIC_PROVIDERS} ? [ split /,/, $ENV{EXOTIC_PROVIDERS} ] : [qw(recipe xrepo vcpkg)];
        }
        else {
            $sandbox_providers = [ $sandbox_providers->@* ];
        }
        $providers = { $providers->%* };
    }
    my sub to_spec ( $target, %opts ) {
        my %ov;
        for my $k (qw(provider version with without opts components)) {
            $ov{$k} = $opts{$k} if defined $opts{$k};
        }
        return $target isa Exotic::Spec ? ( %ov ? $target->with_overrides(%ov) : $target ) : Exotic::Spec->parse( $target, %ov );
    }
    my sub resolve_target_abi (%opts) {
        return Exotic::Store->parse_target( $opts{target} ) if defined $opts{target};
        return $opts{abi}                                   if defined $opts{abi};
        return Exotic::Store->detect_abi;
    }
    my sub expand_dist_candidates (@bases) {
        my @dirs;
        for my $b (@bases) {
            next unless defined $b && $b ne '' && -d $b;
            for my $sub ( File::Spec->catdir( $b, 'recipes' ), File::Spec->catdir( $b, 'share', 'recipes' ), $b ) {
                push @dirs, File::Spec->canonpath($sub) if -d $sub;
            }
        }
        return @dirs;
    }
    my sub merge_specs ( $a, $b ) {
        my $ver = $a->version;
        if ( defined $b->version ) {
            $ver = defined $ver ? $ver->and( $b->version ) : $b->version;
        }
        my $opts_a = $a->options;
        my $opts_b = $b->options;
        my %merged = $opts_a->%*;
        for my ( $k, $vb )( $opts_b->%* ) {
            if ( exists $merged{$k} ) {
                my $va   = $merged{$k};
                my $same = ( is_bool($va) && is_bool($vb) ) ? ( !!$va == !!$vb ) : ( "$va" eq "$vb" );
                die "Dependency conflict on '" . $a->name . "': option '$k' cannot be both '$va' and '$vb'\n" unless $same;
            }
            else {
                $merged{$k} = $vb;
            }
        }
        my %seen_c;
        my @merged_comp = grep { !$seen_c{$_}++ } ( $a->components, $b->components );
        return $a->with_overrides( version => $ver, opts => \%merged, ( @merged_comp ? ( components => \@merged_comp ) : () ) );
    }
    my sub store_matches_spec ( $store, $spec, $abi ) {
        my @candidates = $store->list( name => $spec->name );
        return undef unless @candidates;
        my @matching;
        for my $r (@candidates) {
            next if defined( $r->abi_key ) && $r->abi_key ne $store->abi_key( $abi, $r->kind );
            if ( $spec->has_version ) {
                next unless defined( $r->version ) && $spec->matches_version( $r->version );
            }
            my $opts_ok = true;
            my $ropts   = $r->options;
            for my ( $k, $v )( $spec->options->%* ) {
                next unless exists $ropts->{$k};
                if ( is_bool($v) && is_bool( $ropts->{$k} ) ) {
                    $opts_ok = false if !!$v != !!$ropts->{$k};
                }
                elsif ( "$v" ne "$ropts->{$k}" ) {
                    $opts_ok = false;
                }
            }
            push @matching, $r if $opts_ok;
        }
        return undef unless @matching;
        @matching = sort { Exotic::Version::compare( $b->version // '0', $a->version // '0' ) } @matching;
        return $matching[0];
    }

    method _resolve_dist_dirs (%opts) {
        return expand_dist_candidates( $opts{dist_dir} )       if defined $opts{dist_dir};
        return $dist_dirs->@*                                  if defined $dist_dirs;
        return expand_dist_candidates( $ENV{EXOTIC_DIST_DIR} ) if defined $ENV{EXOTIC_DIST_DIR};
        my @candidates;
        my $cwd = getcwd();
        for my $sub ( File::Spec->catdir( $cwd, 'recipes' ), File::Spec->catdir( $cwd, 'share', 'recipes' ) ) {
            push @candidates, File::Spec->canonpath($sub) if -d $sub;
        }

        # Walk up from the first non-Exotic caller file (e.g. Makefile.PL, t/*.t, or dist module)
        my $i = 0;
        while ( my @frame = caller( $i++ ) ) {
            my ( $pkg, $file ) = @frame[ 0, 1 ];
            next if $pkg =~ /\AExotic(?:::|\z)/;
            next unless defined $file && -f $file;
            my $cur = File::Spec->canonpath( dirname($file) );
            for ( 1 .. 6 ) {
                for my $sub ( File::Spec->catdir( $cur, 'recipes' ), File::Spec->catdir( $cur, 'share', 'recipes' ) ) {
                    my $canon = File::Spec->canonpath($sub);
                    push @candidates, $canon if -d $canon && !grep { $_ eq $canon } @candidates;
                }
                my $parent = File::Spec->canonpath( dirname($cur) );
                last if $parent eq $cur;
                $cur = $parent;
            }
            last;
        }
        return @candidates;
    }

    method known_providers () {
        return qw(
            recipe xrepo vcpkg conda conan scoop github
            cargo go uv npm nuget nix
            cmake alien
            apt brew pacman dnf apk zypper winget pkg
        );
    }

    method list_providers (%opts) {
        my $host_abi  = $opts{host_abi} // Exotic::Store->detect_abi;
        my $target_os = $opts{os}       // ( defined $opts{target} ? Exotic::Store->parse_target( $opts{target} )->{os} : $host_abi->{os} );
        my $show_all  = $opts{all}      // false;
        my @out;
        for my $id ( $self->known_providers ) {
            if ( $id eq 'recipe' ) {
                push @out,
                    {
                    id              => 'recipe',
                    available       => true,
                    supported_on_os => true,
                    supported_oses  => [],
                    system_mutating => false,
                    supports_cross  => true
                    };
                next;
            }
            my $p;
            my $ok = true;
            try { $p = $self->get_provider($id) } catch ($e) {
                $ok = false
            };
            next unless $ok && defined $p;
            my $os_ok = $p->supports_os($target_os);
            next if !$show_all && !$os_ok;
            push @out,
                {
                id              => $p->id,
                available       => ( $os_ok && $p->available ) ? true : false,
                supported_on_os => $os_ok                      ? true : false,
                supported_oses  => [ $p->supported_oses ],
                system_mutating => $p->is_system_mutating ? true : false,
                supports_cross  => $p->supports_cross     ? true : false
                };
        }
        return @out;
    }

    method get_provider ($id) {
        my $key = lc($id);
        return $providers->{$key} if exists $providers->{$key};
        # Handle aliases: if a provider is already registered under a different key
        # that uses the same class, return that instance instead of creating a new one.
        my $cls = $PROVIDER_CLASSES{$key} // die "Unknown provider '$id'\n";
        for my $registered_key (keys $providers->%*) {
            return $providers->{$registered_key} if ref($providers->{$registered_key}) eq $cls;
        }
        load_module($cls);
        return $providers->{$key} = $cls->new;
    }

    method probe_for ( $abi, %opts ) {
        if ( ref($probe_factory) eq 'CODE' ) {
            return $probe_factory->( $abi, %opts );
        }
        return Exotic::Probe->new( os => $abi->{os}, arch => $abi->{arch}, sysroot => $opts{sysroot} );
    }

    # Read-only check: is this spec already satisfied in store, host/sysroot, or read-only extsources?
    method probe_satisfied ( $spec, $abi, %opts ) {
        if ( my $cached = store_matches_spec( $store, $spec, $abi ) ) {
            return $cached;
        }
        my $kind = $opts{kind};
        if ( !defined $kind ) {
            if ( my $recipe = $repo->load( $spec->name ) ) {
                $kind = $recipe->kind;
            }
        }
        if ( my $direct = $self->probe_for( $abi, %opts )->probe( $spec, ( defined($kind) ? ( kind => $kind ) : () ) ) ) {
            return $direct;
        }
        if ( !$spec->has_provider ) {
            if ( my $recipe = $repo->load( $spec->name ) ) {
                my $host_abi = $opts{host_abi} // Exotic::Store->detect_abi;
                my @exts;
                try {
                    @exts = $recipe->resolve_extsources( $abi, $host_abi, $spec->options );
                }
                catch ($e) { @exts = () };
                my %readonly = map { $_ => true } qw[pkgconfig cmake alien system];
                for my $ext (@exts) {
                    my $ep = $ext->provider // '';
                    next unless $readonly{$ep};
                    my $q = ( $spec->has_version && !$ext->has_version ) ? $ext->with_overrides( version => $spec->version ) : $ext;
                    if ( $ep eq 'pkgconfig' || $ep eq 'system' ) {
                        my $hit = $self->probe_for( $abi, %opts )->probe( $q, ( defined($kind) ? ( kind => $kind ) : () ) );
                        return $hit if defined $hit;
                    }
                    else {
                        my $prov;
                        my $ok = true;
                        try { $prov = $self->get_provider($ep) } catch ($e) {
                            $ok = false
                        };
                        next unless $ok && defined $prov && $prov->available;
                        next if ( $abi->{os} ne $host_abi->{os} ) && !$prov->supports_cross;
                        my $hit = $prov->info( $q, abi => $abi, sysroot => $opts{sysroot} );
                        return $hit if defined $hit;
                    }
                }
            }
        }
        return undef;
    }

    # Resolve recipe + flip any tristate 'auto' options based on already-satisfied deps
    method _resolve_recipe_auto ( $recipe, $spec, $abi, $host_abi, %opts ) {
        my $res      = $recipe->resolve( spec => $spec, abi => $abi, host_abi => $host_abi );
        my $schema   = $recipe->option_schema;
        my $cur_opts = $res->options;
        my %overrides;
        for my $k ( sort keys $schema->%* ) {
            next unless $schema->{$k}{type} eq 'tristate' && ( $cur_opts->{$k} // '' ) eq 'auto';
            my $should_enable = false;
            for my $req ( $res->requires ) {
                if ( $req->name eq $k ) {
                    $should_enable = defined( $self->probe_satisfied( $req, $abi, %opts ) );
                    last;
                }
            }
            $overrides{$k} = $should_enable ? 'on' : 'off';
        }
        return %overrides ? $recipe->resolve( spec => $spec, abi => $abi, host_abi => $host_abi, options => \%overrides ) : $res;
    }

    # Plan target recipe dependency DAG, unifying versions/options and checking conflicts/cycles
    # Plan target recipe dependency DAG, unifying versions/options and checking conflicts/cycles
    method _plan_recipe_dag ( $root_spec, $abi, $host_abi, %opts ) {
        my $include_tools = $opts{include_tools} // false;
        my $from_recipes  = $opts{from_recipes}  // false;
        my %specs         = ( $root_spec->name => $root_spec );
        my %res_map;
        my %is_tool_map;
        my %visiting;
        my %visited;
        my @topo;
        my $visit;
        $visit = sub ( $name, $stack, $is_tool = false ) {
            if ( $visiting{$name} ) {
                die "Circular dependency detected: " . join( ' -> ', @$stack, $name ) . "\n";
            }
            return if $visited{$name};
            $visiting{$name}    = true;
            $is_tool_map{$name} = true if $is_tool;
            my $spec    = $specs{$name};
            my $is_root = ( $name eq $root_spec->name && !$is_tool );
            my $p_id    = $spec->provider // '';
            my $recipe  = $p_id eq 'dist' ? $repo->load_from_dirs( $name, $self->_resolve_dist_dirs(%opts) ) :
                ( $p_id eq '' || $p_id eq 'recipe' ? $repo->load($name) : undef );

            if ( !$is_tool && $recipe && ( $recipe->kind eq 'binary' || $recipe->kind eq 'toolchain' ) && !$is_root ) {
                $is_tool = true;
                $is_tool_map{$name} = true;
            }
            my $curr_abi = $is_tool ? $host_abi : $abi;
            if ( !$from_recipes && !( $is_root && $opts{force} ) && $p_id ne 'recipe' && $p_id ne 'dist' ) {
                if ( defined $self->probe_satisfied( $spec, $curr_abi, %opts ) ) {
                    $visiting{$name} = false;
                    $visited{$name}  = true;
                    push @topo, $name;
                    return;
                }
            }
            if ( !$recipe ) {
                die "Bundled dist recipe '$name' not found in dist\n" if $p_id eq 'dist';
                $visiting{$name} = false;
                $visited{$name}  = true;
                push @topo, $name;
                return;
            }
            my $res = $self->_resolve_recipe_auto( $recipe, $spec, $curr_abi, $host_abi, %opts );
            $res_map{$name} = $res;
            for my $dep_spec ( $res->requires ) {
                my $dn = $dep_spec->name;
                if ( exists $specs{$dn} ) {
                    my $unified = merge_specs( $specs{$dn}, $dep_spec );
                    if ( $unified->to_string ne $specs{$dn}->to_string ) {
                        $specs{$dn} = $unified;
                        delete $visited{$dn};
                    }
                }
                else {
                    $specs{$dn} = $dep_spec;
                }
                $visit->( $dn, [ @$stack, $name ], $is_tool );
            }
            if ($include_tools) {
                for my $tool_spec ( $res->requires_tool ) {
                    my $tn = $tool_spec->name;
                    $specs{$tn} //= $tool_spec;
                    $visit->( $tn, [ @$stack, "$name (tool)" ], true );
                }
            }
            $visiting{$name} = false;
            $visited{$name}  = true;
            push @topo, $name;
        };
        $visit->( $root_spec->name, [], false );
        for my $name (@topo) {
            my $res = $res_map{$name} // next;
            for my $c ( $res->conflicts ) {
                if ( exists $specs{ $c->name } ) {
                    my $target_ver = exists $res_map{ $c->name } ? $res_map{ $c->name }->version : undef;
                    if ( !$c->has_version || ( defined($target_ver) && $c->matches_version($target_ver) ) ) {
                        die "Dependency conflict: '$name' conflicts with '" . $c->to_string . "'\n";
                    }
                }
            }
        }
        return ( \@topo, \%specs, \%res_map, \%is_tool_map );
    }

    method info ( $target, %opts ) {
        my $spec     = to_spec( $target, %opts );
        my $host_abi = $opts{host_abi} // Exotic::Store->detect_abi;
        my $abi      = resolve_target_abi(%opts);
        my $prov_id  = $spec->provider;
        if ( defined $prov_id && $prov_id ne 'recipe' && $prov_id ne 'dist' ) {
            if ( $prov_id eq 'pkgconfig' ) {
                my $r = $self->probe_for( $abi, %opts )->probe_pkgconfig($spec) // die "Package '" . $spec->to_string . "' not found via pkgconfig\n";
                return { source => 'system', provider => 'pkgconfig', installed => true, receipt => $r->to_hash };
            }
            if ( $prov_id eq 'system' ) {
                my $r = $self->probe_for( $abi, %opts )->probe($spec) // die "Package '" . $spec->to_string . "' not found on system\n";
                return { source => 'system', provider => $r->provider, installed => true, receipt => $r->to_hash };
            }
            my $p = $self->get_provider($prov_id);
            die "Provider '$prov_id' is not available\n" unless $p->available;
            my $r = $p->info( $spec, abi => $abi, %opts ) // die "Package '" . $spec->to_string . "' not found in provider '$prov_id'\n";
            return { source => $r->source, provider => $prov_id, installed => false, receipt => $r->to_hash };
        }
        if ( !defined $prov_id ) {
            if ( my $cached = store_matches_spec( $store, $spec, $abi ) ) {
                my $eff = $spec->has_components ? $cached->for_components( $spec->components ) : $cached;
                my %out = (
                    name      => $eff->name,
                    version   => $eff->version,
                    source    => 'sandbox',
                    provider  => $eff->provider,
                    installed => true,
                    receipt   => $eff->to_hash,
                    abi       => $abi,
                    ( $spec->has_components ? ( requested_components => [ $spec->components ] ) : () )
                );
                if ( my $recipe = $repo->load( $spec->name ) ) {
                    my $res  = $self->_resolve_recipe_auto( $recipe, $spec, $abi, $host_abi, %opts );
                    my $meta = $res->to_info_hash;
                    if ( !$spec->has_components && ( my @def_comp = $recipe->default_components ) ) {
                        $eff = $cached->for_components(@def_comp);
                        $out{receipt} = $eff->to_hash;
                    }
                    %out = (
                        %$meta, %out,
                        source_info => $meta->{source},
                        options     => $eff->options,
                        ( $eff->active_components ? ( libs => [ $eff->libs ], defines => [ $eff->defines ] ) : () )
                    );
                }
                return \%out;
            }
            my $rec_kind;
            if ( my $rec = $repo->load( $spec->name ) ) {
                $rec_kind = $rec->kind;
            }
            if ( my $sys = $self->probe_for( $abi, %opts )->probe( $spec, ( defined($rec_kind) ? ( kind => $rec_kind ) : () ) ) ) {
                my %out = (
                    name      => $sys->name,
                    version   => $sys->version,
                    source    => 'system',
                    provider  => $sys->provider,
                    installed => true,
                    receipt   => $sys->to_hash,
                    abi       => $abi
                );
                if ( my $recipe = $repo->load( $spec->name ) ) {
                    my $res  = $self->_resolve_recipe_auto( $recipe, $spec, $abi, $host_abi, %opts );
                    my $meta = $res->to_info_hash;
                    %out = ( %$meta, %out, source_info => $meta->{source}, version => ( $sys->version // $meta->{version} ) );
                }
                return \%out;
            }
        }
        my $is_dist = ( $prov_id // '' ) eq 'dist';
        my $recipe  = $is_dist ? $repo->load_from_dirs( $spec->name, $self->_resolve_dist_dirs(%opts) ) : $repo->load( $spec->name );
        if ($recipe) {
            my $res  = $self->_resolve_recipe_auto( $recipe, $spec, $abi, $host_abi, %opts );
            my $info = $res->to_info_hash;
            my $slot = $store->lookup(
                name        => $recipe->name,
                version     => $res->version,
                kind        => $recipe->kind,
                recipe_hash => $recipe->recipe_hash,
                abi         => $res->abi,
                options     => $res->options
            );
            $info->{provider}    = $is_dist       ? 'dist' : 'recipe';
            $info->{installed}   = defined($slot) ? true   : false;
            $info->{source_info} = $info->{source};
            $info->{receipt}     = $slot->to_hash if defined $slot;
            if ( $spec->has_components && defined $info->{receipt} ) {
                my $r    = Exotic::Receipt->from_hash( $info->{receipt} );
                my $proj = $r->for_components( $spec->components );
                $info->{receipt}              = $proj->to_hash;
                $info->{libs}                 = [ $proj->libs ];
                $info->{defines}              = [ $proj->defines ];
                $info->{requested_components} = [ $spec->components ];
            }
            elsif ( $spec->has_components ) {
                $info->{requested_components} = [ $spec->components ];
            }
            return $info;
        }
        die "Bundled dist recipe '" . $spec->name . "' not found in dist\n" if $is_dist;
        die "Recipe '" . $spec->name . "' not found\n"                      if ( $prov_id // '' ) eq 'recipe';
        for my $pid ( $sandbox_providers->@*, qw(apt brew) ) {
            next if $pid eq 'recipe';
            my $p;
            my $loaded = true;
            try { $p = $self->get_provider($pid) } catch ($e) {
                $loaded = false
            };
            next unless $loaded && defined $p;
            next unless $p->available;
            next if ( $abi->{os} ne $host_abi->{os} ) && !$p->supports_cross;
            if ( my $r = $p->info( $spec, abi => $abi, %opts ) ) {
                return { source => $r->source, provider => $pid, installed => false, receipt => $r->to_hash };
            }
        }
        die "Package '" . $spec->to_string . "' not found\n";
    }

    method _combine_cached_closure ( $root_r, $abi, $host_abi ) {
        my @deps = $root_r->dependencies;
        return $root_r unless @deps;
        my %priv;
        if ( my $rec = $repo->load( $root_r->name ) ) {
            try {
                my $res = $rec->resolve( abi => $abi, host_abi => $host_abi, options => $root_r->options );
                %priv = $res->private_deps->%*;
            }
            catch ($e) { };
        }
        my @closure;
        my %seen = ( ( $root_r->digest // $root_r->name ) => true );
        my @q    = @deps;
        while ( my $d = shift @q ) {
            next if !defined($d) || $d eq '' || $seen{$d};
            $seen{$d} = true;
            my $dr;
            try { $dr = $store->find_by_digest($d) } catch ($e) {
                $dr = undef
            };
            next unless defined $dr;
            next if $dr->kind eq 'binary' || $dr->kind eq 'toolchain';
            next if $priv{ $dr->name };
            push @closure, $dr;
            push @q,       $dr->dependencies;
        }
        return @closure ? $root_r->combine(@closure) : $root_r;
    }

    method resolve ( $target, %opts ) {
        my $spec     = to_spec( $target, %opts );
        my $host_abi = $opts{host_abi} // Exotic::Store->detect_abi;
        my $abi      = resolve_target_abi(%opts);
        my $prov_id  = $spec->provider;

        # 1. Explicit non-recipe, non-dist providers (system locators or third-party managers)
        if ( defined $prov_id && $prov_id ne 'recipe' && $prov_id ne 'dist' ) {
            if ( $prov_id eq 'pkgconfig' ) {
                return $self->probe_for( $abi, %opts )->probe_pkgconfig($spec) // die "Package '" . $spec->to_string . "' not found via pkgconfig\n";
            }
            if ( $prov_id eq 'system' ) {
                return $self->probe_for( $abi, %opts )->probe($spec) // die "Package '" . $spec->to_string . "' not found on system\n";
            }
            my $p = $self->get_provider($prov_id);
            die "Provider '$prov_id' is not available\n" unless $p->available;
            if ( $p->is_system_mutating && ( $abi->{os} ne $host_abi->{os} ) ) {
                die "System provider '$prov_id' cannot target '$abi->{os}' from '$host_abi->{os}'\n";
            }
            return $p->install( $spec, abi => $abi, %opts );
        }

        # 2 & 3. Unqualified: check sandbox store and host/sysroot probe first (unless force)
        if ( !defined($prov_id) && !$opts{force} ) {
            if ( my $cached = store_matches_spec( $store, $spec, $abi ) ) {
                $store->add_root($cached) if $opts{pin} // true;
                my $combined = $self->_combine_cached_closure( $cached, $abi, $host_abi );
                if ( $spec->has_components ) {
                    return $combined->for_components( $spec->components );
                }
                elsif ( $cached->has_components ) {
                    if ( my $rec = $repo->load( $spec->name ) ) {
                        my @def_comp = $rec->default_components;
                        return $combined->for_components(@def_comp) if @def_comp;
                    }
                }
                return $combined;
            }
            my $rec_kind;
            if ( my $rec = $repo->load( $spec->name ) ) {
                $rec_kind = $rec->kind;
            }
            if ( my $sys = $self->probe_for( $abi, %opts )->probe( $spec, ( defined($rec_kind) ? ( kind => $rec_kind ) : () ) ) ) {
                return $sys;
            }
        }

        # 4. Sandbox build via recipe DAG (dist::, recipe::, or unqualified fallback)
        my $is_dist     = ( $prov_id // '' ) eq 'dist';
        my $root_recipe = $is_dist ? $repo->load_from_dirs( $spec->name, $self->_resolve_dist_dirs(%opts) ) : $repo->load( $spec->name );
        if ($root_recipe) {
            my ( $topo, $specs, $res_map, $is_tool_map ) = $self->_plan_recipe_dag( $spec, $abi, $host_abi, %opts );
            my %built;
            for my $pkg_name (@$topo) {
                my $pspec    = $specs->{$pkg_name};
                my $p_id     = $pspec->provider          // '';
                my $is_tool  = $is_tool_map->{$pkg_name} // false;
                my $curr_abi = $is_tool ? $host_abi : $abi;
                my $is_root  = ( $pkg_name eq $spec->name && !$is_tool );
                if ( !( $is_root && $opts{force} ) && $p_id ne 'recipe' && $p_id ne 'dist' ) {
                    if ( my $hit = $self->probe_satisfied( $pspec, $curr_abi, %opts ) ) {
                        if ( !$is_root && $pspec->has_components && $hit->has_components ) {
                            $hit = $hit->for_components( $pspec->components );
                        }
                        $built{$pkg_name} = $hit;
                        next;
                    }
                }
                if ( my $res = $res_map->{$pkg_name} ) {
                    my @dep_receipts  = map { $built{ $_->name } } grep { !$is_tool_map->{ $_->name } } $res->requires;
                    my @tool_receipts = map { $built{ $_->name } } grep { $is_tool_map->{ $_->name } } $res->requires;

                    # Build tools ALWAYS resolve against host_abi
                    for my $tspec ( $res->requires_tool ) {
                        push @tool_receipts,
                            $self->resolve(
                            $tspec,
                            abi       => $host_abi,
                            host_abi  => $host_abi,
                            dist_dir  => $opts{dist_dir},
                            skip_test => $opts{skip_test},
                            pin       => false
                            );
                    }
                    my $b = $build->build(
                        $res,
                        dep_receipts  => \@dep_receipts,
                        tool_receipts => \@tool_receipts,
                        provider      => ( $p_id eq 'dist' ? 'dist' : 'recipe' ),
                        force         => ( $is_root        ? ( $opts{force} // false ) : false ),
                        pin           => ( $is_root        ? ( $opts{pin}   // true )  : false ),
                        skip_test     => $opts{skip_test} // false
                    );
                    if ( !$is_root && $pspec->has_components && $b->has_components ) {
                        $b = $b->for_components( $pspec->components );
                    }
                    $built{$pkg_name} = $b;
                }
                else {
                    $built{$pkg_name} = $self->_resolve_sandbox_fallback( $pspec, $curr_abi, $host_abi, %opts );
                }
            }
            my %public;
            my @q = ( $spec->name );
            while ( my $cur = shift @q ) {
                my $cres = $res_map->{$cur} // next;
                for my $d ( $cres->requires ) {
                    my $dn = $d->name;
                    next if $is_tool_map->{$dn} || $cres->is_private_dep($dn) || $public{$dn};
                    $public{$dn} = true;
                    push @q, $dn;
                }
            }
            my $root_r       = $built{ $spec->name };
            my @closure_deps = map { $built{$_} } grep { $public{$_} } reverse @$topo;
            my $combined     = @closure_deps ? $root_r->combine(@closure_deps) : $root_r;
            return $combined->for_components( $spec->components ) if $spec->has_components;
            if ( $root_recipe && ( my @def_comp = $root_recipe->default_components ) ) {
                return $combined->for_components(@def_comp);
            }
            return $combined;
        }
        die "Bundled dist recipe '" . $spec->name . "' not found in dist\n" if $is_dist;
        die "Recipe '" . $spec->name . "' not found\n"                      if ( $prov_id // '' ) eq 'recipe';
        return $self->_resolve_sandbox_fallback( $spec, $abi, $host_abi, %opts );
    }

    method plan ( $target, %opts ) {
        my $spec         = to_spec( $target, %opts );
        my $from_recipes = $opts{from_recipes} // false;
        my $host_abi     = $opts{host_abi}     // Exotic::Store->detect_abi;
        my $abi          = resolve_target_abi(%opts);
        my $prov_id      = $spec->provider;
        my $is_dist      = ( $prov_id // '' ) eq 'dist';
        my $root_recipe  = $is_dist ? $repo->load_from_dirs( $spec->name, $self->_resolve_dist_dirs(%opts) ) : $repo->load( $spec->name );
        if ( !$root_recipe && ( $prov_id // '' ) ne 'recipe' && !$is_dist ) {
            my $r = $self->probe_satisfied( $spec, $abi, %opts );
            if ($r) {
                return (
                    request => { spec => $spec->to_string, target => "$abi->{os}-$abi->{arch}-$abi->{crt}-$abi->{linkage}" },
                    entries => [
                        {   name         => $r->name,
                            version      => $r->version,
                            kind         => $r->kind,
                            provider     => $r->provider,
                            source       => $r->source,
                            abi          => $abi,
                            abi_key      => $r->abi_key // $store->abi_key( $abi, $r->kind ),
                            digest       => $r->digest,
                            recipe_hash  => $r->recipe_hash,
                            options      => $r->options,
                            dependencies => [ $r->dependencies ],
                            dep_names    => [],
                            tools        => [],
                            is_tool      => false,
                            is_root      => true
                        }
                    ]
                );
            }
            die "Cannot plan '" . $spec->to_string . "': no matching recipe or installed artifact\n";
        }
        die "Bundled dist recipe '" . $spec->name . "' not found in dist\n" if $is_dist && !$root_recipe;
        die "Recipe '" . $spec->name . "' not found\n" unless $root_recipe;
        my ( $topo, $specs, $res_map, $is_tool_map ) = $self->_plan_recipe_dag( $spec, $abi, $host_abi, %opts );
        my %digest_by_name;
        my @entries;
        for my $pkg_name (@$topo) {
            my $pspec    = $specs->{$pkg_name};
            my $p_id     = $pspec->provider          // '';
            my $is_tool  = $is_tool_map->{$pkg_name} // false;
            my $curr_abi = $is_tool ? $host_abi : $abi;
            my $is_root  = ( $pkg_name eq $spec->name && !$is_tool );
            if ( !$from_recipes && !( $is_root && $opts{force} ) && $p_id ne 'recipe' && $p_id ne 'dist' ) {
                if ( my $hit = $self->probe_satisfied( $pspec, $curr_abi, %opts ) ) {
                    $digest_by_name{$pkg_name} = $hit->digest // ( $hit->name . '@' . ( $hit->version // 'unknown' ) );
                    push @entries,
                        {
                        name         => $hit->name,
                        version      => $hit->version,
                        kind         => $hit->kind,
                        provider     => $hit->provider,
                        source       => $hit->source,
                        abi          => $curr_abi,
                        abi_key      => $hit->abi_key // $store->abi_key( $curr_abi, $hit->kind ),
                        digest       => $hit->digest,
                        recipe_hash  => $hit->recipe_hash,
                        options      => $hit->options,
                        dependencies => [ $hit->dependencies ],
                        dep_names    => [],
                        tools        => [],
                        is_tool      => $is_tool ? true : false,
                        is_root      => $is_root ? true : false
                        };
                    next;
                }
            }
            my $res         = $res_map->{$pkg_name} // die "Cannot plan non-recipe dependency '$pkg_name' for '" . $spec->to_string . "'\n";
            my $rec         = $res->recipe;
            my @dep_names   = map { $_->name } grep { !$is_tool_map->{ $_->name } } $res->requires;
            my @dep_digests = map { $digest_by_name{$_} } @dep_names;
            my %tool_seen;
            my @tool_names = grep { !$tool_seen{$_}++ }
                ( ( map { $_->name } grep { $is_tool_map->{ $_->name } } $res->requires ), ( map { $_->name } $res->requires_tool ) );
            my $digest = $store->compute_digest(
                name         => $rec->name,
                version      => $res->version,
                kind         => $rec->kind,
                recipe_hash  => $rec->recipe_hash,
                abi          => $res->abi,
                options      => $res->options,
                dependencies => \@dep_digests
            );
            $digest_by_name{$pkg_name} = $digest;
            my $src = $res->source // {};
            push @entries,
                {
                name          => $rec->name,
                version       => $res->version,
                kind          => $rec->kind,
                provider      => ( $p_id eq 'dist' ? 'dist' : 'recipe' ),
                source        => 'sandbox',
                abi           => $res->abi,
                abi_key       => $store->abi_key( $res->abi, $rec->kind ),
                digest        => $digest,
                recipe_hash   => $rec->recipe_hash,
                source_url    => $src->{url},
                source_sha256 => $src->{sha256},
                options       => $res->options,
                dependencies  => \@dep_digests,
                dep_names     => \@dep_names,
                tools         => \@tool_names,
                is_tool       => $is_tool ? true : false,
                is_root       => $is_root ? true : false
                };
        }
        return ( request => { spec => $spec->to_string, target => "$abi->{os}-$abi->{arch}-$abi->{crt}-$abi->{linkage}" }, entries => \@entries );
    }

    method depgraph ( $spec_target, %opts ) {
        my %plan = $self->plan( $spec_target, %opts, include_tools => true, from_recipes => true );
        my %adj;
        my %info_by_name;
        for my $e ( $plan{entries}->@* ) {
            my $n = $e->{name};
            $info_by_name{$n} = $e;
            $adj{$n} //= [];
            for my $dn ( ( $e->{dep_names} // [] )->@* ) {
                push $adj{$n}->@*, { name => $dn, is_tool => false } unless grep { $_->{name} eq $dn } $adj{$n}->@*;
            }
            for my $tn ( ( $e->{tools} // [] )->@* ) {
                push $adj{$n}->@*, { name => $tn, is_tool => true } unless grep { $_->{name} eq $tn } $adj{$n}->@*;
            }
        }
        my $root_name = ( to_spec( $spec_target, %opts ) )->name;
        return { root => $root_name, graph => \%adj, nodes => \%info_by_name };
    }

    method _resolve_sandbox_fallback ( $spec, $abi, $host_abi, %opts ) {
        for my $pid ( $sandbox_providers->@* ) {
            next if $pid eq 'recipe';
            my $p;
            my $loaded = true;
            try { $p = $self->get_provider($pid) } catch ($e) {
                $loaded = false
            };
            next unless $loaded && defined $p;
            next if $p->is_system_mutating;    # never implicitly mutate host OS
            next unless $p->available;
            next if ( $abi->{os} ne $host_abi->{os} || $abi->{arch} ne $host_abi->{arch} ) && !$p->supports_cross;
            if ( my $info = $p->info( $spec, abi => $abi ) ) {
                return $p->install( $spec, abi => $abi );
            }
        }
        die "Package '" . $spec->to_string . "' could not be resolved (checked store, host probe, recipes, and sandbox providers)\n";
    }

    method search ( $queries, %opts ) {
        my @qlist = ref($queries) eq 'ARRAY' ? $queries->@* : ($queries);
        @qlist = ('*') unless @qlist;
        my @groups;
        for my $raw_q (@qlist) {
            if ( $raw_q =~ /\A([A-Za-z_][A-Za-z0-9_-]*)::(.+)\z/ ) {
                my ( $pid, $sub_q ) = ( lc($1), $2 );
                if ( $pid eq 'recipe' ) {
                    push @groups, { query => $raw_q, results => [ $repo->search_details($sub_q) ] };
                    next;
                }
                my $p = $self->get_provider($pid);
                die "Provider '$pid' is not available on this system\n" unless $p->available;
                push @groups, { query => $raw_q, results => [ $p->search( $sub_q, %opts ) ] };
                next;
            }
            my @hits = $repo->search_details($raw_q);
            if ( ( $opts{all} || !@hits ) && !$repo->offline ) {
                for my $pid ( $sandbox_providers->@* ) {
                    next if $pid eq 'recipe';
                    my $p;
                    my $ok = true;
                    try { $p = $self->get_provider($pid) } catch ($e) {
                        $ok = false
                    };
                    next unless $ok && defined $p && $p->available;
                    push @hits, $p->search( $raw_q, %opts );
                }
            }
            push @groups, { query => $raw_q, results => \@hits };
        }
        return @groups;
    }
}
