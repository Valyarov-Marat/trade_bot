#!/usr/bin/env bash
# Supervisor for Track C (newcomer pump-fade, demo). Keeps the pwsh runner alive; restarts on
# exit; stops on STOP_ALL or track-C/STOP. Pass extra args through (e.g. -Live to go live).
cd ~/tbot || exit 1
mkdir -p track-C/logs server
while [ ! -f ~/tbot/STOP_ALL ] && [ ! -f ~/tbot/track-C/STOP ]; do
  pwsh -NoProfile -File track-C/newcomers.ps1 "$@"
  rc=$?
  echo "$(date -u +%FT%TZ) trackC exited rc=$rc -> restart in 10s" >> server/trackC-supervisor.log
  { [ -f ~/tbot/STOP_ALL ] || [ -f ~/tbot/track-C/STOP ]; } && break
  sleep 10
done
echo "$(date -u +%FT%TZ) trackC supervisor stopped" >> server/trackC-supervisor.log
