#!/bin/bash
# fleet-secrets.sh — `fleet secrets …`: your own secrets (gh token, secrets.env
# values, git identity) kept once at the hub and applied on every login of
# yours on a trusted machine. The work is bin/fleet-person-secrets.py.
exec python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fleet-person-secrets.py" "$@"
