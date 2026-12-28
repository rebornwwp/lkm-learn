#!/usr/bin/env bash
# SSH into the running demo VM. Usage: ./ssh-vm.sh [remote command ...]
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec ssh -F "$ROOT_DIR/run/ssh_config" lkm "$@"
