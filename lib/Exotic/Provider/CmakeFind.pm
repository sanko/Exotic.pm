use v5.40;
use experimental qw(class builtin);
use Exotic::Provider ();

class Exotic::Provider::CmakeFind :isa(Exotic::Provider) {
    use Config         qw(%Config);
    use File::Basename qw(dirname);
    use File::Spec     ();
    use Exotic::Receipt ();
    use Exotic::Version ();

    my sub norm_os ($raw) {
        my $o = lc($raw // $^O);
        return 'windows' if $o eq 'mswin32' || $o eq 'win32';
        return 'darwin'  if $o eq 'macos';
        return $o;
    }

    my sub norm_arch ($raw) {
        return undef unless defined $raw;
        return 'x86_64' if $raw =~ /x86[_-]?64|amd64|x64/i;
        return 'arm64'  if $raw =~ /aarch64|arm64/i;
        return 'x86'    if $raw =~ /i[3-6]86|\bx86\b/i;
        return 'arm'    if $raw =~ /\Aarm/i;
        return lc($raw);
    }

    my $HOST_OS   = norm_os($^O);
    my $HOST_ARCH = norm_arch($Config{archname});

    field $prefix_dirs       :param = undef;
    field $use_default_paths :param = true;
    field $use_cmake_cli     :param = true;

    method id             () { 'cmake' }
    method supports_cross () { true }
    method available      () { true }

    my sub dedup_dirs (@dirs) {
        my %seen;
        return grep { defined($_) && $_ ne '' && -d $_ && !$seen{$_}++ } @dirs;
    }

    my sub is_cross_abi ($abi) {
        return false unless defined $abi;
        return true if ($abi->{os}   // $HOST_OS)   ne $HOST_OS;
        return true if ($abi->{arch} // $HOST_ARCH) ne $HOST_ARCH;
        return false;
    }

    my sub gnu_arch_for ($arch) {
        return undef unless defined $arch;
        return 'aarch64' if $arch eq 'arm64';
        return $arch;
    }

    my sub parse_version_file ($path) {
        return undef unless defined $path && -f $path;
        open my $fh, '<:raw', $path or return undef;
        local $/;
        my $txt = <$fh> // '';
        close $fh;

        if ($txt =~ /\bset\s*\(\s*PACKAGE_VERSION\s+"?([^"\s\)]+)"?\s*\)/i) {
            return $1;
        }
        return undef;
    }

    my sub parse_flags_into ($str, $inc, $def, $cflags, $ldirs, $libs, $ldflags) {
        return unless defined $str && $str =~ /\S/;
        for my $tok (split /\s+/, trim($str)) {
            if ($tok =~ /\A-I(.+)\z/) {
                push @$inc, File::Spec->canonpath($1);
            }
            elsif ($tok =~ /\A-D(.+)\z/) {
                push @$def, $1;
            }
            elsif ($tok =~ /\A-L(.+)\z/) {
                push @$ldirs, File::Spec->canonpath($1);
            }
            elsif ($tok =~ /\A-l(.+)\z/) {
                push @$libs, $1;
            }
            elsif ($tok =~ /\A-/) {
                push @$cflags, $tok;
            }
            elsif ($tok =~ /\.(?:so(?:\..*)?|dylib|dll|a|lib)\z/i && -f $tok) {
                my $d = dirname($tok);
                push @$ldirs, $d unless grep { $_ eq $d } @$ldirs;
                push @$ldflags, $tok;
            }
        }
    }

    method effective_prefixes ($abi, %opts) {
        my $os      = norm_os($abi ? $abi->{os} : $^O);
        my $arch    = norm_arch($abi ? $abi->{arch} : $HOST_ARCH);
        my $sysroot = $opts{sysroot};
        my $cross   = is_cross_abi($abi);

        my @pfxs;
        push @pfxs, ($opts{prefix_dirs} // [])->@*;
        push @pfxs, $prefix_dirs->@* if defined $prefix_dirs;

        if ($opts{use_default_paths} // $use_default_paths) {
            if (defined $sysroot && $sysroot ne '') {
                my $sr = File::Spec->canonpath($sysroot);
                push @pfxs,
                    File::Spec->catdir($sr, 'usr', 'local'),
                    File::Spec->catdir($sr, 'usr');
            }
            elsif (!$cross) {
                my $sep = $os eq 'windows' ? ';' : $Config{path_sep};
                if (defined $ENV{CMAKE_PREFIX_PATH} && $ENV{CMAKE_PREFIX_PATH} ne '') {
                    push @pfxs, split /\Q$sep\E/, $ENV{CMAKE_PREFIX_PATH};
                }
                if ($os ne 'windows') {
                    push @pfxs, '/usr/local', '/usr';
                    push @pfxs, '/opt/homebrew' if $os eq 'darwin';
                }
            }
        }
        return dedup_dirs(@pfxs);
    }

    method _find_config_package ($pkg, $abi, %opts) {
        my $os    = norm_os($abi ? $abi->{os} : $^O);
        my $arch  = norm_arch($abi ? $abi->{arch} : $HOST_ARCH);
        my $lpkg  = lc($pkg);
        my $garch = gnu_arch_for($arch);

        my @lib_subs = ('lib', 'lib64', 'share');
        push @lib_subs, File::Spec->catdir('lib', "$garch-linux-gnu")
            if $os eq 'linux' && defined $garch;

        for my $pfx ($self->effective_prefixes($abi, %opts)) {
            my @search_dirs;
            for my $ls (@lib_subs) {
                push @search_dirs,
                    File::Spec->catdir($pfx, $ls, 'cmake', $pkg),
                    File::Spec->catdir($pfx, $ls, 'cmake', $lpkg),
                    File::Spec->catdir($pfx, $ls, $pkg, 'cmake'),
                    File::Spec->catdir($pfx, $ls, $lpkg, 'cmake');
            }
            push @search_dirs, File::Spec->catdir($pfx, 'cmake');

            for my $dir (dedup_dirs(@search_dirs)) {
                my @cfg_names = ("${pkg}Config.cmake", "${lpkg}-config.cmake");
                my @ver_names = ("${pkg}ConfigVersion.cmake", "${lpkg}-config-version.cmake");

                my $found_cfg;
                for my $cn (@cfg_names) {
                    my $p = File::Spec->catfile($dir, $cn);
                    if (-f $p) {
                        $found_cfg = $p;
                        last;
                    }
                }
                next unless defined $found_cfg;

                my $ver;
                for my $vn (@ver_names) {
                    $ver = parse_version_file(File::Spec->catfile($dir, $vn));
                    last if defined $ver;
                }

                my (@inc, @lib_d);
                my $inc_p = File::Spec->catdir($pfx, 'include');
                push @inc, $inc_p if -d $inc_p;

                for my $ls (@lib_subs) {
                    next if $ls eq 'share';
                    my $lp = File::Spec->catdir($pfx, $ls);
                    push @lib_d, $lp if -d $lp;
                }

                return {
                    version           => $ver,
                    prefix            => $pfx,
                    include_dirs      => \@inc,
                    lib_dirs          => \@lib_d,
                    cmake_prefix_dirs => [$pfx],
                    config_file       => $found_cfg,
                };
            }
        }
        return undef;
    }

    method info ($spec, %opts) {
        my $abi   = $opts{abi} // { os => $HOST_OS, arch => $HOST_ARCH };
        my $cross = is_cross_abi($abi);
        my $pkg   = $spec->name;

        # 1. Pure-Perl *Config.cmake scanner (works without cmake binary and across sysroots)
        if (my $found = $self->_find_config_package($pkg, $abi, %opts)) {
            if ($spec->has_version) {
                return undef unless defined($found->{version}) && $spec->matches_version($found->{version});
            }
            return Exotic::Receipt->new(
                name              => $pkg,
                version           => $found->{version},
                kind              => 'library',
                source            => 'system',
                provider          => $self->id,
                prefix            => $found->{prefix},
                include_dirs      => $found->{include_dirs},
                lib_dirs          => $found->{lib_dirs},
                cmake_prefix_dirs => $found->{cmake_prefix_dirs},
            );
        }

        # 2. Optional cmake --find-package CLI probe (host only; cannot verify arbitrary versions reliably)
        if (!$cross && ($opts{use_cmake_cli} // $use_cmake_cli) && !$spec->has_version) {
            my $cmake = $self->find_bin('cmake');
            if (defined $cmake) {
                my $cid  = norm_os($abi->{os}) eq 'darwin' ? 'Clang' : 'GNU';
                my $lang = $opts{language} // 'CXX';

                my ($cout, $crc) = $self->capture(
                    $cmake, '--find-package', "-DNAME=$pkg",
                    "-DCOMPILER_ID=$cid", "-DLANGUAGE=$lang", '-DMODE=COMPILE',
                );
                my ($lout, $lrc) = $self->capture(
                    $cmake, '--find-package', "-DNAME=$pkg",
                    "-DCOMPILER_ID=$cid", "-DLANGUAGE=$lang", '-DMODE=LINK',
                );

                if ($crc == 0 && $lrc == 0) {
                    my (@inc, @def, @cflags, @ldirs, @libs, @ldflags);
                    parse_flags_into($cout, \@inc, \@def, \@cflags, \@ldirs, \@libs, \@ldflags);
                    parse_flags_into($lout, \@inc, \@def, \@cflags, \@ldirs, \@libs, \@ldflags);

                    return Exotic::Receipt->new(
                        name         => $pkg,
                        kind         => (@libs || @ldflags) ? 'library' : 'header_only',
                        source       => 'system',
                        provider     => $self->id,
                        include_dirs => \@inc,
                        defines      => \@def,
                        cflags       => \@cflags,
                        lib_dirs     => \@ldirs,
                        libs         => \@libs,
                        ldflags      => \@ldflags,
                    );
                }
            }
        }

        return undef;
    }

    method install ($spec, %opts) {
        return $self->info($spec, %opts)
            // die "Package '" . $spec->to_string . "' not found via cmake discovery\n";
    }
}
