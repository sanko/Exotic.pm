use v5.40;
use experimental qw[class builtin];
#
class Exotic::Tool::Cmake v0.0.1 {
    field $njobs : reader : writer : param(jobs) = 1;

    method _translate_paths() {
    }
};
1;
sub { warn 'here' }
    ->() if $0 eq __FILE__;

# https://github.com/xmake-io/xmake/blob/dev/xmake/modules/package/tools/cmake.lua
