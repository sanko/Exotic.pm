use v5.40;
use Test2::V0;
use File::Temp qw(tempdir);
use blib;
use Exotic           ();
use Exotic::CLI      ();
use Exotic::Resolver ();
use Exotic::Store    ();
subtest 'Platform-aware provider filtering across Windows, Linux & Darwin' => sub {
    my $resolver = Exotic::Resolver->new( store => Exotic::Store->new( root => tempdir( CLEANUP => 1 ) ) );
    Exotic->set_resolver($resolver);
    my @win = map { $_->{id} } Exotic->providers( os => 'windows' );
    ok( ( grep { $_ eq 'scoop' } @win ),   'Windows includes scoop' );
    ok( ( grep { $_ eq 'pacman' } @win ),  'Windows includes pacman (MSYS2)' );
    ok( !( grep { $_ eq 'apt' } @win ),    'Windows excludes apt' );
    ok( !( grep { $_ eq 'dnf' } @win ),    'Windows excludes dnf' );
    ok( !( grep { $_ eq 'apk' } @win ),    'Windows excludes apk' );
    ok( !( grep { $_ eq 'zypper' } @win ), 'Windows excludes zypper' );
    ok( !( grep { $_ eq 'brew' } @win ),   'Windows excludes brew' );
    my @lin = map { $_->{id} } Exotic->providers( os => 'linux' );
    ok( ( grep { $_ eq 'apt' } @lin ),    'Linux includes apt' );
    ok( ( grep { $_ eq 'dnf' } @lin ),    'Linux includes dnf' );
    ok( ( grep { $_ eq 'pacman' } @lin ), 'Linux includes pacman' );
    ok( ( grep { $_ eq 'brew' } @lin ),   'Linux includes brew' );
    ok( !( grep { $_ eq 'scoop' } @lin ), 'Linux excludes scoop' );
    my @dar = map { $_->{id} } Exotic->providers( os => 'darwin' );
    ok( ( grep { $_ eq 'brew' } @dar ),   'macOS includes brew' );
    ok( !( grep { $_ eq 'scoop' } @dar ), 'macOS excludes scoop' );
    ok( !( grep { $_ eq 'apt' } @dar ),   'macOS excludes apt' );
    my @all = map { $_->{id} } Exotic->providers( all => true );
    ok( ( grep { $_ eq 'scoop' } @all ) && ( grep { $_ eq 'apt' } @all ), 'all => true returns every registered provider' );

    # CLI flags: providers --target linux-x86_64 and providers --all
    my sub run_cli (@argv) {
        my $out = '';
        open my $ofh, '>', \$out or die $!;
        my $rc = Exotic::CLI->new( out => $ofh, err => \*STDERR )->run(@argv);
        close $ofh;
        return ( $rc, $out );
    }
    my ( $rc1, $o1 ) = run_cli( 'providers', '--target', 'windows-x86_64' );
    is $rc1, 0, 'providers --target windows exited 0';
    like $o1,   qr/\bscoop\b/, 'CLI windows view includes scoop';
    unlike $o1, qr/\bapt\b/,   'CLI windows view hides apt';
    my ( $rc2, $o2 ) = run_cli( 'providers', '--all', '--target', 'windows-x86_64' );
    is $rc2, 0, 'providers --all exited 0';
    like $o2, qr/apt\s+unsupported-os/, 'CLI --all marks apt as unsupported-os on Windows';
    Exotic->reset_resolver;
};
done_testing;
