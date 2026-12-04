use v5.40;
use experimental 'class';

class Exotic::Version {
    use overload
        '""'     => sub ( $self, @ ) { $self->raw },
        '<=>'    => sub ( $a, $b, $swap ) { $swap ? compare( $b, $a ) : compare( $a, $b ) },
        'cmp'    => sub ( $a, $b, $swap ) { $swap ? compare( $b, $a ) : compare( $a, $b ) },
        fallback => true;
    field $raw  : param : reader;
    field $core : param;
    field $pre  : param = [];
    method core ()          { $core->@* }
    method prerelease ()    { $pre->@* }
    method is_prerelease () { scalar( $pre->@* ) > 0 }
    my sub cmp_pre_tok ( $a, $b ) {
        my $a_num = $a =~ /\A\d+\z/;
        my $b_num = $b =~ /\A\d+\z/;
        return $a <=> $b if $a_num  && $b_num;
        return -1        if $a_num  && !$b_num;    # SemVer: numeric < alphanumeric
        return 1         if !$a_num && $b_num;
        return $a cmp $b;
    }

    sub parse ( $class, $str ) {
        return $str if $str isa Exotic::Version;
        die "Version must be a non-empty string\n" unless defined $str && $str =~ /\S/;
        my $orig = $str;
        my $s    = trim($str);
        $s =~ s/\A[vV](?=\d)//;                    # strip leading 'v' in v1.2.3
        $s =~ s/\+.*\z//;                          # strip SemVer build metadata
        my ( $core_str, $pre_str ) = split /-/, $s, 2;
        die "Invalid version '$orig'\n" unless defined $core_str && $core_str ne '';
        my @core;

        for my $seg ( split /\./, $core_str, -1 ) {
            if ( $seg =~ /\A(\d+)([A-Za-z]*)\z/ ) {
                push @core, [ int($1), lc($2) ];
            }
            else {
                die "Invalid version segment '$seg' in '$orig'\n";
            }
        }
        my @pre;
        if ( defined $pre_str && $pre_str ne '' ) {
            for my $dot_part ( split /\./, $pre_str ) {
                while ( $dot_part =~ /(\d+|[A-Za-z]+|[^A-Za-z0-9]+)/g ) {
                    my $tok = $1;
                    push @pre, $tok =~ /\A\d+\z/ ? int($tok) : lc($tok);
                }
            }
        }
        return $class->new( raw => $orig, core => \@core, pre => \@pre );
    }

    sub normalize_distro ( $class, $str ) {
        return undef unless defined $str && $str =~ /\S/;
        my $clean = trim($str);
        $clean =~ s/\A\d+://;                                                                        # epoch (e.g. 1:)
        $clean =~ s/\+(?:dfsg|ds|repack)[^-]*//i;
        $clean =~ s/-(?!(?:alpha|beta|rc|pre|dev)\b)[0-9]+(?:ubuntu|deb|el\d|fc\d|[a-z]*\d)*\z//i;
        return $clean;
    }

    sub compare ( $a, $b ) {
        my $va  = $a isa Exotic::Version ? $a : __PACKAGE__->parse($a);
        my $vb  = $b isa Exotic::Version ? $b : __PACKAGE__->parse($b);
        my @ca  = $va->core;
        my @cb  = $vb->core;
        my $max = @ca > @cb ? @ca : @cb;
        for my $i ( 0 .. $max - 1 ) {
            my $sa  = $ca[$i] // [ 0, '' ];
            my $sb  = $cb[$i] // [ 0, '' ];
            my $cmp = ( $sa->[0] <=> $sb->[0] ) || ( $sa->[1] cmp $sb->[1] );
            return $cmp if $cmp != 0;
        }
        my @pa = $va->prerelease;
        my @pb = $vb->prerelease;
        return 0  if !@pa && !@pb;
        return -1 if @pa  && !@pb;    # prerelease < release
        return 1  if !@pa && @pb;
        my $pmax = @pa > @pb ? @pa : @pb;
        for my $i ( 0 .. $pmax - 1 ) {
            return -1 if $i >= @pa;
            return 1  if $i >= @pb;
            my $cmp = cmp_pre_tok( $pa[$i], $pb[$i] );
            return $cmp if $cmp != 0;
        }
        return 0;
    }
}

class Exotic::Version::Constraint {
    use overload
        '""'     => sub ( $self, @ ) { $self->raw },
        fallback => true;
    field $raw      : param : reader;
    field $git_ref  : param : reader = undef;
    field $branches : param = [];
    method is_ref ()   { defined $git_ref }
    method branches () { $branches->@* }
    my sub make_core_ver (@nums) {
        return Exotic::Version->parse( join( '.', @nums ) );
    }
    my sub expand_wildcard ( $vstr, $orig ) {
        my @segs = split /\./, $vstr;
        my $wild = pop @segs;
        die "Invalid wildcard '$vstr' in '$orig'\n" if $wild !~ /\A(?:\*|x)\z/i || grep {/\D/} @segs;
        my @low  = map { int($_) } @segs;
        my @high = @low;
        $high[-1]++;
        return ( { op => '>=', ver => make_core_ver( @low, 0 ) }, { op => '<', ver => make_core_ver(@high) } );
    }
    my sub expand_caret ($v) {
        my @nums     = map { $_->[0] } $v->core;
        my $bump_idx = $#nums;
        for my $i ( 0 .. $#nums ) {
            if ( $nums[$i] > 0 ) {
                $bump_idx = $i;
                last;
            }
        }
        my @high = @nums[ 0 .. $bump_idx ];
        $high[$bump_idx]++;
        push @high, 0 while @high < 3;
        return ( { op => '>=', ver => $v }, { op => '<', ver => make_core_ver(@high) } );
    }
    my sub expand_tilde ($v) {
        my @nums     = map { $_->[0] } $v->core;
        my $bump_idx = @nums > 2 ? @nums - 2 : @nums - 1;
        my @high     = @nums[ 0 .. $bump_idx ];
        $high[$bump_idx]++;
        push @high, 0 while @high < 3;
        return ( { op => '>=', ver => $v }, { op => '<', ver => make_core_ver(@high) } );
    }
    my sub parse_branch ( $branch_str, $orig ) {
        my @terms;
        my $allow_pre = false;
        my @chunks    = map { trim($_) } split /,/, $branch_str, -1;
        for my $chunk (@chunks) {
            die "Empty ',' clause in version constraint '$orig'\n" if $chunk eq '';
            my $pos = 0;
            my $len = length($chunk);
            while ( $pos < $len ) {
                if ( substr( $chunk, $pos ) =~ /\A(\s+)/ ) {
                    $pos += length($1);
                    next;
                }
                if ( substr( $chunk, $pos ) =~ /\A(latest|\*|x)\b/i ) {
                    push @terms, { op => '*', ver => undef };
                    $pos += length($1);
                    next;
                }
                if ( substr( $chunk, $pos ) =~ /\A(!=|>=|<=|=|>|<|\^|~)?\s*([^\s,]+)/ ) {
                    my ( $op, $vstr ) = ( $1 // '', $2 );
                    $pos += $+[0];
                    if ( $op eq '' && $vstr =~ /\A(?:\d+\.)+(?:\*|x)\z/i ) {
                        push @terms, expand_wildcard( $vstr, $orig );
                    }
                    elsif ( $op eq '^' ) {
                        my $v = Exotic::Version->parse($vstr);
                        $allow_pre = true if $v->is_prerelease;
                        push @terms, expand_caret($v);
                    }
                    elsif ( $op eq '~' ) {
                        my $v = Exotic::Version->parse($vstr);
                        $allow_pre = true if $v->is_prerelease;
                        push @terms, expand_tilde($v);
                    }
                    else {
                        my $v = Exotic::Version->parse($vstr);
                        $allow_pre = true if $v->is_prerelease;
                        push @terms, { op => ( $op eq '' ? '=' : $op ), ver => $v };
                    }
                    next;
                }
                die "Invalid comparator near '" . substr( $chunk, $pos ) . "' in '$orig'\n";
            }
        }
        return { terms => \@terms, allow_pre => $allow_pre };
    }
    my sub term_matches ( $term, $ver ) {
        my $op = $term->{op};
        return true if $op eq '*';
        my $cmp = Exotic::Version::compare( $ver, $term->{ver} );
        return $cmp == 0 if $op eq '=';
        return $cmp != 0 if $op eq '!=';
        return $cmp > 0  if $op eq '>';
        return $cmp >= 0 if $op eq '>=';
        return $cmp < 0  if $op eq '<';
        return $cmp <= 0 if $op eq '<=';
        die "Unknown op '$op'\n";
    }

    sub parse ( $class, $expr ) {
        die "Version constraint must be a non-empty string\n" unless defined $expr && $expr =~ /\S/;
        my $orig = $expr;
        my $s    = trim($expr);
        if ( $s =~ /\A#(\S+)\z/ ) {
            return $class->new( raw => $orig, git_ref => $1 );
        }
        my @branches;
        for my $branch_str ( split /\s*\|\|\s*/, $s, -1 ) {
            $branch_str = trim($branch_str);
            die "Empty '||' branch in version constraint '$orig'\n" if $branch_str eq '';
            push @branches, parse_branch( $branch_str, $orig );
        }
        return $class->new( raw => $orig, branches => \@branches );
    }

    method satisfies ($candidate) {
        if ( $self->is_ref ) {
            return "$candidate" eq $git_ref || "$candidate" eq "#$git_ref";
        }
        my $ver = $candidate isa Exotic::Version ? $candidate : Exotic::Version->parse($candidate);
        for my $branch ( $branches->@* ) {
            next if $ver->is_prerelease && !$branch->{allow_pre};
            my $ok = true;
            for my $term ( $branch->{terms}->@* ) {
                if ( !term_matches( $term, $ver ) ) {
                    $ok = false;
                    last;
                }
            }
            return true if $ok;
        }
        return false;
    }

    method and ($other) {
        my $rhs = $other isa Exotic::Version::Constraint ? $other : __CLASS__->parse($other);
        if ( $self->is_ref || $rhs->is_ref ) {
            die "Cannot intersect incompatible git refs\n" unless $self->is_ref && $rhs->is_ref && $git_ref eq $rhs->git_ref;
            return $self;
        }
        my @merged;
        for my $b1 ( $branches->@* ) {
            for my $b2 ( $rhs->branches ) {
                push @merged,
                    { terms => [ $b1->{terms}->@*, $b2->{terms}->@* ], allow_pre => ( $b1->{allow_pre} || $b2->{allow_pre} ) ? true : false };
            }
        }
        return __CLASS__->new( raw => "($raw) && (" . $rhs->raw . ')', branches => \@merged );
    }

    method select_best (@candidates) {
        my @parsed = map { $_ isa Exotic::Version ? $_ : Exotic::Version->parse($_) } grep { $self->satisfies($_) } @candidates;
        return undef unless @parsed;
        return ( sort { Exotic::Version::compare( $b, $a ) } @parsed )[0];
    }
}
