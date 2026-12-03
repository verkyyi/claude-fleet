#!/bin/sh
# The runner image's OS packages, in ONE layer (Dockerfile): what both images
# need, plus the extra packages named as arguments (the ACK image: iptables for
# its egress guard). Perl goes in the same layer — git depends on it only for its
# Perl scripts — so it costs no bytes; anything apt must install comes before it
# (a removed Perl leaves git's dependency broken for a later apt run).
set -eu
apt-get update
apt-get install -y --no-install-recommends ca-certificates git curl python3 bubblewrap socat "$@"
dpkg --remove --force-depends perl perl-modules-5.36 libperl5.36 liberror-perl
rm -rf /var/lib/apt/lists/* /usr/share/doc /usr/share/man /usr/share/info /usr/share/locale
git --version
python3 -c "import json, ssl"
for p in "$@"; do
  case "$p" in
    iptables) iptables-nft-restore --version >/dev/null; iptables-legacy-restore --version >/dev/null ;;
  esac
done
