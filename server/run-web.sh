#!/usr/bin/env bash
# Supervisor for the READ-ONLY dashboard (safe to expose; no controls).
cd ~/tbot || exit 1
mkdir -p logs server
while [ ! -f ~/tbot/STOP_WEB ]; do
  pwsh -NoProfile -File tbot-web.ps1 -ReadOnly -Bind '127.0.0.1'
  echo "$(date -u +%FT%TZ) web exited rc=$? -> restart in 5s" >> server/supervisor.log
  [ -f ~/tbot/STOP_WEB ] && break
  sleep 5
done
echo "$(date -u +%FT%TZ) web supervisor stopped (STOP_WEB)" >> server/supervisor.log
