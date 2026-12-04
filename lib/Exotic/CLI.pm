use v5.40;
use experimental qw(class builtin);

class Exotic::CLI {
    use Getopt::Long    ();
    use JSON::PP        ();
    use Exotic          ();
    use Exotic::Receipt ();
    use Exotic::Lockfile ();
    use builtin         qw[is_bool];
    #
    field $out : param = \*STDOUT;
    field $err : param = \*STDERR;
    #
    my sub json_encode ($data) {
        return JSON::PP->new->utf8(1)->canonical(1)->core_bools(1)->pretty(1)->indent_length(2)->encode($data);
    }
    my sub parse_spec_opts ($args_ref) {
        my ( $target, $sysroot, $ver, $force, $skip_test, $json, $cflags, $libs, $ffi, $bin, $verbose, $help );
        my ( @with, @without, @raw_opts );
        #

        my $parser = Getopt::Long::Parser->new(config => [qw(no_ignore_case pass_through)]);
        my $ok     = $parser->getoptionsfromarray(
            $args_ref,
            'target|t=s'  => \$target,
            'sysroot=s'   => \$sysroot,
            'version|v=s' => \$ver,
            'with=s@'     => \@with,
            'without=s@'  => \@without,
            'opt|o=s@'    => \@raw_opts,
            'force'       => \$force,
            'skip-test'   => \$skip_test,
            'json'        => \$json,
            'cflags'      => \$cflags,
            'libs'        => \$libs,
            'ffi'         => \$ffi,
            'bin'         => \$bin,
            'verbose'     => \$verbose,
            'help|h'      => \$help
        );
        die "Invalid command-line options\n" unless $ok;
        #
        my %kv_opts;
        for my $tok (@raw_opts) {
            if ( $tok =~ /\A\+(.+)\z/ ) {
                push @with, $1;
            }
            elsif ( $tok =~ /\A-(.+)\z/ ) {
                push @without, $1;
            }
            elsif ( $tok =~ /\A([^=]+)=(.*)\z/s ) {
                $kv_opts{ trim($1) } = $2;
            }
            else {
                die "Invalid --opt value '$tok' (expected +feat, -feat, or key=val)\n";
            }
        }
        #
        my %spec_opts;
        $spec_opts{target}    = $target   if defined $target;
        $spec_opts{sysroot}   = $sysroot  if defined $sysroot;
        $spec_opts{version}   = $ver      if defined $ver;
        $spec_opts{with}      = \@with    if @with;
        $spec_opts{without}   = \@without if @without;
        $spec_opts{opts}      = \%kv_opts if %kv_opts;
        $spec_opts{force}     = true      if $force;
        $spec_opts{skip_test} = true      if $skip_test;
        #
        return (
            spec_opts => \%spec_opts,
            flags     => {
                json    => $json    // false,
                cflags  => $cflags  // false,
                libs    => $libs    // false,
                ffi     => $ffi     // false,
                bin     => $bin     // false,
                verbose => $verbose // false,
                help    => $help    // false
            }
        );
    }

    method say_out (@lines) {
        print {$out} "$_\n" for @lines;
    }

    method say_err (@lines) {
        print {$err} "$_\n" for @lines;
    }

    method usage () {
        return <<'USAGE';
Usage: exotic <command> [options] [args...]

Commands:
  info <spec>                 Show package metadata (--json, --cflags, --libs, --ffi, --bin)
  install <spec...>           Resolve and install package(s) into sandbox (or explicit provider::)
  test <spec>                 Run package test hooks
  list [<name>]               List installed sandbox builds (--verbose, --json)
  search [<pattern>]          Search available recipes
  update                      Sync remote recipe Git repositories
  repo <subcmd>               Manage recipe repos: list | add <name> <url> | remove <name> | sync
  providers                   Show available package providers
  gc [--work]                 Clean temporary work directories
  remove [name]               Clean a single target
  exec <spec...> -- <cmd...>  Run a command with resolved sandbox env (PATH, libs, etc.)
  env [--shell ...] <spec...> Print environment variable exports for resolved package(s)

Common Options:
  -t, --target <triple>   Target ABI (e.g. linux-x86_64, windows-x86_64, darwin-arm64)
  --sysroot <dir>         Target sysroot for cross probing/building
  -v, --version <expr>    Version constraint override
  --with <feat>           Enable feature flag (+feat)
  --without <feat>        Disable feature flag (-feat)
  -o, --opt <token>       Option (+feat, -feat, key=val)
  --force                 Force rebuild
  --json                  Emit JSON output
USAGE
    }

    method _print_receipt_flags ( $receipt, $flags ) {
        my @parts;
        push @parts, $receipt->cflags_string if $flags->{cflags};
        push @parts, $receipt->libs_string   if $flags->{libs};
        if (@parts) {
            $self->say_out( join( ' ', grep { $_ ne '' } @parts ) );
            return true;
        }
        if ( $flags->{ffi} ) {
            $self->say_out( $receipt->ffi_libs );
            return true;
        }
        if ( $flags->{bin} ) {
            $self->say_out( $receipt->bin_dirs );
            return true;
        }
        return false;
    }

    method cmd_info (@args) {
        my %parsed = parse_spec_opts( \@args );
        my ( $spec_opts, $flags ) = @parsed{qw(spec_opts flags)};
        my $spec = shift @args // die "Usage: exotic info [options] <spec>\n";
        #
        my $info = Exotic->info( $spec, $spec_opts->%* );
        #
        if ( $flags->{json} ) {
            print {$out} json_encode($info);
            return 0;
        }
        #
        if ( $flags->{cflags} || $flags->{libs} || $flags->{ffi} || $flags->{bin} ) {
            die "Package '$spec' is not installed yet; run 'exotic install $spec' first\n" unless defined $info->{receipt};
            my $r = Exotic::Receipt->from_hash( $info->{receipt} );
            $self->_print_receipt_flags( $r, $flags );
            return 0;
        }
        #
        $self->say_out(
            sprintf( '%-13s %s', 'name:',      $info->{name}     // $info->{receipt}{name} // $spec ),
            sprintf( '%-13s %s', 'provider:',  $info->{provider} // '-' ),
            sprintf( '%-13s %s', 'version:',   $info->{version}  // $info->{receipt}{version} // '-' ),
            sprintf( '%-13s %s', 'installed:', ( $info->{installed} ? 'yes' : 'no' ) )
        );
        $self->say_out( sprintf( '%-13s %s', 'driver:',      $info->{driver} ) )      if defined $info->{driver};
        $self->say_out( sprintf( '%-13s %s', 'homepage:',    $info->{homepage} ) )    if defined $info->{homepage};
        $self->say_out( sprintf( '%-13s %s', 'description:', $info->{description} ) ) if defined $info->{description};
        if ( $info->{abi} ) {
            $self->say_out( sprintf( '%-13s %s-%s (%s)', 'target:', $info->{abi}{os}, $info->{abi}{arch}, $info->{abi}{linkage} ) );
        }
        if ( $info->{requires} && $info->{requires}->@* ) {
            $self->say_out( sprintf( '%-13s %s', 'requires:', join( ', ', $info->{requires}->@* ) ) );
        }
        if ( $info->{requires_tool} && $info->{requires_tool}->@* ) {
            $self->say_out( sprintf( '%-13s %s', 'tools:', join( ', ', $info->{requires_tool}->@* ) ) );
        }
        return 0;
    }

    method cmd_install (@args) {
          my ($locked, $lock_file, $strict) = (false, 'exotic.lock', true);
          my $pre = Getopt::Long::Parser->new(config => [qw(no_ignore_case pass_through)]);
          $pre->getoptionsfromarray(\@args,
              'locked'    => \$locked,
              'lock=s'    => \$lock_file,
              'strict!'   => \$strict,
          ) or die "Invalid install options\n";
    #
          my %parsed = parse_spec_opts(\@args);
          my ($spec_opts, $flags) = @parsed{qw(spec_opts flags)};
    #
          my @receipts;
          if ($locked) {
              @receipts = Exotic->install_locked($lock_file, $spec_opts->%*, strict => $strict);
          }
          else {
              die "Usage: exotic install [options] <spec>...\n" unless @args;
              for my $spec (@args) {
                  push @receipts, Exotic->install($spec, $spec_opts->%*);
              }
          }
    #
          if ($flags->{json}) {
              my $payload = @receipts == 1 ? $receipts[0]->to_hash : [ map { $_->to_hash } @receipts ];
              print {$out} json_encode($payload);
          }
          else {
              for my $r (@receipts) {
                  next if $self->_print_receipt_flags($r, $flags);
                  $self->say_out(sprintf('[%s] %s@%s -> %s',
                      $r->provider // 'sandbox',
                      $r->name,
                      $r->version // '?',
                      $r->prefix  // $r->source));
              }
          }
          return 0;
      }

    method cmd_test (@args) {
        my %parsed = parse_spec_opts( \@args );
        my $spec   = shift @args // die "Usage: exotic test [options] <spec>\n";
        my $r      = Exotic->test( $spec, $parsed{spec_opts}->%* );
        $self->say_out( sprintf( '[ok] %s@%s tested', $r->name, $r->version // '?' ) );
        return 0;
    }

    method cmd_list (@args) {
        my %parsed = parse_spec_opts( \@args );
        my $flags  = $parsed{flags};
        my $name   = shift @args;
        #
        my @items = Exotic->list( defined($name) ? ( name => $name ) : () );
        if ( $flags->{json} ) {
            print {$out} json_encode( [ map { $_->to_hash } @items ] );
            return 0;
        }
        for my $r (@items) {
            my $short = defined( $r->digest ) ? substr( $r->digest, 0, 8 ) : '-';
            my $line  = sprintf( '%-16s %-10s %-24s %s', $r->name, $r->version // '-', $r->abi_key // '-', $short );
            if ( $flags->{verbose} ) {
                my $opts = $r->options;
                my $ostr = join(
                    ',',
                    map {
                        my $v = $opts->{$_};
                        is_bool($v) ? ( $v ? "+$_" : "-$_" ) : "$_=$v"
                    } sort keys $opts->%*
                );
                $line .= " [$ostr]" if $ostr ne '';
            }
            $self->say_out($line);
        }
        return 0;
    }

    method cmd_search (@args) {
        my $pat = shift @args // '';
        $self->say_out( Exotic->search($pat) );
        return 0;
    }

    method cmd_update (@args) {
        my @synced = Exotic->update;
        $self->say_out( "Updated " . scalar(@synced) . " repository(s)." );
        return 0;
    }

    method cmd_repo (@args) {
        my $sub  = shift @args // 'list';
        my $repo = Exotic->resolver->repo;
        if ( $sub eq 'list' ) {
            for my $r ( $repo->list_repos ) {
                $self->say_out( sprintf( '%-12s %s', $r->{name}, $r->{url} // $r->{raw_url} // '-' ) );
            }
            return 0;
        }
        if ( $sub eq 'add' ) {
            my ( $name, $url ) = @args;
            die "Usage: exotic repo add <name> <url>\n" unless defined $name && defined $url;
            $repo->add_repo( name => $name, url => $url );
            $repo->save_repos;
            $self->say_out("Added repo '$name'");
            return 0;
        }
        if ( $sub eq 'remove' ) {
            my $name = shift @args // die "Usage: exotic repo remove <name>\n";
            $repo->remove_repo($name);
            $repo->save_repos;
            $self->say_out("Removed repo '$name'");
            return 0;
        }
        if ( $sub eq 'sync' ) {
            $repo->update;
            $self->say_out("Synced repositories.");
            return 0;
        }
        die "Unknown repo subcommand '$sub'\n";
    }

    method cmd_providers (@args) {
          my ($all, $target, $json);
          my $parser = Getopt::Long::Parser->new(config => [qw(no_ignore_case)]);
          $parser->getoptionsfromarray(\@args,
              'all|a'      => \$all,
              'target|t=s' => \$target,
              'json'       => \$json,
          ) or die "Invalid options for providers\n";

          my @list = Exotic->providers(
              ($all    ? (all    => true)    : ()),
              ($target ? (target => $target) : ()),
          );

          if ($json) {
              print {$out} json_encode(\@list);
              return 0;
          }

          for my $p (@list) {
              my $status = !$p->{supported_on_os}
                  ? 'unsupported-os'
                  : ($p->{available} ? 'available' : 'unavailable');
              my $flags = join(', ',
                  ($p->{system_mutating} ? 'system-mutating' : 'sandbox'),
                  ($p->{supports_cross}  ? 'cross'           : 'host-only'));
              $self->say_out(sprintf('%-10s %-15s (%s)', $p->{id}, $status, $flags));
          }
          return 0;
      }

    method cmd_gc (@args) {
            my ($dry_run, $work_only, $keep_latest, $keep_roots, $json);
            my @lock_files;
            my $parser = Getopt::Long::Parser->new(config => [qw(no_ignore_case pass_through)]);
            my $ok = $parser->getoptionsfromarray(
                \@args,
                'dry-run|n'   => \$dry_run,
                'work'        => \$work_only,
                'keep-latest' => \$keep_latest,
                'keep-roots'  => \$keep_roots,
                'lock=s@'     => \@lock_files,
                'json'        => \$json,
            );
            die "Invalid options for gc\n" unless $ok;

            my $store = Exotic->resolver->store;
            if ($work_only) {
                my $cleaned = $dry_run ? (-d $store->work_root) : $store->prune_work;
                if ($json) {
                    print {$out} json_encode({ work_cleaned => ($cleaned ? true : false), dry_run => ($dry_run ? true : false) });
                }
                else {
                    $self->say_out($cleaned
                        ? ($dry_run ? 'Would clean .work directory.' : 'Cleaned .work directory.')
                        : 'Nothing to clean.');
                }
                return 0;
            }

            my @extra_roots;
            for my $lf (@lock_files) {
                push @extra_roots, Exotic::Lockfile->read_file($lf)->digests;
            }

            my $res = $store->gc(
                dry_run             => ($dry_run     // false),
                keep_latest         => ($keep_latest // false),
                extra_roots         => \@extra_roots,
                ignore_stored_roots => (@lock_files && !$keep_roots) ? true : false,
            );
            if ($json) {
                print {$out} json_encode($res);
                return 0;
            }

            my $verb = $res->{dry_run} ? 'Would remove' : 'Removed';
            for my $item ($res->{removed}->@*) {
                $self->say_out(sprintf('%s %s@%s (%s, %d bytes)',
                    $verb, $item->{name}, $item->{version} // '?',
                    substr($item->{digest} // '', 0, 8), $item->{bytes}));
            }
            $self->say_out(sprintf('%s %d unused build(s), freed %d bytes.',
                $verb, $res->{removed_count}, $res->{freed_bytes}));
            return 0;
        }
    method cmd_remove (@args) {
        my $all    = false;
        my $parser = Getopt::Long::Parser->new( config => [qw(no_ignore_case)] );
        $parser->getoptionsfromarray( \@args, 'all' => \$all ) or die "Invalid options for remove\n";
        my $target  = shift @args // die "Usage: exotic remove [--all] <name|digest>\n";
        my $store   = Exotic->resolver->store;
        my @matches = $store->list( name => $target );
        if ( !@matches && $target =~ /\A[0-9a-f]{6,64}\z/i ) {
            if ( my $by_d = $store->find_by_digest($target) ) {
                @matches = ($by_d);
            }
        }
        die "No installed build matching '$target'\n" unless @matches;
        die "Multiple builds match '$target'; pass a digest prefix or --all\n" if @matches > 1 && !$all;
        for my $r (@matches) {
            $store->remove($r);
            $self->say_out( sprintf( 'Removed %s@%s (%s)', $r->name, $r->version // '?', substr( $r->digest, 0, 8 ) ) );
        }
        return 0;
    }
    method cmd_lock (@args) {
            my ($file, $merge) = ('exotic.lock', false);
            my $parser = Getopt::Long::Parser->new(config => [qw(no_ignore_case pass_through)]);
            my $ok = $parser->getoptionsfromarray(\@args,
                'file|f=s' => \$file,
                'merge'    => \$merge,
            );
            die "Invalid options for lock\n" unless $ok;
    #
            my %parsed    = parse_spec_opts(\@args);
            my $spec_opts = $parsed{spec_opts};
            my $json      = $parsed{flags}{json};
    #
            if (!@args && -f $file) {
                my $prev = Exotic::Lockfile->read_file($file);
                @args = map { $_->{spec} } $prev->requests;
            }
            die "Usage: exotic lock [--file exotic.lock] [--merge] [--target ...] <spec>...\n" unless @args;
    #
            my $lock = Exotic->lock(\@args, $spec_opts->%*, file => $file, merge => $merge);
            if ($json) {
                print {$out} $lock->to_json;
            }
            else {
                $self->say_out(sprintf('Wrote %s (%d locked package(s)).',
                    $file, scalar($lock->entries)));
            }
            return 0;
        }

        my sub default_shell_type () {
                if (defined $ENV{SHELL} && $ENV{SHELL} ne '') {
                    return 'fish' if $ENV{SHELL} =~ /fish(?:\.exe)?\z/i;
                    return 'sh';
                }
                return $^O eq 'MSWin32' ? 'pwsh' : 'sh';
            }

            my sub format_env_line ($shell, $key, $val) {
                my $v = $val // '';
                if ($shell eq 'sh' || $shell eq 'bash' || $shell eq 'zsh') {
                    (my $esc = $v) =~ s/'/'\\''/g;
                    return "export $key='$esc';";
                }
                if ($shell eq 'fish') {
                    (my $esc = $v) =~ s/([\\'])/\\$1/g;
                    return "set -gx $key '$esc';";
                }
                if ($shell eq 'pwsh' || $shell eq 'powershell') {
                    (my $esc = $v) =~ s/'/''/g;
                    return "\$env:$key = '$esc'";
                }
                if ($shell eq 'cmd') {
                    return qq{set "$key=$v"};
                }
                die "Unsupported shell '$shell' (expected sh, bash, zsh, fish, pwsh, powershell, or cmd)\n";
            }

            method cmd_env (@args) {
                my ($shell, $all_vars);
                my $pre = Getopt::Long::Parser->new(config => [qw(no_ignore_case pass_through)]);
                $pre->getoptionsfromarray(\@args,
                    'shell|s=s' => \$shell,
                    'all|a'     => \$all_vars,
                ) or die "Invalid options for env\n";

                my %parsed    = parse_spec_opts(\@args);
                my $spec_opts = $parsed{spec_opts};
                my $json      = $parsed{flags}{json};

                for my $leftover (@args) {
                    die "Unknown option '$leftover' for env\n" if $leftover =~ /\A-/;
                }
                die "Usage: exotic env [--shell sh|fish|pwsh|cmd] [--json] [options] <spec>...\n" unless @args;

                my (undef, $merged, $delta) = Exotic->env_for(\@args, $spec_opts->%*);
                my $chosen = $all_vars ? $merged : $delta;

                if ($json) {
                    print {$out} json_encode($chosen);
                    return 0;
                }

                my $sh = lc($shell // default_shell_type());
                for my $k (sort keys $chosen->%*) {
                    $self->say_out(format_env_line($sh, $k, $chosen->{$k}));
                }
                return 0;
            }

            method cmd_exec (@args) {
                my $sep_idx;
                for my $i (0 .. $#args) {
                    if ($args[$i] eq '--') {
                        $sep_idx = $i;
                        last;
                    }
                }
                die "Usage: exotic exec [options] <spec>... -- <command> [args...]\n"
                    unless defined $sep_idx;

                my @left = @args[0 .. $sep_idx - 1];
                my @cmd  = @args[$sep_idx + 1 .. $#args];
                die "Usage: exotic exec [options] <spec>... -- <command> [args...]\n"
                    unless @left && @cmd;

                my %parsed    = parse_spec_opts(\@left);
                my $spec_opts = $parsed{spec_opts};

                for my $leftover (@left) {
                    die "Unknown option '$leftover' for exec\n" if $leftover =~ /\A-/;
                }
                die "Usage: exotic exec [options] <spec>... -- <command> [args...]\n" unless @left;

                my (undef, $merged) = Exotic->env_for(\@left, $spec_opts->%*);

                local %ENV = $merged->%*;
                my $rc = system(@cmd);
                if ($rc == -1) {
                    $self->say_err("Failed to execute '$cmd[0]': $!");
                    return 1;
                }
                if ($rc & 127) {
                    return 128 + ($rc & 127);
                }
                return $rc >> 8;
            }
    method run (@argv) {
        try {
            my $cmd = shift @argv;
            if ( !defined $cmd || $cmd eq 'help' || $cmd eq '--help' || $cmd eq '-h' ) {
                print {$out} $self->usage;
                return 0;
            }
            #
            my %dispatch = (
            info      => 'cmd_info',
                                install   => 'cmd_install',
                                test      => 'cmd_test',
                                exec      => 'cmd_exec',
                                env       => 'cmd_env',
                                list      => 'cmd_list',
                                search    => 'cmd_search',
                                update    => 'cmd_update',
                                repo      => 'cmd_repo',
                                lock      => 'cmd_lock',
                                providers => 'cmd_providers',
                                gc        => 'cmd_gc',
                                remove    => 'cmd_remove',
                                rm        => 'cmd_remove',
            );
            #
            my $m = $dispatch{$cmd} // die "Unknown command '$cmd'. Run 'exotic help'.\n";
            return $self->$m(@argv);
        }
        catch ($e) {
            chomp $e;
            $self->say_err("Error: $e");
            return 1;
        };
    }


}
