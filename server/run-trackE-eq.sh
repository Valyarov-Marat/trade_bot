#!/usr/bin/env bash
# Supervisor for Track E (equity daily-trend, demo). Signal from underlying equity (Yahoo),
# execute on Bybit tokenized perps. Keeps the pwsh runner alive. Pass -Live to trade (needs the
# tokenized-stock trading agreement accepted on the account, else Bybit retCode 110126).
cd ~/tbot || exit 1
mkdir -p track-E/logs server
while [ ! -f ~/tbot/STOP_ALL ] && [ ! -f ~/tbot/track-E/STOP ]; do
  pwsh -NoProfile -File track-E/equity-trend.ps1 "$@"
  echo "$(date -u +%FT%TZ) trackE-eq exited rc=$? -> restart in 15s" >> server/trackE-supervisor.log
  { [ -f ~/tbot/STOP_ALL ] || [ -f ~/tbot/track-E/STOP ]; } && break
  sleep 15
done
echo "$(date -u +%FT%TZ) trackE-eq supervisor stopped" >> server/trackE-supervisor.log
