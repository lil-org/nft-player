#!/bin/sh
set -eu
exec /usr/bin/python3 -B "$(dirname "$0")/vm/runner.py" "$@"
