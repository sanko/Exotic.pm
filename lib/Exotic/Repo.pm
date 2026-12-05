use v5.40;
use experimental qw[class builtin];

class Exotic::Repo {
    use Config         qw[%Config];
    use File::Basename qw[basename];
    use File::Path     qw[make_path remove_tree];
    use File::Spec     ();
    use HTTP::Tiny     ();
    use JSON::PP       ();
    use Exotic::Recipe ();
    #
    my $DEFAULT_REPO_URL = 'https://github.com/sanko/exotic-recipes.git';
    my $DEFAULT_RAW_URL  = 'https://raw.githubusercontent.com/sanko/exotic-recipes/main/recipes';
    #
    field $cache_dir         : param : reader = undef;
    field $local_dirs        : param = undef;
    field $repos             : param = undef;
    field $use_default_paths : param = true;
    field $auto_sync         : param = false;
    field $offline           : param :reader= undef;
    field $lib_shard         : param = false;
    field $http_client       : param = undef;
    field $git_bin           : param = undef;
    #
    my sub default_cache_dir () {
        return $ENV{EXOTIC_CACHE} if defined $ENV{EXOTIC_CACHE} && $ENV{EXOTIC_CACHE} ne '';
        #
        if ( $^O eq 'MSWin32' ) {
            my $base = $ENV{LOCALAPPDATA} // $ENV{USERPROFILE};
            return
                defined($base) &&
                $base ne '' ? File::Spec->catdir( $base, 'exotic', 'cache' ) : File::Spec->catdir( File::Spec->tmpdir, 'exotic', 'cache' );
        }
        #
        my $xdg = $ENV{XDG_CACHE_HOME};
        #
        return File::Spec->catdir( $xdg, 'exotic' ) if defined $xdg && $xdg ne '';
        #
        return
            defined( $ENV{HOME} ) &&
            $ENV{HOME} ne '' ? File::Spec->catdir( $ENV{HOME}, '.cache', 'exotic' ) : File::Spec->catdir( File::Spec->tmpdir, 'exotic', 'cache' );
    }
    my sub find_bin ($bin) {
        my $sep  = $^O eq 'MSWin32' ? ';' : ':';
        my @exts = ('');
        if ( $^O eq 'MSWin32' && $bin !~ /\.[A-Za-z0-9]+\z/ ) {
            my $pathext = $ENV{PATHEXT} // '.COM;.EXE;.BAT;.CMD';
            @exts = ( '', split /;/, $pathext );
        }
        #
        for my $dir ( split /\Q$sep\E/, ( $ENV{PATH} // '' ) ) {
            next unless defined $dir && $dir ne '';
            for my $ext (@exts) {
                my $p = File::Spec->catfile( $dir, "$bin$ext" );
                return $p if -f $p && !-d $p && ( -x $p || ( $^O eq 'MSWin32' && $ext ne '' ) );
            }
        }
        return undef;
    }
    my sub safe_repo_name ($name) {
        die "Repository name must be non-empty\n" unless defined $name && $name =~ /\S/;
        my $clean = trim($name);
        die "Invalid repository name '$name'\n" unless $clean =~ /\A[A-Za-z0-9._-]+\z/;
        return $clean;
    }
    my sub validate_pkg_name ($pkg) {
        return false unless defined $pkg && $pkg =~ /\S/;
        return false if $pkg eq '.' || $pkg eq '..' || $pkg =~ m{[/\\]|\.\.};
        return true;
    }
    my sub run_quiet (@cmd) {
        open my $old_out, '>&', \*STDOUT;
        open my $old_err, '>&', \*STDERR;
        open STDOUT,      '>',  File::Spec->devnull;
        open STDERR,      '>',  File::Spec->devnull;
        my $rc = system(@cmd);
        open STDOUT, '>&', $old_out if $old_out;
        open STDERR, '>&', $old_err if $old_err;
        return $rc == 0;
    }
    my sub json_codec () {
        state $j //= JSON::PP->new->utf8(1)->canonical(1)->pretty(1)->indent_length(2);
        return $j;
    }
    ADJUST {
        $cache_dir = File::Spec->canonpath( $cache_dir // default_cache_dir() );
        $offline //= ( $ENV{EXOTIC_OFFLINE} ? true : false );
        $git_bin = find_bin('git') unless defined $git_bin;
        $git_bin = undef if defined($git_bin) && $git_bin eq '';
        #
        if ( !defined $local_dirs ) {
            my @dirs;
            if ($use_default_paths) {
                my $sep = $^O eq 'MSWin32' ? ';' : ':';
                push @dirs, split( /\Q$sep\E/, $ENV{EXOTIC_RECIPES} ) if defined $ENV{EXOTIC_RECIPES} && $ENV{EXOTIC_RECIPES} ne '';
                push @dirs, './recipes';
            }
            $local_dirs = \@dirs;
        }
        else {
            $local_dirs = [ $local_dirs->@* ];
        }
        #
        if ( defined $repos ) {
            $repos = [ map { +{ $_->%* } } $repos->@* ];
        }
        elsif ( -f $self->repos_config_path ) {
            $repos = [];
            $self->load_repos;
        }
        elsif ($use_default_paths) {
            $repos = [
                {   name    => 'default',
                    url     => $ENV{EXOTIC_REPO_URL}    // $DEFAULT_REPO_URL,
                    branch  => $ENV{EXOTIC_REPO_BRANCH} // 'main',
                    rev     => $ENV{EXOTIC_REPO_REV},
                    raw_url => $ENV{EXOTIC_RAW_URL} // $DEFAULT_RAW_URL
                }
            ];
        }
        else {
            $repos = [];
        }
    }
    method repos_config_path () { File::Spec->catfile( $cache_dir, 'repos.json' ) }
    method repo_dir      ($name) { File::Spec->catdir( $cache_dir, 'repos', safe_repo_name($name) ) }
    method raw_cache_dir ($name) { File::Spec->catdir( $cache_dir, 'raw',   safe_repo_name($name) ) }

    method shard_for ($pkg) {
        die "Invalid package name for recipe lookup: '" . ( $pkg // '' ) . "'\n" unless validate_pkg_name($pkg);
        my $lower = lc($pkg);
        return 'lib' if $lib_shard && $lower =~ /\Alib[a-z0-9]/;
        return $1    if $lower               =~ /\A([a-z0-9])/;
        return '_';
    }

    method local_dirs () {
        grep { defined($_) && $_ ne '' && -d $_ } $local_dirs->@*;
    }

    method list_repos () {
        map { +{ $_->%* } } $repos->@*;
    }

    method add_repo (%spec) {
        my $name = safe_repo_name( $spec{name} );
        die "Repository '$name' requires 'url' or 'raw_url'\n" unless defined( $spec{url} ) || defined( $spec{raw_url} );
        #
        my $entry = { name => $name, url => $spec{url}, branch => $spec{branch} // 'main', rev => $spec{rev}, raw_url => $spec{raw_url} };
        #
        $repos = [ grep { $_->{name} ne $name } $repos->@* ];
        if ( $spec{prepend} ) {
            unshift $repos->@*, $entry;
        }
        else {
            push $repos->@*, $entry;
        }
        return $entry;
    }

    method remove_repo ($name) {
        my $clean  = safe_repo_name($name);
        my $before = scalar( $repos->@* );
        $repos = [ grep { $_->{name} ne $clean } $repos->@* ];
        my $dir = $self->repo_dir($clean);
        remove_tree($dir) if -d $dir;
        return scalar( $repos->@* ) < $before;
    }

    method save_repos () {
        my $cfg = $self->repos_config_path;
        make_path($cache_dir) unless -d $cache_dir;
        open my $fh, '>:raw', $cfg or die "Cannot write '$cfg': $!\n";
        print {$fh} json_codec()->encode( { repos => $repos } );
        close $fh;
        return $cfg;
    }

    method load_repos () {
        my $cfg = $self->repos_config_path;
        return () unless -f $cfg;
        open my $fh, '<:raw', $cfg or die "Cannot read '$cfg': $!\n";
        local $/;
        my $bytes = <$fh> // '';
        close $fh;
        my $data = json_codec()->decode($bytes);
        $repos = [ map { +{ $_->%* } } ( $data->{repos} // [] )->@* ];
        return $self->list_repos;
    }

    method sync_repo ( $repo, %opts ) {
        my $entry = ref($repo) eq 'HASH' ? $repo : ( grep { $_->{name} eq $repo } $repos->@* )[0] // die "Unknown repository '$repo'\n";
        #
        return undef                                                            unless defined $entry->{url};
        die "Cannot sync repository '$entry->{name}': 'git' is not available\n" unless defined $git_bin && $git_bin ne '';
        #
        my $dir = $self->repo_dir( $entry->{name} );
        if ( !-d File::Spec->catdir( $dir, '.git' ) ) {
            return undef if $offline || $opts{offline};
            make_path( File::Spec->catdir( $cache_dir, 'repos' ) );
            #
            my @clone = ( $git_bin, 'clone', '--quiet', '--depth=1' );
            push @clone, '--branch',    $entry->{branch} if defined $entry->{branch} && !defined $entry->{rev};
            push @clone, $entry->{url}, $dir;
            #
            run_quiet(@clone) or die "git clone failed for repository '$entry->{name}' ($entry->{url})\n";
        }
        elsif ( $opts{update} && !$offline && !$opts{offline} ) {
            run_quiet( $git_bin, '-C', $dir, 'pull', '--quiet', '--ff-only' ) or die "git pull failed for repository '$entry->{name}'\n";
        }
        #
        if ( defined $entry->{rev} && !$offline && !$opts{offline} ) {
            run_quiet( $git_bin, '-C', $dir, 'fetch', '--quiet', '--depth=1', 'origin', $entry->{rev} );
            run_quiet( $git_bin, '-C', $dir, 'checkout', '--quiet', $entry->{rev} ) or
                die "git checkout failed for rev '$entry->{rev}' in '$entry->{name}'\n";
        }
        #
        return $dir;
    }

    method update (%opts) {
        die "Cannot update repositories in offline mode\n" if $offline;
        my @synced;
        for my $entry ( $repos->@* ) {
            next unless defined $entry->{url};
            push @synced, $self->sync_repo( $entry, %opts, update => true );
        }
        return @synced;
    }

    method _repo_recipe_roots (%opts) {
        my @roots;
        for my $entry ( $repos->@* ) {
            my $dir = $self->repo_dir( $entry->{name} );
            if ( !-d File::Spec->catdir( $dir, '.git' ) ) {
                if ( ( $opts{auto_sync} // $auto_sync ) && !$offline && defined($git_bin) && defined( $entry->{url} ) ) {
                    try { $self->sync_repo($entry) } catch ($e) {
                        warn $e
                    }
                }
            }
            next unless -d $dir;
            my $sub_recipes = File::Spec->catdir( $dir, 'recipes' );
            push @roots, ( -d $sub_recipes ? $sub_recipes : $dir );
        }
        return @roots;
    }

    method _fetch_raw_recipe ( $pkg, $shard ) {
        return undef if $offline;
        #
        my $client = $http_client //= HTTP::Tiny->new( verify_SSL => 1, timeout => 15 );
        for my $entry ( $repos->@* ) {
            next unless defined $entry->{raw_url} && $entry->{raw_url} ne '';
            ( my $base = $entry->{raw_url} ) =~ s{/+\z}{};
            #
            for my $ext (qw(pl pm)) {
                my $url = "$base/$shard/$pkg.$ext";
                my $res = $client->get($url);
                next unless $res->{success} && defined $res->{content};
                #
                my $dest_dir = File::Spec->catdir( $self->raw_cache_dir( $entry->{name} ), $shard );
                make_path($dest_dir) unless -d $dest_dir;
                my $dest = File::Spec->catfile( $dest_dir, "$pkg.$ext" );
                open my $fh, '>:raw', $dest or die "Cannot write raw cache '$dest': $!\n";
                print {$fh} $res->{content};
                close $fh;
                return $dest;
            }
        }
        return undef;
    }

    method find_recipe_file ( $pkg, %opts ) {
        return undef unless validate_pkg_name($pkg);
        my $shard = $self->shard_for($pkg);

        # Local override directories (sharded first, then flat)
        for my $dir ( $self->local_dirs ) {
            for my $ext (qw(pl pm)) {
                for my $path ( File::Spec->catfile( $dir, $shard, "$pkg.$ext" ), File::Spec->catfile( $dir, "$pkg.$ext" ) ) {
                    return $path if -f $path;
                }
            }
        }

        # Cached / synced Git repositories
        for my $root ( $self->_repo_recipe_roots(%opts) ) {
            for my $ext (qw(pl pm)) {
                my $path = File::Spec->catfile( $root, $shard, "$pkg.$ext" );
                return $path if -f $path;
            }
        }

        # Raw HTTPS fallback (when git is unavailable or raw_url is preferred)
        return $self->_fetch_raw_recipe( $pkg, $shard ) if $opts{fetch_raw} // ( !defined($git_bin) || $opts{allow_raw_fallback} );
        return undef;
    }

    method load ( $pkg, %opts ) {
        my $file = $self->find_recipe_file( $pkg, %opts ) // return undef;
        return Exotic::Recipe->load_file( $file, reload => ( $opts{reload} // false ) );
    }

    method load_from_dirs ( $pkg, @dirs ) {
        return undef unless validate_pkg_name($pkg);
        my $shard = $self->shard_for($pkg);
        #
        for my $dir (@dirs) {
            next unless defined $dir && $dir ne '' && -d $dir;
            for my $ext (qw(pl pm)) {
                for my $path ( File::Spec->catfile( $dir, $shard, "$pkg.$ext" ), File::Spec->catfile( $dir, "$pkg.$ext" ) ) {
                    return Exotic::Recipe->load_file($path) if -f $path;
                }
            }
        }
        return undef;
    }

    method list_names (%opts) {
        my %seen;
        #
        my sub scan_dir ($base) {
            return unless defined $base && -d $base;
            opendir my $dh, $base or return;
            my @entries = grep { $_ ne '.' && $_ ne '..' && $_ ne '.git' } readdir $dh;
            closedir $dh;
            #
            for my $e (@entries) {
                my $full = File::Spec->catdir( $base, $e );
                if ( -f $full && $e =~ /\A(.+)\.(?:pl|pm)\z/ ) {
                    $seen{$1} = true;
                }
                elsif ( -d $full ) {
                    opendir my $sdh, $full or next;
                    for my $sub ( readdir $sdh ) {
                        next if $sub eq '.' || $sub eq '..';
                        if ( $sub =~ /\A(.+)\.(?:pl|pm)\z/ && -f File::Spec->catfile( $full, $sub ) ) {
                            $seen{$1} = true;
                        }
                    }
                    closedir $sdh;
                }
            }
        }
        #
        scan_dir($_) for $self->local_dirs;
        scan_dir($_) for $self->_repo_recipe_roots(%opts);
        return sort keys %seen;
    }

    my sub compile_search_re ($pattern) {
            return $pattern if ref($pattern) eq 'Regexp';
            my $s = $pattern // '';
            return qr// if $s eq '';
            if ($s =~ /[*?]/) {
                my $re = '';
                for my $ch (split //, $s) {
                    if    ($ch eq '*') { $re .= '.*' }
                    elsif ($ch eq '?') { $re .= '.' }
                    else               { $re .= quotemeta($ch) }
                }
                return qr/\A$re\z/i;
            }
            return qr/\Q$s\E/i;
        }

        method search ($pattern, %opts) {
            my $re = compile_search_re($pattern);
            return grep { $_ =~ $re } $self->list_names(%opts);
        }

        method search_details ($pattern, %opts) {
            my @names = $self->search($pattern, %opts);
            my @out;
            for my $name (@names) {
                my $rec;
                my $ok = true;
                try { $rec = $self->load($name) } catch ($e) { $ok = false };
    #
                if ($ok && defined $rec) {
                    my @vers = $rec->declared_versions;
                    my $latest;
                    if (@vers) {
                        my @parsed = map { Exotic::Version->parse($_) } @vers;
                        my @stable = grep { !$_->is_prerelease } @parsed;
                        my @pool   = @stable ? @stable : @parsed;
                        $latest = (sort { Exotic::Version::compare($b, $a) } @pool)[0]->raw;
                    }
                    push @out, {
                        name        => $rec->name // $name,
                        version     => $latest,
                        description => $rec->description,
                        homepage    => $rec->homepage,
                        provider    => 'recipe',
                        repo        => 'local',
                    };
                }
                else {
                    push @out, {
                        name        => $name,
                        version     => undef,
                        description => undef,
                        provider    => 'recipe',
                        repo        => 'local',
                    };
                }
            }
            return @out;
        }
}
#
1;
