#!/bin/sh
# fleet: can a headless Chromium start in this image? (BREAK-IT pod-browser-cannot-start)
# Usage: browser-libs.sh        exit 0 = every library and font below is here
#                               exit 1 = one stderr line per thing missing
#
# The image preinstalls the playwright MCP server and every session is handed it,
# but a pod runs as its login with every capability dropped: nothing can be
# apt-installed at run time, so what the browser links must be in the image. The
# Dockerfile runs this at build time (a base image or a package rename that drops
# one fails the build, not somebody's session); in a pod it answers «is it the
# image?» before anybody reads a launch error.
#
# SONAMES is what `ldd` prints for Playwright's Chromium build (chrome and
# chrome-headless-shell): the twenty a live pod listed `not found` on 2026-11-29,
# then the rest of the set Playwright names for Debian 13. The package of each is
# pinned beside it in bin/fleet-node-linux-selftest.py (BROWSER_SONAMES).
set -u
SONAMES='libglib-2.0.so.0 libgobject-2.0.so.0 libgio-2.0.so.0 libnspr4.so libnss3.so
libnssutil3.so libsmime3.so libatk-1.0.so.0 libatk-bridge-2.0.so.0 libdbus-1.so.3
libcups.so.2 libxcb.so.1 libxkbcommon.so.0 libasound.so.2 libgbm.so.1 libX11.so.6
libXext.so.6 libcairo.so.2 libpango-1.0.so.0 libXcomposite.so.1
libXdamage.so.1 libXfixes.so.3 libXrandr.so.2 libdrm.so.2 libatspi.so.0
libexpat.so.1 libudev.so.1'
PATH="$PATH:/usr/sbin:/sbin"
bad=0
cache=$(ldconfig -p 2>/dev/null) || cache=''
[ -n "$cache" ] || { echo 'browser-libs: ldconfig -p printed nothing' >&2; exit 1; }
tab=$(printf '\t')
for so in $SONAMES; do
  # a cache line is «<tab>libnss3.so (libc6,x86-64) => /usr/lib/…»
  case "$cache" in
    *"$tab$so ("*) ;;
    *) echo "browser-libs: $so is not in the linker cache" >&2; bad=1 ;;
  esac
done
# a page with no font renders boxes: one Latin family, one that covers Chinese
for lang in en zh; do
  [ -n "$(fc-list ":lang=$lang" family 2>/dev/null)" ] \
    || { echo "browser-libs: no font covers lang=$lang (fontconfig)" >&2; bad=1; }
done
[ "$bad" = 0 ] || exit 1
echo "browser-libs: ok ($(echo "$SONAMES" | wc -w | tr -d ' ') libraries, fonts en zh)"
