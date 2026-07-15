#!/usr/bin/env bash
# LIVENESS WATCHDOG (fix for the 3.5-day silent hang of Track A, 2026-07-06). Supervisors restart only
# on process EXIT — a hung-but-alive process (dead websocket / deadlock) is invisible to them. This
# detects STALE logs/heartbeats and force-restarts (kill -9 -> the track's supervisor respawns a fresh
# child). Respects STOP flags (won't revive deliberately-stopped tracks). Run from cron every ~10 min.
cd ~/tbot 2>/dev/null || exit 0
LOG=server/watchdog.log
now=$(date +%s)
act(){ echo "$(date -u +%FT%TZ) WATCHDOG: $1" >> "$LOG"; }
# stale FILE MAXMIN -> true(0) if file missing or older than MAXMIN minutes
stale(){ local f="$1" mx="$2"; [ -f "$f" ] || return 0; local age=$(( (now - $(stat -c %Y "$f")) / 60 )); [ "$age" -gt "$mx" ]; }
killp(){ local pat="$1"; local p; p=$(pgrep -f "$pat"); [ -n "$p" ] && kill -9 $p 2>/dev/null && return 0; return 1; }

[ -f ~/tbot/STOP_ALL ] && exit 0

# Track A (C++ tbot): journal_signals.csv пишется на КАЖДОМ закрытии часовой свечи -> это верная метрика
# живости. (system.log писал статус лишь раз в 6ч -> давал 110 ЛОЖНЫХ килов/сутки, фикс 2026-07-14.)
# Порог 130 мин = пропущено 2+ часовых свечи = реально завис.
if stale track-A/logs/breakout-all/journal_signals.csv 130; then
  if pgrep -f "build/tbot" >/dev/null; then killp "build/tbot" && act "Track A journal_signals >130м -> kill -9 tbot (супервизор поднимет)"; fi
fi
# Track C REAL: heartbeat .hb каждый цикл (5 мин); >20 мин = завис
if [ ! -f track-C/STOP ] && stale track-C/.hb 20; then
  killp "newcomers.ps1 -Real" && act "Track C real hb >20м -> kill (респавн)"
fi
# Track C SHADOW: heartbeat .hb-shadow; >20 мин
if [ ! -f track-C/STOP-shadow ] && stale track-C/.hb-shadow 20; then
  killp "LogSuffix -shadow" && act "Track C shadow hb >20м -> kill (респавн)"
fi
# Track F: опрос раз в 6ч -> лог обновляется редко; >420 мин (7ч) = завис
if [ ! -f track-F/STOP ] && stale track-F/logs/vrp-options.log 420; then
  killp "vrp-options.ps1" && act "Track F log >7ч -> kill (респавн)"
fi
exit 0
