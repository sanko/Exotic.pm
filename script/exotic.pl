#!/usr/bin/env perl
use v5.40;
use FindBin qw($RealBin);
use lib "$RealBin/../lib";
use Exotic::CLI ();
#
exit Exotic::CLI->new->run(@ARGV);
