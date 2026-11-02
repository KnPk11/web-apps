#!/bin/sh
# Kept for the convert hook. The folder lifetime lives in
# copyparty-lifetime-policy.sh and applies to every file.
exec /usr/local/bin/copyparty-lifetime-policy.sh "$@"

