use v5.40;
use ExtUtils::MakeMaker;
use Exotic qw(xs_args);

WriteMakefile(
    NAME             => 'Exotic::Demo::Zlib',
    VERSION_FROM     => 'lib/Exotic/Demo/Zlib.pm',
    MIN_PERL_VERSION => '5.040',
    xs_args('zlib@^1.3[-shared]', static => true),
);
