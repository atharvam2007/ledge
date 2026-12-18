# Ledge now-playing helper launcher.
# Since macOS 15.4, mediaremoted only serves now-playing data to entitled
# processes. /usr/bin/perl is one, so Ledge runs this script with it, and the
# script loads Ledge's own small library (libledgemedia.dylib), which talks to
# MediaRemote and streams JSON lines on stdout. Commands arrive on stdin.
# Usage: /usr/bin/perl ledge-media.pl /path/to/libledgemedia.dylib
use strict;
use warnings;
use DynaLoader;

my $lib = shift @ARGV or die "usage: ledge-media.pl <libledgemedia.dylib>\n";
my $handle = DynaLoader::dl_load_file($lib, 0) or die DynaLoader::dl_error();
my $symbol = DynaLoader::dl_find_symbol($handle, "ledge_media_stream") or die DynaLoader::dl_error();
DynaLoader::dl_install_xsub("main::ledge_media_stream", $symbol);
ledge_media_stream();   # never returns; exits when stdin closes
