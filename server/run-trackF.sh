#!/usr/bin/env bash
# Supervisor for Track F (VRP options bot on Bybit). DRY-RUN by default (public option chain, no keys,
# no orders): logs the rich-vol GATE + the candidate ATM straddle + intended delta-hedge, and grows the
# IV history for the gate median. Pass -Real ONLY when options are enabled AND margin is funded on the
# account (a $15 account fails the real preflight by design). Stop: touch ~/tbot/track-F/STOP.
cd ~/tbot || exit 1
mkdir -p track-F/logs server
while [ ! -f ~/tbot/STOP_ALL ] && [ ! -f ~/tbot/track-F/STOP ]; do
  pwsh -NoProfile -File track-F/vrp-options.ps1 "$@"
  echo "$(date -u +%FT%TZ) trackF exited rc=$? -> restart in 15s" >> server/trackF-supervisor.log
  { [ -f ~/tbot/STOP_ALL ] || [ -f ~/tbot/track-F/STOP ]; } && break
  sleep 15
done
echo "$(date -u +%FT%TZ) trackF supervisor stopped" >> server/trackF-supervisor.log
