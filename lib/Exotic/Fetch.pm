use v5.40;
use experimental qw(class builtin);

class Exotic::Fetch {
    use Archive::Tar          ();
    use Digest::SHA           ();
    use File::Basename        qw(basename dirname);
    use File::Copy            qw(copy);
    use File::Path            qw(make_path);
    use File::Spec            ();
    use HTTP::Tiny            ();
    use IO::Uncompress::Unzip qw($UnzipError);
    #
    field $download_dir : param : reader = undef;
    field $http_client  : param = undef;
    field $offline      : param = undef;
    field $os           : param = $^O;
    field $git_bin :param :reader = undef;

    #
    my sub default_download_dir () {
        if ( defined $ENV{EXOTIC_CACHE} && $ENV{EXOTIC_CACHE} ne '' ) {
            return File::Spec->catdir( $ENV{EXOTIC_CACHE}, 'downloads' );
        }
        if ( $^O eq 'MSWin32' ) {
            my $base = $ENV{LOCALAPPDATA} // $ENV{USERPROFILE};
            return
                defined($base) &&
                $base ne '' ? File::Spec->catdir( $base, 'exotic', 'cache', 'downloads' ) :
                File::Spec->catdir( File::Spec->tmpdir, 'exotic', 'downloads' );
        }
        my $xdg = $ENV{XDG_CACHE_HOME};
        return
            defined($xdg) &&
            $xdg ne '' ? File::Spec->catdir( $xdg, 'exotic', 'downloads' ) :
            ( defined( $ENV{HOME} ) &&
                $ENV{HOME} ne '' ? File::Spec->catdir( $ENV{HOME}, '.cache', 'exotic', 'downloads' ) :
                File::Spec->catdir( File::Spec->tmpdir, 'exotic', 'downloads' ) );
    }
    my sub find_bin ( $bin, $target_os = $^O ) {
        my $sep  = $target_os eq 'MSWin32' ? ';' : ':';
        my @exts = ('');
        if ( $target_os eq 'MSWin32' && $bin !~ /\.[A-Za-z0-9]+\z/ ) {
            my $pathext = $ENV{PATHEXT} // '.COM;.EXE;.BAT;.CMD';
            @exts = ( '', split /;/, $pathext );
        }
        for my $dir ( split /\Q$sep\E/, ( $ENV{PATH} // '' ) ) {
            next unless defined $dir && $dir ne '';
            for my $ext (@exts) {
                my $p = File::Spec->catfile( $dir, "$bin$ext" );
                return $p if -f $p && !-d $p && ( -x $p || ( $target_os eq 'MSWin32' && $ext ne '' ) );
            }
        }
        return undef;
    }
    my sub decode_file_uri ( $uri, $target_os = $^O ) {
        my $p = $uri;
        $p =~ s{\Afile://(?:localhost)?}{}i;
        $p =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
        if ( $target_os eq 'MSWin32' && $p =~ m{\A/+([A-Za-z]:.*)\z} ) {
            $p = $1;
        }
        return File::Spec->canonpath($p);
    }
    my sub sanitize_archive_entry ( $raw_path, $strip = 0 ) {
        return undef unless defined $raw_path && $raw_path ne '';
        my $p = $raw_path;
        $p =~ s{\\}{/}g;
        die "Unsafe absolute path in archive: '$raw_path'\n" if $p =~ m{\A/} || $p =~ m{\A[A-Za-z]:};
        my @parts = grep { $_ ne '' && $_ ne '.' } split m{/}, $p;
        for my $seg (@parts) {
            die "Unsafe path traversal '..' in archive: '$raw_path'\n" if $seg eq '..';
        }
        return undef if @parts <= $strip;
        splice @parts, 0, $strip if $strip > 0;
        return File::Spec->catfile(@parts);
    }
    my sub detect_format ($archive) {
        my $lc = lc($archive);
        return 'tar.gz'  if $lc =~ /\.(?:tar\.gz|tgz)\z/;
        return 'tar.bz2' if $lc =~ /\.(?:tar\.bz2|tbz2?)\z/;
        return 'tar.xz'  if $lc =~ /\.(?:tar\.xz|txz)\z/;
        return 'tar'     if $lc =~ /\.tar\z/;
        return 'zip'     if $lc =~ /\.zip\z/;
        return '7z'      if $lc =~ /\.7z\z/;
        die "Cannot determine archive format for '$archive'\n";
    }
    ADJUST {
        $download_dir = File::Spec->canonpath($download_dir // default_download_dir());
         $offline    //= ($ENV{EXOTIC_OFFLINE} ? true : false);
         $git_bin    //= find_bin('git', $os);
    }

    method sha256_file ($file) {
        die "File '$file' does not exist\n" unless defined $file && -f $file;
        return Digest::SHA->new(256)->addfile( $file, 'b' )->hexdigest;
    }

    method verify_sha256 ( $file, $expected ) {
        die "Expected SHA-256 digest must be non-empty\n" unless defined $expected && $expected =~ /\S/;
        my $want   = lc( trim($expected) );
        my $actual = lc( $self->sha256_file($file) );
        if ( $actual ne $want ) {
            die "SHA-256 mismatch for '$file': expected $want, got $actual\n";
        }
        return true;
    }

    method _download_via_os_tool ( $url, $tmp_dest ) {
        if ( my $curl = find_bin( 'curl', $os ) ) {
            return system( $curl, '-fsSL', '-o', $tmp_dest, $url ) == 0;
        }
        if ( my $wget = find_bin( 'wget', $os ) ) {
            return system( $wget, '-q', '-O', $tmp_dest, $url ) == 0;
        }
        if ( my $fetch = find_bin( 'fetch', $os ) ) {
            return system( $fetch, '-q', '-o', $tmp_dest, $url ) == 0;
        }
        if ( $os eq 'MSWin32' ) {
            if ( my $ps = find_bin( 'powershell', $os ) ) {
                ( my $u_esc = $url )      =~ s/'/''/g;
                ( my $d_esc = $tmp_dest ) =~ s/'/''/g;
                return system( $ps, '-NoProfile', '-Command', "Invoke-WebRequest -UseBasicParsing -Uri '$u_esc' -OutFile '$d_esc'" ) == 0;
            }
        }
        return false;
    }

    method download ( $url, $dest, %opts ) {
        die "URL must be non-empty\n"  unless defined $url  && $url  =~ /\S/;
        die "Dest must be non-empty\n" unless defined $dest && $dest =~ /\S/;
        if ( defined $opts{sha256} && -f $dest ) {
            my $ok = false;
            try { $ok = $self->verify_sha256( $dest, $opts{sha256} ) } catch ($e) {
                $ok = false
            }
            return $dest if $ok;
        }
        my $parent = dirname($dest);
        make_path($parent) unless -d $parent;
        my $tmp = "$dest.tmp.$$";
        try {
            if ( $url =~ m{\Afile://}i || -f $url ) {
                my $src = $url =~ m{\Afile://}i ? decode_file_uri( $url, $os ) : $url;
                die "Local source '$src' does not exist\n" unless -f $src;
                copy( $src, $tmp ) or die "Failed to copy '$src' to '$tmp': $!\n";
            }
            else {
                die "Cannot download '$url' in offline mode\n" if $offline && !defined($http_client);
                my $client = $http_client // HTTP::Tiny->new( verify_SSL => 1, timeout => 30 );
                my $res    = $client->mirror( $url, $tmp );
                if ( !$res->{success} ) {

                    # Fall back to OS downloader if HTTP::Tiny lacks IO::Socket::SSL
                    my $is_ssl_gap = ( $res->{status} // 0 ) == 599 && ( $res->{content} // '' ) =~ /IO::Socket::SSL|SSL/i;
                    if ( !defined($http_client) && $is_ssl_gap && $self->_download_via_os_tool( $url, $tmp ) ) {

                        # Fallback succeeded
                    }
                    else {
                        die "Failed to download '$url': HTTP $res->{status} " . ( $res->{reason} // '' ) . "\n";
                    }
                }
            }
            $self->verify_sha256( $tmp, $opts{sha256} ) if defined $opts{sha256};
            rename $tmp, $dest or die "Failed to finalize download '$dest': $!\n";
        }
        catch ($err) {
            unlink $tmp if -f $tmp;
            die $err;
        }
        return $dest;
    }

    method fetch ( $url, %opts ) {
        my $fname = $opts{filename};
        if ( !defined $fname ) {
            ( my $clean = $url ) =~ s/[?#].*\z//;
            $fname = basename($clean);
            $fname = 'archive.bin' unless defined $fname && $fname =~ /\S/;
        }
        my $prefix = defined $opts{sha256} ? substr( lc( trim( $opts{sha256} ) ), 0, 12 ) . '-' : '';
        my $dest   = File::Spec->catfile( $download_dir, "$prefix$fname" );
        return $self->download( $url, $dest, %opts );
    }

    method is_git_url ($url) {
            return false unless defined $url && $url =~ /\S/;
            return true  if $url =~ m{\Agit(?:\+[a-z0-9_-]+)?://}i;
            return true  if $url =~ m{\Agit@[^:]+:.+\.git\z}i;
            return true  if $url =~ m{\.git\z}i;
            return false;
        }

      method run_git ($dir, @args) {
          my $bin = $git_bin // die "git binary not found on PATH\n";
          my @cmd = (defined $dir ? ($bin, '-C', $dir, @args) : ($bin, @args));
          my $rc  = system(@cmd);
          die "git command failed (exit " . ($rc >> 8) . "): @cmd\n" unless $rc == 0;
          return true;
      }

      method capture_git ($dir, @args) {
          my $bin = $git_bin // return ('', -1);
          my @cmd = (defined $dir ? ($bin, '-C', $dir, @args) : ($bin, @args));
          open my $old_err, '>&', \*STDERR;
          open STDERR, '>', File::Spec->devnull;
          my $ok = open my $fh, '-|', @cmd;
          open STDERR, '>&', $old_err if $old_err;
          return ('', -1) unless $ok;
          local $/;
          my $out = <$fh> // '';
          close $fh;
          return (trim($out), $? >> 8);
      }

      method git_head_commit ($dir) {
          my ($out, $rc) = $self->capture_git($dir, 'rev-parse', 'HEAD');
          return $rc == 0 && $out =~ /\A[0-9a-f]{40}\z/i ? $out : undef;
      }

      method checkout_git ($url, $dest_dir, %opts) {
              die "Git URL must be non-empty\n" unless defined $url && $url =~ /\S/;
              die "Destination directory must be non-empty\n" unless defined $dest_dir && $dest_dir =~ /\S/;

              my $is_local = ($url =~ m{\Afile://}i || -d $url);
              die "Cannot clone remote git repository '$url' in offline mode\n"
                  if $offline && !$is_local;

              my $clean_url = $url;
              $clean_url =~ s{\Agit\+([a-z0-9_-]+://.+)}{$1}i;

              # Keep file:// URIs (or convert local directories to file://) so git honors --depth on local repos
              if ($clean_url !~ m{://} && -d $clean_url) {
                  (my $p = File::Spec->rel2abs($clean_url)) =~ s{\\}{/}g;
                  $clean_url = $p =~ m{\A/} ? "file://$p" : "file:///$p";
              }

              my $ref        = $opts{ref} // $opts{commit} // $opts{tag} // $opts{branch};
              my $depth      = $opts{depth} // 1;
              my $submodules = $opts{submodules} // true;

              make_path($dest_dir) unless -d $dest_dir;

              my @base_clone = (
                  $git_bin,
                  '-c', 'advice.detachedHead=false',
                  'clone', '--quiet', '--depth', $depth,
              );

              my $cloned = false;
              if (defined $ref && $ref ne '') {
                  # Try shallow clone targeting branch/tag directly
                  my @clone = (@base_clone, '--branch', $ref, $clean_url, $dest_dir);
                  $cloned = (system(@clone) == 0);

                  if (!$cloned) {
                      # Fall back to init + fetch for commit SHAs
                      $self->run_git($dest_dir, 'init', '--quiet');
                      $self->run_git($dest_dir, 'remote', 'add', 'origin', $clean_url);
                      $self->run_git($dest_dir, 'fetch', '--quiet', '--depth', $depth, 'origin', $ref);
                      $self->run_git($dest_dir, '-c', 'advice.detachedHead=false', 'checkout', '--quiet', 'FETCH_HEAD');
                      $cloned = true;
                  }
              }
              else {
                  $self->run_git(undef, '-c', 'advice.detachedHead=false', 'clone', '--quiet', '--depth', $depth, $clean_url, $dest_dir);
                  $cloned = true;
              }

              if ($submodules && -f File::Spec->catfile($dest_dir, '.gitmodules')) {
                  $self->run_git($dest_dir, 'submodule', 'update', '--init', '--recursive', '--depth', $depth);
              }

              return $self->git_head_commit($dest_dir);
          }
    method _extract_tar ( $archive, $dest_dir, $strip ) {
        my $tar = Archive::Tar->new;
        $tar->read($archive) or die "Failed to read tar archive '$archive': " . ( $tar->error // 'unknown error' ) . "\n";
        my @extracted;
        for my $entry ( $tar->get_files ) {
            my $rel = sanitize_archive_entry( $entry->full_path, $strip );
            next unless defined $rel;
            my $out = File::Spec->catfile( $dest_dir, $rel );
            if ( $entry->is_dir ) {
                make_path($out) unless -d $out;
            }
            elsif ( $entry->is_symlink ) {
                my $target = $entry->linkname;
                die "Unsafe symlink target '$target' in '$archive'\n"
                    if $target =~ m{\A/} || $target =~ m{\A[A-Za-z]:} || $target =~ m{(?:\A|[/\\])\.\.(?:[/\\]|\z)};
                my $pdir = dirname($out);
                make_path($pdir) unless -d $pdir;
                if ( $os ne 'MSWin32' ) {
                    unlink $out if -l $out || -e $out;
                    symlink $target, $out or die "Failed to create symlink '$out': $!\n";
                }
                push @extracted, $rel;
            }
            elsif ( $entry->is_file ) {
                my $pdir = dirname($out);
                make_path($pdir) unless -d $pdir;
                open my $fh, '>:raw', $out or die "Cannot write '$out': $!\n";
                print {$fh} $entry->get_content;
                close $fh;
                if ( $os ne 'MSWin32' && defined $entry->mode ) {
                    chmod( $entry->mode & 0777, $out );
                }
                push @extracted, $rel;
            }
        }
        return @extracted;
    }

    method _extract_zip ( $archive, $dest_dir, $strip ) {
        my $u = IO::Uncompress::Unzip->new($archive) or die "Failed to open zip archive '$archive': $UnzipError\n";
        my @extracted;
        my $status = 1;
        while ( $status > 0 ) {
            my $hdr      = $u->getHeaderInfo() // last;
            my $raw_name = $hdr->{Name};
            my $is_dir   = defined($raw_name) && $raw_name =~ m{[\\/]\z};
            my $rel      = sanitize_archive_entry( $raw_name, $strip );
            if ( defined $rel ) {
                my $out = File::Spec->catfile( $dest_dir, $rel );
                if ($is_dir) {
                    make_path($out) unless -d $out;
                }
                else {
                    my $pdir = dirname($out);
                    make_path($pdir) unless -d $pdir;
                    open my $fh, '>:raw', $out or die "Cannot write '$out': $!\n";
                    my $buf;
                    while (1) {
                        my $n = $u->read( $buf, 65536 );
                        die "Zip read error in '$archive': $UnzipError\n" if !defined($n) || $n < 0;
                        last                                              if $n == 0;
                        print {$fh} $buf;
                    }
                    close $fh;
                    push @extracted, $rel;
                }
            }
            $status = $u->nextStream();
            die "Zip stream error in '$archive': $UnzipError\n" if $status < 0;
        }
        return @extracted;
    }

    method _extract_external ( $archive, $dest_dir, $format, $strip ) {
        if ( $format eq 'tar.xz' ) {
            my $tar = find_bin( 'tar', $os ) // die "Cannot extract '$archive': external 'tar' not found\n";
            my @cmd = ( $tar, '-xf', $archive, '-C', $dest_dir );
            push @cmd, "--strip-components=$strip" if $strip > 0;
            system(@cmd) == 0 or die "tar failed extracting '$archive'\n";
            return ();
        }
        if ( $format eq '7z' ) {
            my $sevenz = find_bin( '7z', $os ) // find_bin( '7za', $os ) // die "Cannot extract '$archive': external '7z' not found\n";
            die "strip_components is not supported for .7z fallback yet\n" if $strip > 0;
            system( $sevenz, 'x', '-y', "-o$dest_dir", $archive ) == 0 or die "7z failed extracting '$archive'\n";
            return ();
        }
        die "Unsupported archive format '$format'\n";
    }

    method extract ( $archive, $dest_dir, %opts ) {
        die "Archive '$archive' does not exist\n"       unless defined $archive  && -f $archive;
        die "Destination directory must be non-empty\n" unless defined $dest_dir && $dest_dir =~ /\S/;
        my $strip  = $opts{strip_components} // 0;
        my $format = $opts{format}           // detect_format($archive);
        make_path($dest_dir) unless -d $dest_dir;
        if ( $format eq 'tar' || $format eq 'tar.gz' || $format eq 'tar.bz2' ) {
            return $self->_extract_tar( $archive, $dest_dir, $strip );
        }
        if ( $format eq 'zip' ) {
            return $self->_extract_zip( $archive, $dest_dir, $strip );
        }
        return $self->_extract_external( $archive, $dest_dir, $format, $strip );
    }

    method fetch_and_extract ( $url, $dest_dir, %opts ) {
        my $archive = $self->fetch( $url, sha256 => $opts{sha256}, filename => $opts{filename} );
        return $self->extract( $archive, $dest_dir, strip_components => $opts{strip_components} // 0, format => $opts{format} );
    }
}
