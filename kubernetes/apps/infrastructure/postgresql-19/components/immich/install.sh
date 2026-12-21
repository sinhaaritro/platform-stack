#!/bin/sh
set -e

apt-get update
apt-get install -y ca-certificates wget postgresql-19-pgvector
wget -4 -q --timeout=15 --tries=5 -O /tmp/vchord.deb https://github.com/pgsty/vchord/releases/download/1.5.0/postgresql-19-vchord_1.5.0-1_amd64.deb
apt-get install -y /tmp/vchord.deb
rm -f /tmp/vchord.deb

PRELOAD_LIBS="${PRELOAD_LIBS:+$PRELOAD_LIBS,}vchord,vector"
