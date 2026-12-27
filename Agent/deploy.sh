#!/bin/bash
# Installs the agent on another machine over SSH and prints its pairing link.
# Usage: Agent/deploy.sh [--user] HOST [agent options, such as --port 7717 or --bind 100.64.0.5]
#
# By default the agent starts at boot, which needs sudo on the other machine. With --user it is
# installed for the logged-in user only. Build the agent first with Agent/build.sh.
set -euo pipefail
sudo="sudo"
if [[ "${1:-}" == "--user" ]]; then sudo=""; shift; fi
host="${1:?Usage: Agent/deploy.sh [--user] HOST [options]}"
shift
if [[ "$host" == -* ]]; then echo "The host comes before the agent options" >&2; exit 2; fi
folder="$(cd -- "$(dirname -- "$0")/../dist/agent" && pwd)"

case "$(ssh -- "$host" uname -sm)" in
"Darwin "*) binary=memory-lens-agent-macos ;;
"Linux x86_64") binary=memory-lens-agent-linux-x86_64 ;;
"Linux aarch64" | "Linux arm64") binary=memory-lens-agent-linux-aarch64 ;;
*) echo "No agent is built for this system: $(ssh -- "$host" uname -sm)" >&2; exit 1 ;;
esac

remote="$(ssh -- "$host" mktemp -d)"
trap 'ssh -- "$host" rm -rf -- "$(printf %q "$remote")"' EXIT
scp -q -- "$folder/$binary" "$host:$remote/memory-lens-agent"
command="$sudo $(printf '%q ' "$remote/memory-lens-agent" install "$@")"
# A terminal lets sudo ask for its password.
ssh -t -- "$host" "$command"
