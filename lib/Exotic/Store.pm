use v5.40;
use experimental qw(class builtin);

class Exotic::Store {
    use Config          qw(%Config);
    use Digest::SHA     qw(sha256_hex);
    use File::Basename  qw(dirname);
    use File::Path      qw(make_path remove_tree);
    use File::Spec      ();
    use JSON::PP        ();
    use Exotic::Receipt ();
    use Exotic::Version ();
    use Archive::Tar    ();
    #
    my $SHORT_DIGEST_LEN = 8;
    my $BUILD_SEQ        = 0;
    field $root : param : reader = undef;
    my sub default_store_root () {
        return $ENV{EXOTIC_STORE} if defined $ENV{EXOTIC_STORE} && $ENV{EXOTIC_STORE} ne '';
        if ( $^O eq 'MSWin32' ) {
            my $base = $ENV{LOCALAPPDATA} // $ENV{USERPROFILE};
            return
                defined($base) &&
                $base ne '' ? File::Spec->catdir( $base, 'exotic', 'store' ) : File::Spec->catdir( File::Spec->tmpdir, 'exotic', 'store' );
        }
        my $xdg = $ENV{XDG_DATA_HOME};
        if ( defined $xdg && $xdg ne '' ) {
            return File::Spec->catdir( $xdg, 'exotic', 'store' );
        }
        return
            defined( $ENV{HOME} ) &&
            $ENV{HOME} ne '' ? File::Spec->catdir( $ENV{HOME}, '.local', 'share', 'exotic', 'store' ) :
            File::Spec->catdir( File::Spec->tmpdir, 'exotic', 'store' );
    }
    my sub sanitize_segment ( $str, $label = 'segment' ) {
        die "Store path $label must be non-empty\n" unless defined $str && $str =~ /\S/;
        my $clean = trim($str);
        die "Unsafe store path $label '$str'\n" if $clean eq '.' || $clean eq '..' || $clean =~ m{(?:\A|[\\/])\.\.(?:[\\/]|\z)};
        $clean                                                                               =~ s{[\\/]+}{__}g;
        $clean                                                                               =~ s{[^A-Za-z0-9._\@+-]}{_}g;
        $clean                                                                               =~ s/\A\.+/\_/;
        $clean                                                                               =~ s/\.+\z/\_/;
        die "Unsafe store path $label '$str'\n" if $clean eq '';
        return $clean;
    }
    my sub canonical_json ($data) {
        return JSON::PP->new->utf8(1)->canonical(1)->core_bools(1)->encode($data);
    }
    my sub json_codec () {
        return JSON::PP->new->utf8(1)->canonical(1)->core_bools(1)->pretty(1)->indent_length(2);
    }
    my sub normalize_dep_digests ($deps) {
        return []                                 unless defined $deps;
        die "dependencies must be an ARRAY ref\n" unless ref($deps) eq 'ARRAY';
        my @out;
        for my $d ( $deps->@* ) {
            if ( $d isa Exotic::Receipt ) {
                push @out, $d->digest // ( $d->name . '@' . ( $d->version // 'unknown' ) );
            }
            elsif ( ref($d) eq 'HASH' ) {
                push @out, $d->{digest} // ( ( $d->{name} // '' ) . '@' . ( $d->{version} // '' ) );
            }
            else {
                push @out, "$d";
            }
        }
        return [ sort @out ];
    }
    my sub dir_size_bytes ($dir) {
        return 0 unless defined $dir && -d $dir;
        my $total = 0;
        my @stack = ($dir);
        while ( my $cur = shift @stack ) {
            opendir my $dh, $cur or next;
            my @entries = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
            closedir $dh;
            for my $e (@entries) {
                my $p = File::Spec->catfile( $cur, $e );
                if ( -l $p ) {
                    $total += ( lstat($p) )[7] // 0;
                }
                elsif ( -d $p ) {
                    push @stack, $p;
                }
                elsif ( -f $p ) {
                    $total += ( -s $p ) // 0;
                }
            }
        }
        return $total;
    }
    my sub prune_empty_parents ( $slot_dir, $store_root ) {
        my $canon_root = File::Spec->canonpath($store_root);
        my $cur        = File::Spec->canonpath( dirname($slot_dir) );
        for ( 1 .. 2 ) {
            last if $cur eq $canon_root || !-d $cur;
            opendir my $dh, $cur or last;
            my @left = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
            closedir $dh;
            last if @left;
            rmdir $cur or last;
            $cur = File::Spec->canonpath( dirname($cur) );
        }
    }
    ADJUST {
        $root //= default_store_root();
        die "Store root must be a non-empty path\n" unless defined $root && $root =~ /\S/;
        $root = File::Spec->canonpath($root);
    }

    sub detect_abi ( $class_or_self, %ov ) {
        my $raw_os = $ov{os} // $^O;
        my $os     = lc($raw_os);
        $os = 'windows' if $os eq 'mswin32' || $os eq 'win32';
        $os = 'darwin'  if $os eq 'macos';
        my $raw_arch = $ov{arch} // $Config{archname};
        my $arch;
        if ( $raw_arch =~ /x86[_-]?64|amd64|x64/i ) {
            $arch = 'x86_64';
        }
        elsif ( $raw_arch =~ /aarch64|arm64/i ) {
            $arch = 'arm64';
        }
        elsif ( $raw_arch =~ /i[3-6]86|\bx86\b/i ) {
            $arch = 'x86';
        }
        elsif ( $raw_arch =~ /arm/i ) {
            $arch = 'arm';
        }
        else {
            $arch = lc($raw_arch);
            $arch =~ s/[^a-z0-9_]+/_/g;
        }
        my $crt = $ov{crt};
        if ( !defined $crt ) {
            if ( $os eq 'windows' ) {
                my $cc = $Config{ccname} // $Config{cc} // '';
                $crt = $cc =~ /\Acl(?:\.exe)?\z/i ? 'msvc' : 'mingw';
            }
            elsif ( $os eq 'darwin' ) {
                $crt = 'libsystem';
            }
            elsif ( $os eq 'linux' ) {
                $crt = ( $Config{libc} // '' ) =~ /musl/i ? 'musl' : 'gnu';
            }
            elsif ( $os eq 'android' ) {
                $crt = 'bionic';
            }
            elsif ( $os eq 'iphoneos' ) {
                $crt = 'libsystem';
            }
            elsif ( $os eq 'wasm' ) {
                $crt = 'emscripten';
            }
            else {
                $crt = 'system';
            }
        }
        my $linkage = $ov{linkage} // 'shared';
        my $abi     = { os => $os, arch => $arch, crt => lc($crt), linkage => lc($linkage) };
        $abi->{cxx_abi} = lc( $ov{cxx_abi} ) if defined $ov{cxx_abi};
        return $abi;
    }

    sub parse_target ( $class, $triple ) {
        die "Target triple must be a non-empty string\n" unless defined $triple && $triple =~ /\S/;
        my %found;
        my $norm = lc( trim($triple) );
        for my $tok ( split /-/, $norm ) {
            if ( $tok eq 'linux' ||
                $tok eq 'windows'  ||
                $tok eq 'win32'    ||
                $tok eq 'mswin32'  ||
                $tok eq 'darwin'   ||
                $tok eq 'macos'    ||
                $tok eq 'macosx'   ||
                $tok eq 'ios'      ||
                $tok eq 'iphoneos' ||
                $tok eq 'freebsd'  ||
                $tok eq 'openbsd'  ||
                $tok eq 'netbsd'   ||
                $tok eq 'android'  ||
                $tok eq 'wasm'     ||
                $tok eq 'emscripten' ) {
                $found{os}
                    = ( $tok eq 'macos' || $tok eq 'macosx' ) ? 'darwin' : ( $tok eq 'ios' ) ? 'iphoneos' : ( $tok eq 'emscripten' ) ? 'wasm' : $tok;
            }
            elsif ( $tok =~ /\A(?:x86_64|amd64|x64)\z/ ) {
                $found{arch} = 'x86_64';
            }
            elsif ( $tok =~ /\A(?:aarch64|arm64)\z/ ) {
                $found{arch} = 'arm64';
            }
            elsif ( $tok =~ /\A(?:i[3-6]86|x86)\z/ ) {
                $found{arch} = 'x86';
            }
            elsif ( $tok =~ /\A(?:wasm32|wasm64)\z/ ) {
                $found{arch} = $tok;
            }
            elsif ( $tok =~ /\Aarm/ ) {
                $found{arch} = 'arm';
            }
            elsif ( $tok =~ /\A(?:gnu|musl|msvc|mingw|bionic|libsystem|emscripten|wasi)\z/ ) {
                $found{crt} = $tok;
            }
            elsif ( $tok =~ /\A(?:shared|static)\z/ ) {
                $found{linkage} = $tok;
            }
        }
        $found{arch} = 'x86_64' if $norm =~ /x86[_-]64/;
        return $class->detect_abi(%found);
    }

    method abi_key ( $abi, $kind = 'library' ) {
        my $tag = "$abi->{os}-$abi->{arch}";
        if ( $kind eq 'header_only' ) {
            return "$tag-header";
        }
        elsif ( $kind eq 'binary' || $kind eq 'toolchain' ) {
            return "$tag-bin";
        }
        elsif ( $kind eq 'meta' ) {
            return "$tag-meta";
        }
        return "$tag-$abi->{linkage}";
    }

    method compute_digest (%args) {
        my $name    = $args{name}    // die "compute_digest requires 'name'\n";
        my $version = $args{version} // die "compute_digest requires 'version'\n";
        my $kind    = $args{kind}    // 'library';
        my $abi     = $args{abi}     // __CLASS__->detect_abi;
        my $options = $args{options} // {};
        die "options must be a HASH ref\n" unless ref($options) eq 'HASH';
        my $payload = {
            schema       => 1,
            name         => "$name",
            version      => "$version",
            kind         => "$kind",
            recipe_hash  => $args{recipe_hash} // '',
            abi          => $abi,
            options      => $options,
            dependencies => normalize_dep_digests( $args{dependencies} )
        };
        return sha256_hex( canonical_json($payload) );
    }

    method short_digest ($full_digest) {
        return substr( $full_digest, 0, $SHORT_DIGEST_LEN );
    }

    method slot_dir (%args) {
        my $name    = sanitize_segment( $args{name},    'package name' );
        my $version = sanitize_segment( $args{version}, 'version' );
        my $kind    = $args{kind}    // 'library';
        my $abi     = $args{abi}     // __CLASS__->detect_abi;
        my $abi_key = $args{abi_key} // $self->abi_key( $abi, $kind );
        my $digest  = $args{digest}  // $self->compute_digest(
            name         => $args{name},
            version      => $args{version},
            kind         => $kind,
            recipe_hash  => $args{recipe_hash},
            abi          => $abi,
            options      => $args{options},
            dependencies => $args{dependencies}
        );
        my $slot_tag = sanitize_segment( $abi_key, 'abi_key' ) . '-' . $self->short_digest($digest);
        return File::Spec->catdir( $root, $name, $version, $slot_tag );
    }

    method receipt_path ($slot_dir) {
        return File::Spec->catfile( $slot_dir, '.exotic', 'receipt.json' );
    }

    method work_root () {
        return File::Spec->catdir( $root, '.work' );
    }

    method roots_dir () {
        return File::Spec->catdir( $root, '.roots' );
    }

    method lookup (%args) {
        my $slot  = $self->slot_dir(%args);
        my $rpath = $self->receipt_path($slot);
        return undef unless -f $rpath;
        return Exotic::Receipt->read_file($rpath);
    }

    method has (%args) {
        my $slot = $self->slot_dir(%args);
        return -f $self->receipt_path($slot) ? true : false;
    }

    method add_root ($target) {
        my $receipt = $target isa Exotic::Receipt ? $target : $self->find_by_digest($target) // die "Cannot pin unknown digest '$target'\n";
        my $digest  = $receipt->digest                                                       // die "Cannot pin receipt without digest\n";
        my $rdir    = $self->roots_dir;
        make_path($rdir) unless -d $rdir;
        my $file = File::Spec->catfile( $rdir, "$digest.json" );
        my $data = { digest => $digest, name => $receipt->name, version => $receipt->version, abi_key => $receipt->abi_key, pinned_at => time() };
        open my $fh, '>:raw', $file or die "Cannot write GC root '$file': $!\n";
        print {$fh} json_codec()->encode($data);
        close $fh;
        return $file;
    }

    method list_roots () {
        my $rdir = $self->roots_dir;
        my @roots;
        return @roots unless -d $rdir;
        opendir my $dh, $rdir or return @roots;
        my @files = sort grep { /\.json\z/ && -f File::Spec->catfile( $rdir, $_ ) } readdir $dh;
        closedir $dh;
        my $codec = json_codec();
        for my $f (@files) {
            my $path = File::Spec->catfile( $rdir, $f );
            open my $fh, '<:raw', $path or next;
            local $/;
            my $bytes = <$fh> // '';
            close $fh;
            my $data;
            try { $data = $codec->decode($bytes) } catch ($e) {
                next
            };
            push @roots, $data if ref($data) eq 'HASH' && defined $data->{digest};
        }
        return @roots;
    }

    method remove_root ($target) {
        my $rdir = $self->roots_dir;
        return 0 unless -d $rdir;
        my $query = $target isa Exotic::Receipt ? ( $target->digest // '' ) : ( $target // '' );
        return 0 unless $query ne '';
        my $removed = 0;
        for my $rt ( $self->list_roots ) {
            my $match
                = ( $rt->{digest} eq $query ) ||
                ( index( lc( $rt->{digest} ), lc($query) ) == 0 && length($query) >= 6 ) ||
                ( ( $rt->{name} // '' ) eq $query );
            if ($match) {
                my $path = File::Spec->catfile( $rdir, "$rt->{digest}.json" );
                $removed++ if -f $path && unlink($path);
            }
        }
        return $removed;
    }

    method install (%args) {
        my $builder = delete $args{builder};
        my $force   = delete $args{force} // false;
        my $pin     = delete $args{pin}   // false;
        my $name    = $args{name}         // die "install requires 'name'\n";
        my $version = $args{version}      // die "install requires 'version'\n";
        my $kind    = $args{kind}         // 'library';
        my $abi     = $args{abi}          // __CLASS__->detect_abi;
        my $abi_key = $self->abi_key( $abi, $kind );
        my $options = $args{options} // {};
        my $digest  = $self->compute_digest(
            name         => $name,
            version      => $version,
            kind         => $kind,
            recipe_hash  => $args{recipe_hash},
            abi          => $abi,
            options      => $options,
            dependencies => $args{dependencies}
        );
        my $final_slot    = $self->slot_dir( name => $name, version => $version, kind => $kind, abi => $abi, abi_key => $abi_key, digest => $digest );
        my $final_receipt = $self->receipt_path($final_slot);

        if ( -f $final_receipt && !$force ) {
            my $existing = Exotic::Receipt->read_file($final_receipt);
            $self->add_root($existing) if $pin;
            return $existing;
        }
        die "install requires a 'builder' CODE ref when slot is not cached\n" unless ref($builder) eq 'CODE';
        my $work_base = $self->work_root;
        make_path($work_base) unless -d $work_base;
        $BUILD_SEQ++;
        my $stage_dir = File::Spec->catdir( $work_base, "stage-$$-$BUILD_SEQ" );
        my $trash     = File::Spec->catdir( $work_base, "trash-$$-$BUILD_SEQ" );
        make_path($stage_dir);

        if ( -e $final_slot ) {
            rename $final_slot, $trash or die "Failed to move old slot '$final_slot' out of the way: $!\n";
        }
        my $receipt;
        try {
            my $built  = $builder->( $stage_dir, $final_slot );
            my %r_args = $built isa Exotic::Receipt ? $built->to_hash->%* : ( ref($built) eq 'HASH' ? $built->%* : () );
            $r_args{name}    //= $name;
            $r_args{version} //= "$version";
            $r_args{kind}    //= $kind;
            $r_args{source} = 'sandbox';
            $r_args{provider} //= $args{provider} // 'recipe';
            $r_args{abi_key} = $abi_key;
            $r_args{digest}  = $digest;
            $r_args{recipe_hash} //= $args{recipe_hash};
            $r_args{prefix} = $final_slot;
            $r_args{options}      //= $options;
            $r_args{dependencies} //= normalize_dep_digests( $args{dependencies} );
            $receipt = Exotic::Receipt->new(%r_args);
            $receipt->write_file( $self->receipt_path($stage_dir) );
            my $parent = File::Spec->catdir( $root, sanitize_segment( $name, 'package name' ), sanitize_segment( $version, 'version' ) );
            make_path($parent) unless -d $parent;
            remove_tree($final_slot) if -e $final_slot;
            rename $stage_dir, $final_slot or die "Failed to commit '$stage_dir' to '$final_slot': $!\n";
            remove_tree($trash) if -e $trash;
        }
        catch ($err) {
            remove_tree($stage_dir)  if -d $stage_dir;
            remove_tree($final_slot) if -d $final_slot;
            rename $trash, $final_slot if -e $trash;
            die $err;
        }
        $self->add_root($receipt) if $pin;
        return $receipt;
    }

    method list (%filter) {
        my @receipts;
        return @receipts unless -d $root;
        opendir my $ndh, $root or die "Cannot read store '$root': $!\n";
        my @pkg_dirs = grep { $_ !~ /\A\./ } readdir $ndh;
        closedir $ndh;
        for my $pkg ( sort @pkg_dirs ) {
            my $pkg_path = File::Spec->catdir( $root, $pkg );
            next unless -d $pkg_path;
            opendir my $vdh, $pkg_path or next;
            my @ver_dirs = grep { $_ ne '.' && $_ ne '..' } readdir $vdh;
            closedir $vdh;
            for my $ver ( sort @ver_dirs ) {
                my $ver_path = File::Spec->catdir( $pkg_path, $ver );
                next unless -d $ver_path;
                opendir my $sdh, $ver_path or next;
                my @slots = grep { $_ ne '.' && $_ ne '..' } readdir $sdh;
                closedir $sdh;
                for my $slot ( sort @slots ) {
                    my $rfile = $self->receipt_path( File::Spec->catdir( $ver_path, $slot ) );
                    next unless -f $rfile;
                    my $r = Exotic::Receipt->read_file($rfile);
                    next if defined $filter{name}    && $r->name ne $filter{name};
                    next if defined $filter{version} && ( $r->version // '' ) ne $filter{version};
                    next if defined $filter{abi_key} && ( $r->abi_key // '' ) ne $filter{abi_key};
                    push @receipts, $r;
                }
            }
        }
        return @receipts;
    }

    method find_by_digest ($prefix) {
        die "Digest prefix must be non-empty\n" unless defined $prefix && $prefix =~ /\S/;
        my $lc_prefix = lc( trim($prefix) );
        my @matches   = grep { defined( $_->digest ) && index( lc( $_->digest ), $lc_prefix ) == 0 } $self->list;
        return undef unless @matches;
        die "Ambiguous digest prefix '$prefix' (" . scalar(@matches) . " matches)\n" if @matches > 1;
        return $matches[0];
    }

    method remove ($target) {
        my $digest;
        my $slot;
        if ( $target isa Exotic::Receipt ) {
            $slot   = $target->prefix;
            $digest = $target->digest;
        }
        else {
            $slot = $target;
        }
        die "No store path provided to remove\n" unless defined $slot && $slot ne '';
        $self->remove_root($digest) if defined $digest;
        my $removed = false;
        if ( -d $slot ) {
            remove_tree($slot);
            prune_empty_parents( $slot, $root );
            # Workaround for Windows file system caching:
            # After remove_tree, -d may still return true due to caching.
            if ($^O eq 'MSWin32') {
                for (1..200) {
                    last unless -d $slot;
                    select(undef, undef, undef, 0.05);
                }
            }
            $removed = true;
        }

        # Fallback: if slot directory wasn't found directly, try finding by digest
        elsif ( defined $digest ) {
            if ( my $match = $self->find_by_digest($digest) ) {
                if ( -d $match->prefix ) {
                    remove_tree( $match->prefix );
                    prune_empty_parents( $match->prefix, $root );
                    $removed = true;
                }
            }
        }
        return $removed;
    }

    method prune_work () {
        my $w = $self->work_root;
        return false unless -d $w;
        remove_tree($w);
        return true;
    }

    method gc (%opts) {
        my $dry_run             = $opts{dry_run}             // false;
        my $prune_work          = $opts{prune_work}          // true;
        my $keep_latest         = $opts{keep_latest}         // false;
        my $ignore_stored_roots = $opts{ignore_stored_roots} // false;
        my $extra_roots         = $opts{extra_roots}         // [];
        my @all                 = $self->list;
        my %by_digest           = map { defined( $_->digest ) ? ( $_->digest => $_ ) : () } @all;
        my @queue;

        if ( !$ignore_stored_roots ) {
            push @queue, map { $_->{digest} } $self->list_roots;
        }
        for my $er ( $extra_roots->@* ) {
            push @queue, ( $er isa Exotic::Receipt ? ( $er->digest // '' ) : "$er" );
        }
        if ($keep_latest) {
            my %by_group;
            for my $r (@all) {
                my $gk = $r->name . "\0" . ( $r->abi_key // '' );
                push $by_group{$gk}->@*, $r;
            }
            for my $gk ( keys %by_group ) {
                my ($best) = sort { Exotic::Version::compare( $b->version // '0', $a->version // '0' ) } $by_group{$gk}->@*;
                push @queue, $best->digest if defined $best && defined $best->digest;
            }
        }

        # Mark reachable slots transitively via Receipt->dependencies
        my %live;
        while ( my $d = shift @queue ) {
            next if !defined($d) || $d eq '' || $live{$d};
            my $r = $by_digest{$d} // next;
            $live{$d} = true;
            for my $dep ( $r->dependencies ) {
                push @queue, $dep if exists $by_digest{$dep} && !$live{$dep};
            }
        }
        my @removed;
        my $freed_bytes = 0;
        for my $r (@all) {
            my $d = $r->digest;
            next if defined($d) && $live{$d};
            my $bytes = dir_size_bytes( $r->prefix );
            $freed_bytes += $bytes;
            push @removed, { name => $r->name, version => $r->version, abi_key => $r->abi_key, digest => $d, prefix => $r->prefix, bytes => $bytes };
            $self->remove($r) unless $dry_run;
        }
        my $work_bytes = 0;
        if ( $prune_work && -d $self->work_root ) {
            $work_bytes = dir_size_bytes( $self->work_root );
            $freed_bytes += $work_bytes;
            $self->prune_work unless $dry_run;
        }
        return {
            dry_run       => $dry_run ? true : false,
            live_count    => scalar( keys %live ),
            removed       => \@removed,
            removed_count => scalar(@removed),
            work_bytes    => $work_bytes,
            freed_bytes   => $freed_bytes
        };
    }

    method export_slot ( $target, $dest_path ) {
        my $receipt = $target isa Exotic::Receipt ? $target : ( $self->find_by_digest($target) // ( $self->list( name => $target ) )[0] )
            // die "Cannot export: slot '$target' not found in store\n";
        my $slot_dir = $receipt->prefix;
        die "Cannot export: slot directory '$slot_dir' does not exist\n" unless defined $slot_dir && -d $slot_dir;
        my $canon_dest = File::Spec->canonpath($dest_path);
        my $parent     = dirname($canon_dest);
        make_path($parent) unless -d $parent;
        if ( $canon_dest =~ /\.(?:tar\.gz|tgz)\z/i ) {
            my $tar   = Archive::Tar->new;
            my @stack = ( [ '', $slot_dir ] );
            while ( my $pair = shift @stack ) {
                my ( $rel_base, $abs_dir ) = @$pair;
                opendir my $dh, $abs_dir or die "Cannot read '$abs_dir': $!\n";
                my @entries = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
                closedir $dh;
                for my $e (@entries) {
                    my $abs_p = File::Spec->catfile( $abs_dir, $e );
                    my $rel_p = ( $rel_base eq '' ) ? $e : "$rel_base/$e";
                    $rel_p =~ s{\\}{/}g;
                    if ( -l $abs_p && $^O ne 'MSWin32' ) {
                        my $link_target = readlink $abs_p;
                        $tar->add_data( $rel_p, '', { type => Archive::Tar::SYMLINK, linkname => $link_target } );
                    }
                    elsif ( -d $abs_p ) {
                        push @stack, [ $rel_p, $abs_p ];
                    }
                    elsif ( -f $abs_p ) {
                        open my $fh, '<:raw', $abs_p or die "Cannot read '$abs_p': $!\n";
                        local $/;
                        my $content = <$fh> // '';
                        close $fh;
                        my $mode = ( stat($abs_p) )[2] & 0777;
                        $tar->add_data( $rel_p, $content, { mode => $mode } );
                    }
                }
            }
            $tar->write( $canon_dest, Archive::Tar::COMPRESS_GZIP ) or
                die "Failed to write export tarball '$canon_dest': " . ( $tar->error // 'unknown error' ) . "\n";
        }
        else {
            make_path($canon_dest) unless -d $canon_dest;
            copy_tree( $slot_dir, $canon_dest );
        }
        return $canon_dest;
    }

    method import_slot ( $src_path, %opts ) {
        die "Import source must be specified\n" unless defined $src_path && $src_path =~ /\S/;
        my $canon_src = File::Spec->canonpath($src_path);
        die "Import source '$canon_src' does not exist\n" unless -e $canon_src;
        my $pin   = $opts{pin}   // true;
        my $force = $opts{force} // false;
        $BUILD_SEQ++;
        my $work_base = $self->work_root;
        make_path($work_base) unless -d $work_base;
        my $stage_dir = File::Spec->catdir( $work_base, "import-$$-$BUILD_SEQ" );
        make_path($stage_dir);
        try {
            if ( -d $canon_src ) {
                copy_tree( $canon_src, $stage_dir );
            }
            elsif ( $canon_src =~ /\.(?:tar\.gz|tgz)\z/i ) {
                my $tar = Archive::Tar->new;
                $tar->read($canon_src) or die "Failed to read import archive '$canon_src': " . ( $tar->error // 'unknown error' ) . "\n";
                $tar->setcwd($stage_dir);
                $tar->extract or die "Failed to extract import archive '$canon_src': " . ( $tar->error // 'unknown error' ) . "\n";
            }
            else {
                die "Unsupported import format for '$canon_src' (expected .tar.gz, .tgz, or directory)\n";
            }
            my $rfile = $self->receipt_path($stage_dir);
            die "Import archive '$canon_src' does not contain .exotic/receipt.json\n" unless -f $rfile;
            my $receipt_data = Exotic::Receipt->read_file($rfile)->to_hash;
            my $name         = $receipt_data->{name}    // die "Receipt missing name\n";
            my $version      = $receipt_data->{version} // die "Receipt missing version\n";
            my $kind         = $receipt_data->{kind}    // 'library';
            my $abi_key      = $receipt_data->{abi_key} // die "Receipt missing abi_key\n";
            my $digest       = $receipt_data->{digest}  // die "Receipt missing digest\n";
            my $slot_tag     = sanitize_segment( $abi_key, 'abi_key' ) . '-' . $self->short_digest($digest);
            my $final_slot   = File::Spec->catdir( $root, sanitize_segment( $name, 'name' ), sanitize_segment( $version, 'version' ), $slot_tag );

            if ( -d $final_slot && !$force ) {
                remove_tree($stage_dir);
                my $existing = Exotic::Receipt->read_file( $self->receipt_path($final_slot) );
                $self->add_root($existing) if $pin;
                return $existing;
            }

            # Relocate prefix paths inside the receipt to match the destination store slot
            my $old_pfx = $receipt_data->{prefix} // '';
            my sub rebase_pfx ($p) {
                return $p unless defined $p && $old_pfx ne '';
                if ( $p eq $old_pfx ) {
                    return $final_slot;
                }
                if ( index( $p, $old_pfx ) == 0 ) {
                    my $sub = substr( $p, length($old_pfx) );
                    $sub =~ s{\A[\\/]+}{};
                    return File::Spec->catdir( $final_slot, split( m{[\\/]}, $sub ) );
                }
                return $p;
            }
            $receipt_data->{prefix}            = $final_slot;
            $receipt_data->{bin_dirs}          = [ map { rebase_pfx($_) } ( $receipt_data->{bin_dirs}          // [] )->@* ];
            $receipt_data->{include_dirs}      = [ map { rebase_pfx($_) } ( $receipt_data->{include_dirs}      // [] )->@* ];
            $receipt_data->{lib_dirs}          = [ map { rebase_pfx($_) } ( $receipt_data->{lib_dirs}          // [] )->@* ];
            $receipt_data->{pkgconfig_dirs}    = [ map { rebase_pfx($_) } ( $receipt_data->{pkgconfig_dirs}    // [] )->@* ];
            $receipt_data->{cmake_prefix_dirs} = [ map { rebase_pfx($_) } ( $receipt_data->{cmake_prefix_dirs} // [] )->@* ];
            $receipt_data->{shared_libs}       = [ map { rebase_pfx($_) } ( $receipt_data->{shared_libs}       // [] )->@* ];
            $receipt_data->{static_libs}       = [ map { rebase_pfx($_) } ( $receipt_data->{static_libs}       // [] )->@* ];
            my $final_receipt = Exotic::Receipt->from_hash($receipt_data);
            $final_receipt->write_file( $self->receipt_path($stage_dir) );
            my $parent = dirname($final_slot);
            make_path($parent) unless -d $parent;
            remove_tree($final_slot) if -d $final_slot;
            rename $stage_dir, $final_slot or die "Failed to commit imported slot to '$final_slot': $!\n";
            $self->add_root($final_receipt) if $pin;
            return $final_receipt;
        }
        catch ($err) {
            remove_tree($stage_dir) if -d $stage_dir;
            die $err;
        }
    }

    method clean_cache () {
        my $cache_dir = $ENV{EXOTIC_CACHE}
            // ( defined( $ENV{XDG_CACHE_HOME} ) && $ENV{XDG_CACHE_HOME} ne '' ? File::Spec->catdir( $ENV{XDG_CACHE_HOME}, 'exotic' ) : undef );
        my $freed = 0;
        for my $sub (qw(downloads raw git)) {
            my $d = defined($cache_dir) ? File::Spec->catdir( $cache_dir, $sub ) : undef;
            if ( defined $d && -d $d ) {
                $freed += dir_size_bytes($d);
                remove_tree($d);
            }
        }
        return $freed;
    }

    method scan_packages (@patterns) {
        my @all = $self->list;
        my @filtered;
        if (@patterns) {
            for my $p (@patterns) {
                my $re = ( $p =~ /[*?]/ ) ?
                    do {
                    ( my $q = $p ) =~ s/\*/.*/g;
                    $q =~ s/\?/./g;
                    qr/\A$q\z/i;
                    } :
                    qr/\A\Q$p\E\z/i;
                push @filtered, grep { $_->name =~ $re } @all;
            }
        }
        else {
            @filtered = @all;
        }
        my %seen;
        my @unique = grep { defined( $_->prefix ) && !$seen{ $_->prefix }++ } @filtered;
        my @results;
        for my $r (@unique) {
            my $pfx = $r->prefix;
            my @missing;
            push @missing, 'prefix'       unless -d $pfx;
            push @missing, 'receipt.json' unless -f $self->receipt_path($pfx);
            for my $b ( $r->bin_dirs ) {
                push @missing, "bin_dir: $b" unless -d $b;
            }
            for my $inc ( $r->include_dirs ) {
                push @missing, "include_dir: $inc" unless -d $inc;
            }
            for my $lib ( $r->lib_dirs ) {
                push @missing, "lib_dir: $lib" unless -d $lib;
            }
            push @results, { receipt => $r, status => @missing ? 'broken' : 'ok', missing => \@missing };
        }
        return @results;
    }
}
