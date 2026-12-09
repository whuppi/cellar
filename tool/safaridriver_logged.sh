#!/bin/sh
# Temporary: safaridriver with its own diagnostics on, and what it was asked.
echo "safaridriver started with: $*" >> /tmp/safaridriver-args.log
exec /usr/bin/safaridriver --diagnose "$@"
