use v5.40;
use experimental qw(class builtin);

class Exotic::Lockfile {
    use builtin        qw(is_bool);
    use File::Basename qw(dirname);
    use File::Path     qw(make_path);
    use JSON::PP       ();
    use Exotic::Spec   ();
    use Exotic::Store  ();

    field $schema_version :param :reader = 1;
    field $requests       :param         = [];
    field $entries        :param         = [];

    my sub json_codec () {
        return JSON::PP->new->utf8(1)->canonical(1)->core_bools(1)->pretty(1)->indent_length(2);
    }

    my sub entry_key ($e) {
        return join('|', $e->{name} // '', $e->{abi_key} // '', $e->{version} // '', $e->{digest} // '');
    }

    my sub request_key ($r) {
        return ($r->{target} // '') . "\0" . ($r->{spec} // '');
    }

    my sub exact_spec_for_entry ($e) {
        my $prov = ($e->{provider} && ($e->{provider} eq 'recipe' || $e->{provider} eq 'dist'))
            ? $e->{provider}
            : undef;

        my (%opts, @with, @without);
        if (ref($e->{options}) eq 'HASH') {
            for my ($k, $v) ($e->{options}->%*) {
                next unless defined $v;
                if (is_bool($v)) {
                    push @with,    $k if  $v;
                    push @without, $k if !$v;
                }
                else {
                    $opts{$k} = $v;
                }
            }
        }

        return Exotic::Spec->new(
            provider => $prov,
            name     => $e->{name},
            version  => (defined $e->{version} ? '=' . $e->{version} : undef),
        )->with_overrides(
            with    => \@with,
            without => \@without,
            opts    => \%opts,
        );
    }

    ADJUST {
        die "Unsupported lockfile schema_version '$schema_version'\n"
            unless defined $schema_version && $schema_version =~ /\A\d+\z/ && $schema_version >= 1;
        $requests = [ map { +{ $_->%* } } $requests->@* ];
        $entries  = [ sort { entry_key($a) cmp entry_key($b) } map { +{ $_->%* } } $entries->@* ];
    }

    method requests () { map { +{ $_->%* } } $requests->@* }
    method entries  () { map { +{ $_->%* } } $entries->@* }

    method digests () {
        my %seen;
        return grep { defined($_) && $_ ne '' && !$seen{$_}++ } map { $_->{digest} } $entries->@*;
    }

    method to_hash () {
        return {
            schema_version => int($schema_version),
            requests       => [ $requests->@* ],
            entries        => [ $entries->@* ],
        };
    }

    method to_json () {
        return json_codec()->encode($self->to_hash);
    }

    method write_file ($path = 'exotic.lock') {
        my $dir = dirname($path);
        make_path($dir) unless -d $dir;

        my $tmp = "$path.tmp.$$";
        open my $fh, '>:raw', $tmp or die "Failed to write lockfile '$tmp': $!\n";
        print {$fh} $self->to_json;
        close $fh or die "Failed to close lockfile '$tmp': $!\n";

        rename $tmp, $path or do {
            my $err = $!;
            unlink $tmp;
            die "Failed to commit lockfile '$path': $err\n";
        };
        return $path;
    }

    sub from_json ($class, $bytes) {
        my $data = json_codec()->decode($bytes);
        die "Invalid lockfile JSON\n" unless ref($data) eq 'HASH';
        return $class->new(
            schema_version => $data->{schema_version} // 1,
            requests       => $data->{requests}       // [],
            entries        => $data->{entries}        // [],
        );
    }

    sub read_file ($class, $path = 'exotic.lock') {
        open my $fh, '<:raw', $path or die "Cannot read lockfile '$path': $!\n";
        local $/;
        my $bytes = <$fh> // '';
        close $fh;
        return $class->from_json($bytes);
    }

    sub generate ($class, $resolver, $specs_aref, %opts) {
        my @reqs;
        my %by_key;

        if ($opts{merge} && defined $opts{existing}) {
            my $prev = $opts{existing};
            for my $r ($prev->requests) {
                push @reqs, $r;
            }
            for my $e ($prev->entries) {
                $by_key{ entry_key($e) } = $e;
            }
        }

        my %req_seen = map { request_key($_) => true } @reqs;

        for my $spec ($specs_aref->@*) {
            my %plan = $resolver->plan($spec, %opts);
            my $rq   = $plan{request};
            if (!$req_seen{ request_key($rq) }++) {
                push @reqs, $rq;
            }
            for my $e ($plan{entries}->@*) {
                my $k = entry_key($e);
                if (exists $by_key{$k}) {
                    $by_key{$k}{is_root} = true if $e->{is_root};
                }
                else {
                    $by_key{$k} = $e;
                }
            }
        }

        @reqs = sort { request_key($a) cmp request_key($b) } @reqs;
        return $class->new(
            schema_version => 1,
            requests       => \@reqs,
            entries        => [ values %by_key ],
        );
    }

    method install ($resolver, %opts) {
        my $strict   = $opts{strict}   // true;
        my $host_abi = $opts{host_abi} // Exotic::Store->detect_abi;
        my $abi      = defined $opts{target}
            ? Exotic::Store->parse_target($opts{target})
            : ($opts{abi} // Exotic::Store->detect_abi);

        my $store = $resolver->store;
        my $repo  = $resolver->repo;

        my @matching = grep {
            my $ea = $_->{abi} // {};
            ($ea->{os}      // '') eq $abi->{os}
         && ($ea->{arch}    // '') eq $abi->{arch}
         && ($ea->{crt}     // '') eq $abi->{crt}
         && ($ea->{linkage} // '') eq $abi->{linkage}
        } $entries->@*;

        die "No locked entries for target '$abi->{os}-$abi->{arch}-$abi->{crt}-$abi->{linkage}'\n"
            unless @matching;

        # Index by digest so dependency order resolves cleanly
        my %by_digest = map { defined($_->{digest}) ? ($_->{digest} => $_) : () } @matching;
        my %built;

        my $install_entry;
        $install_entry = sub ($e) {
            my $d = $e->{digest};
            return $built{$d} if defined($d) && exists $built{$d};

            # Check recipe_hash integrity in strict mode before building
            if ($strict && $e->{source} eq 'sandbox' && defined $e->{recipe_hash} && $e->{recipe_hash} ne '') {
                my $rec = ($e->{provider} // '') eq 'dist'
                    ? $repo->load_from_dirs($e->{name}, $resolver->_resolve_dist_dirs(%opts))
                    : $repo->load($e->{name});
                if ($rec && ($rec->recipe_hash // '') ne $e->{recipe_hash}) {
                    die "Lockfile mismatch for '$e->{name}\@$e->{version}': recipe_hash changed "
                        . "(locked $e->{recipe_hash}, current " . ($rec->recipe_hash // 'none') . ")\n";
                }
            }

            # Fast path: exact digest already present in store
            if (defined($d) && (my $cached = $store->find_by_digest($d))) {
                $store->add_root($cached) if $e->{is_root};
                return $built{$d} = $cached;
            }

            for my $dep_d (($e->{dependencies} // [])->@*) {
                if (exists $by_digest{$dep_d}) {
                    $install_entry->($by_digest{$dep_d});
                }
            }

            my $exact_spec = exact_spec_for_entry($e);
            my $r = $resolver->resolve($exact_spec,
                %opts,
                abi      => $e->{abi},
                host_abi => $host_abi,
                pin      => ($e->{is_root} ? true : false),
            );

            if ($strict && defined($d) && defined($r->digest)) {
                # Root resolve returns combined closure receipt; compare primary store slot
                my $slot = $store->find_by_digest($d);
                die "Locked digest '$d' for '$e->{name}\@$e->{version}' was not produced\n"
                    unless defined $slot;
            }

            $built{$d} = $r if defined $d;
            return $r;
        };

        my @roots;
        for my $e (@matching) {
            my $r = $install_entry->($e);
            push @roots, $r if $e->{is_root};
        }
        return @roots;
    }
}
