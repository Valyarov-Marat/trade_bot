#!/usr/bin/env bash
# Supervisor for one tbot Track A config: loads demo keys, runs, auto-restarts on exit.
cd ~/tbot || exit 1
CFG="$1"
SEC=config/secrets.example.env; [ -f config/secrets.env ] && SEC=config/secrets.env
set -a; source <(grep -E '^[[:space:]]*TBOT_[A-Z0-9_]+=' "$SEC"); set +a
mkdir -p server
while [ ! -f ~/tbot/STOP_ALL ]; do
  ./build/tbot --config "$CFG"
  rc=$?
  echo "$(date -u +%FT%TZ) tbot[$CFG] exited rc=$rc -> restart in 5s" >> server/supervisor.log
  [ -f ~/tbot/STOP_ALL ] && break
  sleep 5
done
echo "$(date -u +%FT%TZ) tbot[$CFG] supervisor stopped (STOP_ALL)" >> server/supervisor.log
