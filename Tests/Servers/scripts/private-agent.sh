#!/bin/sh
# Runs an ssh-agent of its own that holds one key, until standard input ends.
#
# usage: private-agent.sh <socket> <private key file>
#
# Prints "ready" when the key is loaded. It never talks to the agent of SSH_AUTH_SOCK, and reads nothing from ~/.ssh.
set -eu

if [ $# -ne 2 ]; then
    echo "usage: private-agent.sh <socket> <private key file>" >&2
    exit 64
fi

# In the foreground (-D), so that its process id is known and only this agent is ended.
ssh-agent -D -a "$1" >/dev/null &
agent=$!
trap 'kill "$agent" 2>/dev/null; wait "$agent" 2>/dev/null || true' EXIT
trap 'exit 1' HUP INT TERM

tries=0
until [ -S "$1" ]; do
    tries=$((tries + 1))
    if [ "$tries" -gt 500 ] || ! kill -0 "$agent" 2>/dev/null; then
        echo "private-agent: ssh-agent did not start" >&2
        exit 1
    fi
    sleep 0.01
done

SSH_AUTH_SOCK=$1 ssh-add -q "$2" </dev/null
echo ready
cat >/dev/null
