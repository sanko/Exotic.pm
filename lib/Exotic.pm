package Exotic v0.0.1 {
    use v5.40;
    use experimental 'builtin';
    #
    use Exotic::Lockfile ();
    use Exotic::Resolver ();
    #
    my @EXPORTABLE = qw[
        install ensure info test search list update providers
        cflags libs ffi_libs xs_args env_for
    ];
    #
    my $DEFAULT_RESOLVER;
    #
    sub resolver ($class) { $DEFAULT_RESOLVER //= Exotic::Resolver->new; }

    sub set_resolver ( $class, $resolver ) {
        die "Expected an Exotic::Resolver\n" unless $resolver isa Exotic::Resolver;
        $DEFAULT_RESOLVER = $resolver;
        return $class;
    }

    sub reset_resolver ($class) {
        $DEFAULT_RESOLVER = undef;
        return $class;
    }

    sub import ( $class, @wanted ) {
        my $caller  = caller(0);
        my @funcs   = @wanted ? @wanted : @EXPORTABLE;
        my %allowed = map { $_ => true } @EXPORTABLE;
        #
        no strict 'refs';
        no warnings 'redefine';
        for my $fn (@funcs) {
            die "Exotic does not export '$fn'\n" unless $allowed{$fn};
            *{"${caller}::${fn}"} = sub (@args) { $class->$fn(@args) };
        }
    }
    sub install ( $class, $spec, %opts ) { $class->resolver->resolve( $spec, %opts ) }
    sub ensure  ( $class, $spec, %opts ) { $class->install( $spec, %opts ) }

    sub info ( $class, $spec, %opts ) {
        $class->resolver->info( $spec, %opts );
    }

    sub test ( $class, $spec, %opts ) {
        $class->resolver->resolve( $spec, %opts, skip_test => false, force => ( $opts{force} // true ) );
    }

    sub cflags ( $class, $spec, %opts ) {
        my $r = $class->ensure( $spec, %opts );
        return $r->cflags_string(%opts);
    }

    sub libs ( $class, $spec, %opts ) {
        my $r = $class->ensure( $spec, %opts );
        return $r->libs_string(%opts);
    }

    sub ffi_libs ( $class, $spec, %opts ) {
        my $r = $class->ensure( $spec, %opts );
        return wantarray ? $r->ffi_libs : $r->primary_shared_lib;
    }

    sub xs_args ( $class, $spec, %opts ) {
        my $r = $class->ensure( $spec, %opts );
        return $r->xs_args(%opts);
    }
    sub search    ( $class, $pattern = '', %opts ) { $class->resolver->repo->search( $pattern, %opts ) }
    sub list      ( $class, %filter )              { $class->resolver->store->list(%filter) }
    sub update    ( $class, %opts )                { $class->resolver->repo->update(%opts) }
    sub providers ( $class, %opts )                { $class->resolver->list_providers(%opts) }

    sub lock ( $class, $specs, %opts ) {
        my $file     = delete $opts{file} // 'exotic.lock';
        my $existing = ( $opts{merge} && -f $file ) ? Exotic::Lockfile->read_file($file) : undef;
        my $lock     = Exotic::Lockfile->generate( $class->resolver, ( ref($specs) eq 'ARRAY' ? $specs : [$specs] ),
            %opts, ( $existing ? ( existing => $existing ) : () ) );
        $lock->write_file($file) unless $opts{no_write};
        return $lock;
    }

    sub install_locked ( $class, $file = 'exotic.lock', %opts ) {
        my $lock = Exotic::Lockfile->read_file($file);
        return $lock->install( $class->resolver, %opts );
    }

    sub env_for ( $class, $specs, %opts ) {
        my $base      = delete $opts{base_env} // \%ENV;
        my @spec_list = ref($specs) eq 'ARRAY' ? $specs->@* : ($specs);
        die "env_for requires at least one package spec\n" unless @spec_list;
        my @receipts = map { $class->ensure( $_, %opts ) } @spec_list;
        my ( $first, @rest ) = @receipts;
        my $combined = @rest ? $first->combine(@rest) : $first;
        my $merged   = $combined->build_env($base);
        my %delta;

        for my $k ( sort keys $merged->%* ) {
            next if exists $base->{$k} && defined $base->{$k} && defined $merged->{$k} && $base->{$k} eq $merged->{$k};
            $delta{$k} = $merged->{$k};
        }
        return ( $combined, $merged, \%delta );
    }sub fetch_info ($class, $spec, %opts) {
        my $r = $class->ensure($spec, %opts);
        return {
            includedirs => [ $r->include_dirs ],
            linkdirs    => [ $r->lib_dirs ],
            links       => [ $r->libs ],
            defines     => [ $r->defines ],
        };
    }

    sub export_package ($class, $spec, $dest, %opts) {
        my $r = $class->ensure($spec, %opts);
        return $class->resolver->store->export_slot($r, $dest);
    }

    sub import_package ($class, $src, %opts) {
        return $class->resolver->store->import_slot($src, %opts);
    }
};
#
1;
