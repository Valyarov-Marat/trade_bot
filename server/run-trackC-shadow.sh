#!/usr/bin/env bash
# Supervisor for Track C SHADOW (DEMO, wide funnel): parallel data-collection instance alongside the
# strict REAL C. Wide params (-FreshDays 45 -WickMin 0.2) produce many more signals; the wick=/fund=
# telemetry in its log lets us compare threshold buckets on LIVE data after ~a month, instead of
# arguing from backtests. Own log (newcomers-shadow.log) and STOP flag (track-C/STOP-shadow).
cd ~/tbot || exit 1
mkdir -p track-C/logs server
while [ ! -f ~/tbot/STOP_ALL ] && [ ! -f ~/tbot/track-C/STOP-shadow ]; do
  pwsh -NoProfile -File track-C/newcomers.ps1 -Live -FreshDays 45 -WickMin 0.2 -IntervalMin 15 -W 672 -LogSuffix "-shadow" -PollSec 300 "$@"
  echo "$(date -u +%FT%TZ) trackC-shadow exited rc=$? -> restart in 15s" >> server/trackC-shadow-supervisor.log
  { [ -f ~/tbot/STOP_ALL ] || [ -f ~/tbot/track-C/STOP-shadow ]; } && break
  sleep 15
done
echo "$(date -u +%FT%TZ) trackC-shadow supervisor stopped" >> server/trackC-shadow-supervisor.log
