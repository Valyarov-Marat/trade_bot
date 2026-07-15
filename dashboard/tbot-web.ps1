# tbot web dashboard - local control server (ASCII-only so Windows PowerShell 5.1
# parses it regardless of code page). The Russian UI lives in webui\index.html,
# served as UTF-8 bytes. Run: .\tbot-web.ps1  (or double-click tbot-web.cmd)
param(
  [switch]$ReadOnly,            # disable all start/stop controls (safe to expose)
  [string]$Bind = "localhost"   # "localhost" (default) or "+" for all interfaces
)
$ErrorActionPreference = "Stop"
$root = $PSScriptRoot
$port = 8765

# Runtime DLLs (spdlog/fmt/openssl) + API keys into the environment (inherited by the bot).
if ($IsWindows -ne $false) { $env:PATH = "$root\build\vcpkg_installed\x64-windows\bin;" + $env:PATH }  # Windows-only DLLs
$sec = if (Test-Path "$root/config/secrets.env") { "$root/config/secrets.env" } else { "$root/config/secrets.example.env" }
if (Test-Path $sec) {
  Get-Content $sec | Where-Object { $_ -match "^\s*TBOT_[A-Z0-9_]+=" } | ForEach-Object {
    $kv = ($_ -replace "^\s*","") -split "=", 2
    if ($kv.Length -eq 2 -and $kv[1].Trim()) { Set-Item -Path "env:$($kv[0].Trim())" -Value $kv[1].Trim() }
  }
}

$script:bot = $null
$script:botConfig = ""
$script:balCache = $null
$script:balAt = [datetime]::MinValue
$script:priceCache = $null
$script:priceAt = [datetime]::MinValue
$script:scrCache = @{}
$script:scrAt = @{}

function Get-Screener($by) {
  if (-not $by) { $by = "turnover" }
  if ($script:scrCache[$by] -and ((Get-Date) - $script:scrAt[$by]).TotalSeconds -lt 8) { return $script:scrCache[$by] }
  try {
    # Screen spot AND linear futures together, dedup by symbol (best market).
    $rows = @()
    foreach ($cat in @("spot", "linear")) {
      try {
        $r = (Invoke-WebRequest -UseBasicParsing "https://api.bybit.com/v5/market/tickers?category=$cat" -TimeoutSec 20).Content | ConvertFrom-Json
        if ($r.retCode -ne 0) { continue }
        foreach ($t in $r.result.list) {
          if ($t.symbol -notlike "*USDT") { continue }
          $rows += [pscustomobject]@{ symbol = $t.symbol; cat = $cat; last = [double]$t.lastPrice; turnover = [double]$t.turnover24h; pct = [double]$t.price24hPcnt * 100 }
        }
      } catch {}
    }
    if (-not $rows.Count) { return @{ ok = $false; error = "no tickers" } }
    $sorted = switch ($by) {
      "volatility" { $rows | Sort-Object { [math]::Abs($_.pct) } -Descending }
      "momentum"   { $rows | Sort-Object pct -Descending }
      default      { $rows | Sort-Object turnover -Descending }
    }
    $seen = @{}; $top = @()
    foreach ($s in $sorted) {
      if ($seen.ContainsKey($s.symbol)) { continue }
      $seen[$s.symbol] = $true
      $top += @{ symbol = $s.symbol; cat = $s.cat; last = $s.last; turnover = [math]::Round($s.turnover); pct = [math]::Round($s.pct, 2) }
      if ($top.Count -ge 15) { break }
    }
    $res = @{ ok = $true; by = $by; rows = @($top) }
    $script:scrCache[$by] = $res; $script:scrAt[$by] = Get-Date
    return $res
  } catch { return @{ ok = $false; error = $_.Exception.Message } }
}

function Get-Prices {
  if ($script:priceCache -and ((Get-Date) - $script:priceAt).TotalSeconds -lt 10) { return $script:priceCache }
  try {
    $u = "https://api.bybit.com/v5/market/kline?category=spot&symbol=BTCUSDT&interval=1&limit=120"
    $r = (Invoke-WebRequest -UseBasicParsing $u -TimeoutSec 15).Content | ConvertFrom-Json
    if ($r.retCode -ne 0) { return @{ ok = $false; error = $r.retMsg } }
    $pts = @()
    foreach ($k in $r.result.list) { $pts += @{ ts = [int64]$k[0]; px = [double]$k[4] } }
    [array]::Reverse($pts)
    $script:priceCache = @{ ok = $true; symbol = "BTCUSDT"; points = $pts }; $script:priceAt = Get-Date
    return $script:priceCache
  } catch { return @{ ok = $false; error = $_.Exception.Message } }
}

$script:clockOff = $null
$script:clockOffAt = [datetime]::MinValue
# Cached exchange clock offset (refresh every 5 min) — avoids a /v5/market/time
# round-trip on EVERY signed call, which was doubling latency.
function Get-ClockOffset {
  if ($null -ne $script:clockOff -and ((Get-Date) - $script:clockOffAt).TotalSeconds -lt 300) { return $script:clockOff }
  try {
    $srv = (Invoke-WebRequest -UseBasicParsing "https://api-demo.bybit.com/v5/market/time" -TimeoutSec 10).Content | ConvertFrom-Json
    $script:clockOff = [int64]([double]$srv.result.timeNano / 1e6) - [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $script:clockOffAt = Get-Date
  } catch { if ($null -eq $script:clockOff) { $script:clockOff = 0 } }
  return $script:clockOff
}
$script:balCacheR = $null
$script:balAtR = [datetime]::MinValue
$script:eqRealAt = [datetime]::MinValue
function Get-Balance($acct = 'demo') {
  if ($acct -eq 'real') {
    if ($script:balCacheR -and ((Get-Date) - $script:balAtR).TotalSeconds -lt 15) { return $script:balCacheR }
    if (-not $env:TBOT_BYBIT_API_KEY -or -not $env:TBOT_BYBIT_API_SECRET) { return @{ ok = $false; error = "нет real-ключей"; acct = 'real' } }
    try {
      $w = Invoke-SignedGetReal "/v5/account/wallet-balance" "accountType=UNIFIED"
      if ($w.retCode -ne 0) { return @{ ok = $false; error = $w.retMsg; acct = 'real' } }
      $coins = @(); $equity = 0.0
      foreach ($a in $w.result.list) {
        if ($a.totalEquity) { $equity = [double]$a.totalEquity }
        foreach ($c in $a.coin) { $amt = [double]$c.walletBalance; if ($amt -ne 0) { $coins += @{ coin = $c.coin; amount = $amt } } }
      }
      if ($equity -gt 0 -and ((Get-Date) - $script:eqRealAt).TotalSeconds -ge 20) {
        $script:eqRealAt = Get-Date; $ms = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        try { Add-Content -Path "$root/logs/equity-real.csv" -Value ("{0},{1}" -f $ms, $equity.ToString([System.Globalization.CultureInfo]::InvariantCulture)) -Encoding ascii } catch {}
      }
      $script:balCacheR = @{ ok = $true; coins = $coins; equity = $equity; acct = 'real' }; $script:balAtR = Get-Date
      return $script:balCacheR
    } catch { return @{ ok = $false; error = $_.Exception.Message; acct = 'real' } }
  }
  if ($script:balCache -and ((Get-Date) - $script:balAt).TotalSeconds -lt 15) { return $script:balCache }
  $key = if ($env:TBOT_BYBIT_DEMO_API_KEY) { $env:TBOT_BYBIT_DEMO_API_KEY } else { $env:TBOT_BYBIT_TESTNET_API_KEY }
  $sk  = if ($env:TBOT_BYBIT_DEMO_API_SECRET) { $env:TBOT_BYBIT_DEMO_API_SECRET } else { $env:TBOT_BYBIT_TESTNET_API_SECRET }
  if (-not $key -or -not $sk) { return @{ ok = $false; error = "no API keys" } }
  $base = "https://api-demo.bybit.com"
  try {
    $offset = Get-ClockOffset
    $ts = ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + $offset).ToString(); $recv = "20000"; $q = "accountType=UNIFIED"
    $h = New-Object System.Security.Cryptography.HMACSHA256; $h.Key = [Text.Encoding]::UTF8.GetBytes($sk)
    $sig = (($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($ts + $key + $recv + $q)) | ForEach-Object { $_.ToString("x2") }) -join "")
    $hd = @{ "X-BAPI-API-KEY" = $key; "X-BAPI-TIMESTAMP" = $ts; "X-BAPI-RECV-WINDOW" = $recv; "X-BAPI-SIGN" = $sig }
    $w = (Invoke-WebRequest -UseBasicParsing "$base/v5/account/wallet-balance?$q" -Headers $hd -TimeoutSec 15).Content | ConvertFrom-Json
    if ($w.retCode -ne 0) { return @{ ok = $false; error = $w.retMsg } }
    $coins = @()
    $equity = 0.0
    foreach ($a in $w.result.list) {
      if ($a.totalEquity) { $equity = [double]$a.totalEquity }
      foreach ($c in $a.coin) { $amt = [double]$c.walletBalance; if ($amt -ne 0) { $coins += @{ coin = $c.coin; amount = $amt } } }
    }
    # Sample account equity into a time series for the balance chart (throttled).
    if ($equity -gt 0 -and ((Get-Date) - $script:eqAt).TotalSeconds -ge 20) {
      $script:eqAt = Get-Date
      $ms = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
      try { Add-Content -Path "$root/logs/equity.csv" -Value ("{0},{1}" -f $ms, $equity.ToString([System.Globalization.CultureInfo]::InvariantCulture)) -Encoding ascii } catch {}
    }
    $script:balCache = @{ ok = $true; coins = $coins; equity = $equity }; $script:balAt = Get-Date
    return $script:balCache
  } catch { return @{ ok = $false; error = $_.Exception.Message } }
}

# Equity time series for the balance chart (demo=logs\equity.csv, real=logs\equity-real.csv).
function Get-Equity($acct = 'demo') {
  $f = if ($acct -eq 'real') { "$root/logs/equity-real.csv" } else { "$root/logs/equity.csv" }
  Get-Balance $acct | Out-Null   # ensure a fresh sample is appended
  if (-not (Test-Path $f)) { return @{ ok = $true; points = @(); acct = $acct } }
  $pts = @()
  try {
    Get-Content $f -Tail 1500 | ForEach-Object {
      $kv = $_ -split ","
      if ($kv.Length -eq 2) { $pts += @{ ts = [int64]$kv[0]; eq = [double]$kv[1] } }
    }
  } catch {}
  return @{ ok = $true; points = @($pts); acct = $acct }
}

function Get-Orders {
  $f = "$root/logs/journal_orders.csv"
  if (-not (Test-Path $f)) { return @{ rows = @() } }
  $rows = @()
  try {
    Import-Csv $f | Select-Object -Last 15 | ForEach-Object {
      $rows += @{ ts = $_.ts; side = $_.side; status = $_.status; filled = $_.filled; avg = $_.avg }
    }
  } catch {}
  [array]::Reverse($rows)
  return @{ rows = $rows }
}

$script:fillsCache = $null
$script:fillsAt = [datetime]::MinValue
$script:eqAt = [datetime]::MinValue
$script:posCache = $null
$script:posAt = [datetime]::MinValue
$script:tracksCache = $null
$script:tracksAt = [datetime]::MinValue

function Get-Keys {
  $k = if ($env:TBOT_BYBIT_DEMO_API_KEY) { $env:TBOT_BYBIT_DEMO_API_KEY } else { $env:TBOT_BYBIT_TESTNET_API_KEY }
  $s = if ($env:TBOT_BYBIT_DEMO_API_SECRET) { $env:TBOT_BYBIT_DEMO_API_SECRET } else { $env:TBOT_BYBIT_TESTNET_API_SECRET }
  @($k, $s)
}
function Invoke-SignedGet($path, $query) {
  $kk = Get-Keys; $key = $kk[0]; $sk = $kk[1]
  if (-not $key) { throw "no API keys" }
  $base = "https://api-demo.bybit.com"
  $off = Get-ClockOffset
  $ts = ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + $off).ToString(); $rw = "20000"
  $h = New-Object System.Security.Cryptography.HMACSHA256; $h.Key = [Text.Encoding]::UTF8.GetBytes($sk)
  $sig = (($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($ts + $key + $rw + $query)) | ForEach-Object { $_.ToString("x2") }) -join "")
  $hd = @{ "X-BAPI-API-KEY" = $key; "X-BAPI-TIMESTAMP" = $ts; "X-BAPI-RECV-WINDOW" = $rw; "X-BAPI-SIGN" = $sig }
  $u = if ($query) { "$base$path`?$query" } else { "$base$path" }
  (Invoke-WebRequest -UseBasicParsing $u -Headers $hd -TimeoutSec 15).Content | ConvertFrom-Json
}
# --- REAL mainnet signed GET (Track E account) — separate keys/clock from demo. ---
$script:clockOffReal = $null
$script:clockOffRealAt = [datetime]::MinValue
function Get-ClockOffsetReal {
  if ($null -ne $script:clockOffReal -and ((Get-Date) - $script:clockOffRealAt).TotalSeconds -lt 300) { return $script:clockOffReal }
  try {
    $srv = (Invoke-WebRequest -UseBasicParsing "https://api.bybit.com/v5/market/time" -TimeoutSec 10).Content | ConvertFrom-Json
    $script:clockOffReal = [int64]([double]$srv.result.timeNano / 1e6) - [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $script:clockOffRealAt = Get-Date
  } catch { if ($null -eq $script:clockOffReal) { $script:clockOffReal = 0 } }
  return $script:clockOffReal
}
function Invoke-SignedGetReal($path, $query) {
  $key = $env:TBOT_BYBIT_API_KEY; $sk = $env:TBOT_BYBIT_API_SECRET
  if (-not $key -or -not $sk) { throw "no real API keys" }
  $base = "https://api.bybit.com"; $off = Get-ClockOffsetReal
  $ts = ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + $off).ToString(); $rw = "20000"
  $h = New-Object System.Security.Cryptography.HMACSHA256; $h.Key = [Text.Encoding]::UTF8.GetBytes($sk)
  $sig = (($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($ts + $key + $rw + $query)) | ForEach-Object { $_.ToString("x2") }) -join "")
  $hd = @{ "X-BAPI-API-KEY" = $key; "X-BAPI-TIMESTAMP" = $ts; "X-BAPI-RECV-WINDOW" = $rw; "X-BAPI-SIGN" = $sig }
  $u = if ($query) { "$base$path`?$query" } else { "$base$path" }
  (Invoke-WebRequest -UseBasicParsing $u -Headers $hd -TimeoutSec 15).Content | ConvertFrom-Json
}
function Get-Fills {
  if ($script:fillsCache -and ((Get-Date) - $script:fillsAt).TotalSeconds -lt 15) { return $script:fillsCache }
  try {
    $rows = @()
    $err = $null
    foreach ($cat in @("spot", "linear")) {
      try {
        $r = Invoke-SignedGet "/v5/execution/list" "category=$cat&limit=50"
        if ($r.retCode -ne 0) { $err = $r.retMsg; continue }
        foreach ($e in $r.result.list) {
          $rows += @{ symbol = $e.symbol; cat = $cat; side = ([string]$e.side).ToLower(); price = [double]$e.execPrice; qty = [double]$e.execQty; time = [int64]$e.execTime; fee = [double]$e.execFee }
        }
      } catch { $err = $_.Exception.Message }
    }
    if (-not $rows.Count -and $err) { return @{ ok = $false; error = $err } }
    $res = @{ ok = $true; rows = @($rows) }
    $script:fillsCache = $res; $script:fillsAt = Get-Date
    return $res
  } catch { return @{ ok = $false; error = $_.Exception.Message } }
}
function Get-History {
  $f = Get-Fills
  if (-not $f.ok) { return @{ ok = $false; error = $f.error } }
  $hist = @()
  # Pair opposite-side fills per symbol+market (FIFO). Works for both spot
  # longs (buy->sell) and futures shorts (sell->buy); % is always (sell-buy)/buy.
  foreach ($g in ($f.rows | Sort-Object time | Group-Object { "$($_.symbol)|$($_.cat)" })) {
    $open = New-Object System.Collections.Generic.List[object]
    foreach ($fl in $g.Group) {
      if ($open.Count -eq 0 -or $open[0].side -eq $fl.side) {
        $open.Add(@{ side = $fl.side; price = $fl.price; qty = $fl.qty })
      } else {
        $remain = $fl.qty
        while ($remain -gt 1e-9 -and $open.Count -gt 0) {
          $b = $open[0]; $m = [Math]::Min($remain, $b.qty)
          $buyP = if ($b.side -eq 'buy') { $b.price } else { $fl.price }
          $sellP = if ($b.side -eq 'sell') { $b.price } else { $fl.price }
          $pct = if ($buyP -gt 0) { ($sellP - $buyP) / $buyP * 100 } else { 0 }
          $hist += @{ symbol = $fl.symbol; cat = $fl.cat; buy = $buyP; sell = $sellP; qty = [Math]::Round($m, 6); pct = [Math]::Round($pct, 3); time = $fl.time }
          $b.qty -= $m; $remain -= $m
          if ($b.qty -le 1e-9) { $open.RemoveAt(0) }
        }
        if ($remain -gt 1e-9) { $open.Add(@{ side = $fl.side; price = $fl.price; qty = $remain }) }
      }
    }
  }
  $hist = @($hist | Sort-Object time -Descending | Select-Object -First 30)
  return @{ ok = $true; rows = $hist }
}

# Unified trade tape: every exchange fill, with the round-trip % attached to the
# fills that CLOSE a position (FIFO). Opening fills carry pct=$null.
function Get-Trades {
  $f = Get-Fills
  if (-not $f.ok) { return @{ ok = $false; error = $f.error } }
  $smap = Get-SymStratMap
  $out = @()
  foreach ($g in ($f.rows | Sort-Object time | Group-Object { "$($_.symbol)|$($_.cat)" })) {
    $open = New-Object System.Collections.Generic.List[object]
    foreach ($fl in $g.Group) {
      $role = "open"; $pct = $null
      if ($open.Count -eq 0 -or $open[0].side -eq $fl.side) {
        $open.Add(@{ side = $fl.side; price = $fl.price; qty = $fl.qty })
      } else {
        $role = "close"; $remain = $fl.qty; $wsum = 0.0; $matched = 0.0
        while ($remain -gt 1e-9 -and $open.Count -gt 0) {
          $b = $open[0]; $m = [Math]::Min($remain, $b.qty)
          $buyP = if ($b.side -eq 'buy') { $b.price } else { $fl.price }
          $sellP = if ($b.side -eq 'sell') { $b.price } else { $fl.price }
          if ($buyP -gt 0) { $wsum += (($sellP - $buyP) / $buyP * 100) * $m; $matched += $m }
          $b.qty -= $m; $remain -= $m
          if ($b.qty -le 1e-9) { $open.RemoveAt(0) }
        }
        if ($matched -gt 0) { $pct = [Math]::Round($wsum / $matched, 3) }
        if ($remain -gt 1e-9) { $open.Add(@{ side = $fl.side; price = $fl.price; qty = $remain }) }
      }
      $st = $smap[$fl.symbol]; if (-not $st) { $st = "" }
      $out += @{ time = $fl.time; symbol = $fl.symbol; cat = $fl.cat; strat = $st; side = $fl.side; price = $fl.price; qty = [Math]::Round($fl.qty, 6); role = $role; pct = $pct }
    }
  }
  $out = @($out | Sort-Object time -Descending | Select-Object -First 40)
  return @{ ok = $true; rows = $out }
}

# Map each symbol to the strategy that trades it (from strat-*.json configs).
function Get-SymStratMap {
  $m = @{}
  Get-ChildItem "$root/config/strat-*.json" -ErrorAction SilentlyContinue | ForEach-Object {
    $name = $_.BaseName -replace '^strat-',''
    try { $c = Get-Content $_.FullName -Raw | ConvertFrom-Json; foreach ($s in $c.symbols) { $m[$s.symbol] = $name } } catch {}
  }
  return $m
}

# Per-strategy leaderboard: realised USDT PnL / winrate / PF from exchange fills
# (FIFO pairing), attributed by symbol -> strategy. Net is gross minus fees.
function Get-Strategies {
  $map = Get-SymStratMap
  $f = Get-Fills
  if (-not $f.ok) { return @{ ok = $false; error = $f.error } }
  $acc = @{}
  foreach ($g in ($f.rows | Sort-Object time | Group-Object { "$($_.symbol)|$($_.cat)" })) {
    $strat = $map[$g.Group[0].symbol]; if (-not $strat) { $strat = "other" }
    if (-not $acc.ContainsKey($strat)) { $acc[$strat] = @{ trades=0; wins=0; gp=0.0; gl=0.0; fees=0.0 } }
    $open = New-Object System.Collections.Generic.List[object]
    foreach ($fl in $g.Group) {
      $acc[$strat].fees += [double]$fl.fee
      if ($open.Count -eq 0 -or $open[0].side -eq $fl.side) {
        $open.Add(@{ side=$fl.side; price=$fl.price; qty=$fl.qty })
      } else {
        $remain = $fl.qty
        while ($remain -gt 1e-9 -and $open.Count -gt 0) {
          $b = $open[0]; $mq = [Math]::Min($remain, $b.qty)
          $buyP = if ($b.side -eq 'buy') { $b.price } else { $fl.price }
          $sellP = if ($b.side -eq 'sell') { $b.price } else { $fl.price }
          $pnl = ($sellP - $buyP) * $mq
          $acc[$strat].trades++
          if ($pnl -ge 0) { $acc[$strat].wins++; $acc[$strat].gp += $pnl } else { $acc[$strat].gl += -$pnl }
          $b.qty -= $mq; $remain -= $mq
          if ($b.qty -le 1e-9) { $open.RemoveAt(0) }
        }
        if ($remain -gt 1e-9) { $open.Add(@{ side=$fl.side; price=$fl.price; qty=$remain }) }
      }
    }
  }
  $rows = @()
  foreach ($k in $acc.Keys) {
    $a = $acc[$k]
    $pf = if ($a.gl -gt 0) { [math]::Round($a.gp/$a.gl,2) } else { if ($a.gp -gt 0) { 9.99 } else { 0 } }
    $win = if ($a.trades -gt 0) { [math]::Round(100.0*$a.wins/$a.trades,1) } else { 0 }
    $rows += @{ strat=$k; trades=$a.trades; winrate=$win; pf=$pf; net=[math]::Round($a.gp-$a.gl-$a.fees,2); fees=[math]::Round($a.fees,2) }
  }
  return @{ ok = $true; rows = @($rows | Sort-Object { -$_.net }) }
}

# Per-track contribution: realised PnL (FIFO from exchange fills) + open uPnL,
# per symbol, grouped into Track A (directional BTC/ETH) and Track B (MM ADA).
function Get-Tracks {
  if ($script:tracksCache -and ((Get-Date) - $script:tracksAt).TotalSeconds -lt 6) { return $script:tracksCache }
  $trackOf = @{ BTCUSDT = "A"; ETHUSDT = "A"; BNBUSDT = "A"; SOLUSDT = "A"; XRPUSDT = "A";
                DOGEUSDT = "A"; AVAXUSDT = "A"; DOTUSDT = "A"; LINKUSDT = "A"; "1000PEPEUSDT" = "A";
                ADAUSDT = "B" }
  $f = Get-Fills
  if (-not $f.ok) { return @{ ok = $false; error = $f.error } }
  # window to the current round (round-start.txt holds the start epoch-ms) so the
  # panel shows THIS round's contribution, not the whole demo-account history.
  $roundStart = 0
  try { $rs = (Get-Content "$root/round-start.txt" -ErrorAction SilentlyContinue | Select-Object -First 1); if ($rs) { $roundStart = [int64]($rs.Trim()) } } catch {}
  $rows = if ($roundStart -gt 0) { @($f.rows | Where-Object { [int64]$_.time -ge $roundStart }) } else { @($f.rows) }
  $sym = @{}
  foreach ($g in ($rows | Sort-Object time | Group-Object { "$($_.symbol)|$($_.cat)" })) {
    $s = $g.Group[0].symbol
    if (-not $sym.ContainsKey($s)) { $sym[$s] = @{ realized = 0.0; trades = 0; fees = 0.0 } }
    $open = New-Object System.Collections.Generic.List[object]
    foreach ($fl in $g.Group) {
      $sym[$s].fees += [double]$fl.fee
      if ($open.Count -eq 0 -or $open[0].side -eq $fl.side) {
        $open.Add(@{ side = $fl.side; price = $fl.price; qty = $fl.qty })
      } else {
        $remain = $fl.qty
        while ($remain -gt 1e-9 -and $open.Count -gt 0) {
          $b = $open[0]; $mq = [Math]::Min($remain, $b.qty)
          $buyP = if ($b.side -eq 'buy') { $b.price } else { $fl.price }
          $sellP = if ($b.side -eq 'sell') { $b.price } else { $fl.price }
          $sym[$s].realized += ($sellP - $buyP) * $mq
          $sym[$s].trades++
          $b.qty -= $mq; $remain -= $mq
          if ($b.qty -le 1e-9) { $open.RemoveAt(0) }
        }
        if ($remain -gt 1e-9) { $open.Add(@{ side = $fl.side; price = $fl.price; qty = $remain }) }
      }
    }
  }
  $upnl = @{}
  $pos = Get-Positions
  if ($pos.ok) { foreach ($p in $pos.rows) { $upnl[$p.symbol] = [double]$p.upnl } }
  $agg = @{ A = @{ symbols = @(); realized = 0.0; upnl = 0.0; fees = 0.0; trades = 0 };
            B = @{ symbols = @(); realized = 0.0; upnl = 0.0; fees = 0.0; trades = 0 };
            C = @{ symbols = @(); realized = 0.0; upnl = 0.0; fees = 0.0; trades = 0 } }
  $allsyms = @(@($sym.Keys) + @($upnl.Keys) | Select-Object -Unique)
  foreach ($s in $allsyms) {
    $tk = $trackOf[$s]; if (-not $tk) { $tk = "C" }   # newcomer symbols (Track C) -> catch-all bucket
    $r = if ($sym.ContainsKey($s)) { $sym[$s] } else { @{ realized = 0.0; trades = 0; fees = 0.0 } }
    $u = if ($upnl.ContainsKey($s)) { [double]$upnl[$s] } else { 0.0 }
    $net = $r.realized - $r.fees
    $agg[$tk].symbols += @{ symbol = $s; realized = [math]::Round($r.realized, 2); fees = [math]::Round($r.fees, 4); upnl = [math]::Round($u, 2); trades = $r.trades; total = [math]::Round($net + $u, 2) }
    $agg[$tk].realized += $r.realized; $agg[$tk].upnl += $u; $agg[$tk].fees += $r.fees; $agg[$tk].trades += $r.trades
  }
  $out = @()
  foreach ($tk in @("A", "B", "C")) {
    $a = $agg[$tk]
    $out += @{ name = $tk; symbols = @($a.symbols); realized = [math]::Round($a.realized, 2); fees = [math]::Round($a.fees, 4); upnl = [math]::Round($a.upnl, 2); trades = $a.trades; total = [math]::Round($a.realized - $a.fees + $a.upnl, 2) }
  }
  $res = @{ ok = $true; tracks = @($out); since = $roundStart }
  $script:tracksCache = $res; $script:tracksAt = Get-Date
  return $res
}

# Track E trades tokenized stocks on the REAL MAINNET account (separate from the
# demo account that A/B/C use), so it needs a real-key signed fetch. Any real linear
# fill/position is Track E (the real account only runs Track E). Waiting = agreement gate.
$script:trackECache = $null
$script:trackEAt = [datetime]::MinValue
function Get-TracksE {
  if ($script:trackECache -and ((Get-Date) - $script:trackEAt).TotalSeconds -lt 20) { return $script:trackECache }
  $key = $env:TBOT_BYBIT_API_KEY; $sk = $env:TBOT_BYBIT_API_SECRET
  $empty = @{ name = "E"; symbols = @(); realized = 0.0; fees = 0.0; upnl = 0.0; trades = 0; total = 0.0; real = $true }
  if (-not $key -or -not $sk) { $empty.note = "нет real-ключей"; return $empty }
  $base = "https://api.bybit.com"; $off = Get-ClockOffset
  $sgReal = {
    param($path, $q)
    $ts = ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + $off).ToString(); $rw = "20000"
    $h = New-Object System.Security.Cryptography.HMACSHA256; $h.Key = [Text.Encoding]::UTF8.GetBytes($sk)
    $sig = (($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($ts + $key + $rw + $q)) | ForEach-Object { $_.ToString("x2") }) -join "")
    $hd = @{ "X-BAPI-API-KEY" = $key; "X-BAPI-TIMESTAMP" = $ts; "X-BAPI-RECV-WINDOW" = $rw; "X-BAPI-SIGN" = $sig }
    (Invoke-WebRequest -UseBasicParsing "$base$path`?$q" -Headers $hd -TimeoutSec 15).Content | ConvertFrom-Json
  }
  try {
    # window to Track E's arming time (trackE-start.txt, epoch-ms) so pre-existing real-account
    # trades (old test fills on ADA/SKYAI etc.) are NOT misattributed to Track E.
    $eStart = 0
    try { $es = (Get-Content "$root/trackE-start.txt" -ErrorAction SilentlyContinue | Select-Object -First 1); if ($es) { $eStart = [int64]($es.Trim()) } } catch {}
    $frows = @()
    $r = & $sgReal "/v5/execution/list" "category=linear&limit=100"
    if ($r.retCode -ne 0) { $empty.note = "exec: $($r.retMsg)"; $script:trackECache = $empty; $script:trackEAt = Get-Date; return $empty }
    foreach ($e in $r.result.list) { if ($eStart -gt 0 -and [int64]$e.execTime -lt $eStart) { continue }; $frows += @{ symbol = $e.symbol; side = ([string]$e.side).ToLower(); price = [double]$e.execPrice; qty = [double]$e.execQty; time = [int64]$e.execTime; fee = [double]$e.execFee } }
    $sym = @{}
    foreach ($g in ($frows | Sort-Object time | Group-Object symbol)) {
      $s = $g.Group[0].symbol
      if (-not $sym.ContainsKey($s)) { $sym[$s] = @{ realized = 0.0; trades = 0; fees = 0.0 } }
      $open = New-Object System.Collections.Generic.List[object]
      foreach ($fl in $g.Group) {
        $sym[$s].fees += [double]$fl.fee
        if ($open.Count -eq 0 -or $open[0].side -eq $fl.side) { $open.Add(@{ side = $fl.side; price = $fl.price; qty = $fl.qty }) }
        else {
          $remain = $fl.qty
          while ($remain -gt 1e-9 -and $open.Count -gt 0) {
            $b = $open[0]; $mq = [Math]::Min($remain, $b.qty)
            $buyP = if ($b.side -eq 'buy') { $b.price } else { $fl.price }
            $sellP = if ($b.side -eq 'sell') { $b.price } else { $fl.price }
            $sym[$s].realized += ($sellP - $buyP) * $mq; $sym[$s].trades++
            $b.qty -= $mq; $remain -= $mq
            if ($b.qty -le 1e-9) { $open.RemoveAt(0) }
          }
          if ($remain -gt 1e-9) { $open.Add(@{ side = $fl.side; price = $fl.price; qty = $remain }) }
        }
      }
    }
    $upnl = @{}
    try { $pr = & $sgReal "/v5/position/list" "category=linear&settleCoin=USDT"; if ($pr.retCode -eq 0) { foreach ($p in $pr.result.list) { if ([double]$p.size -ne 0) { $upnl[$p.symbol] = [double]$p.unrealisedPnl } } } } catch {}
    $symsOut = @(); $realized = 0.0; $fees = 0.0; $up = 0.0; $trades = 0
    $allsyms = @(@($sym.Keys) + @($upnl.Keys) | Select-Object -Unique)
    foreach ($s in $allsyms) {
      $rr = if ($sym.ContainsKey($s)) { $sym[$s] } else { @{ realized = 0.0; trades = 0; fees = 0.0 } }
      $u = if ($upnl.ContainsKey($s)) { [double]$upnl[$s] } else { 0.0 }
      $symsOut += @{ symbol = $s; realized = [math]::Round($rr.realized, 2); fees = [math]::Round($rr.fees, 4); upnl = [math]::Round($u, 2); trades = $rr.trades; total = [math]::Round($rr.realized - $rr.fees + $u, 2) }
      $realized += $rr.realized; $fees += $rr.fees; $up += $u; $trades += $rr.trades
    }
    $note = if ($allsyms.Count -eq 0) { "сделок на реал-счёте пока нет" } else { $null }
    $res = @{ name = "E"; symbols = @($symsOut); realized = [math]::Round($realized, 2); fees = [math]::Round($fees, 4); upnl = [math]::Round($up, 2); trades = $trades; total = [math]::Round($realized - $fees + $up, 2); real = $true; note = $note }
    $script:trackECache = $res; $script:trackEAt = Get-Date
    return $res
  } catch { $empty.note = "err: $($_.Exception.Message)"; return $empty }
}

# Execution health. demo = maker fill-rate from tbot strategy logs (A/B/C). real = Track E
# order fill-rate (retCode=0 vs rejects) from its runner log. Unified shape: headline + rows.
function Get-Execution($acct = 'demo') {
  if ($acct -eq 'real') {
    # РЕАЛОМ торгуют C (track-C/logs/newcomers.log — БЕЗ -shadow, тот демо) и E (когда запущен).
    # Агрегируем ордер-строки обоих логов; setSL/TP (trading-stop) ордером не считаем.
    $ok = 0; $rej = 0; $lastRej = ""
    foreach ($lg in @("$root/track-C/logs/newcomers.log", "$root/track-E/logs/equity-trend.log")) {
      if (-not (Test-Path $lg)) { continue }
      Get-Content $lg -Tail 400 -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_ -match 'setSL') { return }
        if ($_ -match '(?:BUY|SELL|SHORT|CLOSE|TIMEOUT close)\s.*retCode=(\d+)') {
          if ($matches[1] -eq '0') { $ok++ } else { $rej++; if ($_ -match 'retCode=\d+\s+(.+)$') { $lastRej = $matches[1].Trim() } }
        }
      }
    }
    $tot = $ok + $rej
    $fr = if ($tot -gt 0) { [math]::Round(100.0 * $ok / $tot, 1) } else { 0 }
    $col = if ($tot -eq 0) { 'var(--mut)' } elseif ($fr -ge 90) { 'var(--grn)' } elseif ($fr -ge 50) { '#d29922' } else { 'var(--red)' }
    return @{ ok = $true; acct = 'real'; fill_rate = $fr;
      headline = @{ label = 'Order fill-rate (РЕАЛ: C+E)'; value = "$fr%"; color = $col };
      rows = @(
        @{ k = 'ордеров исполнено'; v = "$ok / $tot" },
        @{ k = 'отклонено биржей'; v = "$rej" },
        @{ k = 'последняя ошибка'; v = $(if ($lastRej) { $lastRej } else { '—' }) }
      ) }
  }
  $filled = 0; $unfilled = 0; $failed = 0
  Get-ChildItem "$root/logs", "$root/track-A/logs", "$root/track-B/logs" -Recurse -Filter "trading.log" -ErrorAction SilentlyContinue | ForEach-Object {
    $c = Get-Content $_.FullName -ErrorAction SilentlyContinue
    $filled   += @($c | Select-String "entry .* filled filled=").Count
    $unfilled += @($c | Select-String "maker entry unfilled").Count
    $failed   += @($c | Select-String "entry failed").Count
  }
  $attempts = $filled + $unfilled
  $fr = if ($attempts -gt 0) { [math]::Round(100.0 * $filled / $attempts, 1) } else { 0 }
  $rej = [math]::Max(0, $failed - $unfilled)
  $col = if ($attempts -eq 0) { 'var(--mut)' } elseif ($fr -ge 50) { 'var(--grn)' } elseif ($fr -ge 25) { '#d29922' } else { 'var(--red)' }
  return @{ ok = $true; acct = 'demo'; fill_rate = $fr;
    headline = @{ label = 'Maker fill-rate'; value = "$fr%"; color = $col };
    rows = @(
      @{ k = 'залилось / не налилось'; v = "$filled / $unfilled" },
      @{ k = 'отклонено биржей'; v = "$rej" }
    ) }
}

# Bot liveness for the header LEDs: C++ tbot by process, PS-bots by log freshness vs their poll period.
function Get-Bots {
  function AgeMin($p){ try{ $it=Get-Item $p -ErrorAction Stop; return [math]::Round(((Get-Date)-$it.LastWriteTime).TotalMinutes,0) }catch{ return $null } }
  $rows=@()
  $aliveA=[bool](Get-Process tbot -ErrorAction SilentlyContinue)
  $rows+=@{ id="A";  name="TRACK A · пробой+ретест"; acct="demo"; alive=$aliveA; info=$(if($aliveA){"процесс жив"}else{"процесс не найден"}) }
  # C логирует только события -> живость по heartbeat-файлу .hb (пишется каждый цикл), лог — фолбэк
  $aC=AgeMin "$root/track-C/.hb"; if($null -eq $aC){ $aC=AgeMin "$root/track-C/logs/newcomers.log" }
  $rows+=@{ id="C";  name="TRACK C · памп-фейд";     acct="real"; alive=($null -ne $aC -and $aC -lt 30);  info=$(if($null -ne $aC){"hb ${aC}м назад"}else{"нет hb"}) }
  $aS=AgeMin "$root/track-C/.hb-shadow"; if($null -eq $aS){ $aS=AgeMin "$root/track-C/logs/newcomers-shadow.log" }
  $rows+=@{ id="C~"; name="C-SHADOW · воронка";      acct="demo"; alive=($null -ne $aS -and $aS -lt 30);  info=$(if($null -ne $aS){"hb ${aS}м назад"}else{"нет hb"}) }
  $aE=AgeMin "$root/track-E/logs/equity-trend.log"
  $rows+=@{ id="E";  name="TRACK E · акции-тренд";   acct="real"; alive=($null -ne $aE -and $aE -lt 420); info=$(if($null -ne $aE){"лог ${aE}м назад"}else{"нет лога"}) }
  $aF=AgeMin "$root/track-F/logs/vrp-options.log"
  $rows+=@{ id="F";  name="TRACK F · VRP-опционы";   acct="dry";  alive=($null -ne $aF -and $aF -lt 420); info=$(if($null -ne $aF){"лог ${aF}м назад"}else{"нет лога"}) }
  return @{ ok=$true; bots=@($rows) }
}

# Open positions from the exchange (linear perp). demo (cached) or real (Track E account).
function Get-Positions($acct = 'demo') {
  $real = ($acct -eq 'real')
  if (-not $real -and $script:posCache -and ((Get-Date) - $script:posAt).TotalSeconds -lt 15) { return $script:posCache }
  try {
    $r = if ($real) { Invoke-SignedGetReal "/v5/position/list" "category=linear&settleCoin=USDT" } else { Invoke-SignedGet "/v5/position/list" "category=linear&settleCoin=USDT" }
    if ($r.retCode -ne 0) { return @{ ok=$false; error=$r.retMsg; acct=$acct } }
    $rows=@()
    foreach ($p in $r.result.list) {
      $size=[double]$p.size; if ($size -eq 0) { continue }
      $rows += @{ symbol=$p.symbol; side=([string]$p.side).ToLower(); size=$size; entry=[double]$p.avgPrice; mark=[double]$p.markPrice; upnl=[double]$p.unrealisedPnl; sl=[double]$p.stopLoss; tp=[double]$p.takeProfit }
    }
    $res = @{ ok=$true; rows=@($rows); acct=$acct }
    if (-not $real) { $script:posCache=$res; $script:posAt=Get-Date }
    return $res
  } catch { return @{ ok=$false; error=$_.Exception.Message; acct=$acct } }
}

# Top KPIs: equity, today's PnL, current/max drawdown, open positions.
function Get-Kpi {
  $e = Get-Equity
  $eq=0.0; $day=0.0; $maxdd=0.0; $curdd=0.0
  if ($e.ok -and @($e.points).Count) {
    $pts=@($e.points); $eq=[double]$pts[-1].eq
    $cutoff=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()-86400000
    $dayPts=@($pts | Where-Object { [int64]$_.ts -ge $cutoff })
    $dayStart= if ($dayPts.Count) { [double]$dayPts[0].eq } else { [double]$pts[0].eq }
    $day=$eq-$dayStart
    $peak=0.0
    foreach ($p in $pts) { $v=[double]$p.eq; if ($v -gt $peak) { $peak=$v }; $dd= if ($peak -gt 0) { ($peak-$v)/$peak*100 } else { 0 }; if ($dd -gt $maxdd) { $maxdd=$dd } }
    $curdd= if ($peak -gt 0) { [math]::Round(($peak-$eq)/$peak*100,2) } else { 0 }
  }
  $pos=Get-Positions
  $open= if ($pos.ok) { @($pos.rows).Count } else { 0 }
  $base=$eq-$day
  return @{ ok=$true; equity=[math]::Round($eq,2); day_pnl=[math]::Round($day,2); day_pct= if ($base -gt 0) { [math]::Round($day/$base*100,2) } else { 0 }; cur_dd=$curdd; max_dd=[math]::Round($maxdd,2); open_positions=$open; running=(Test-Running) }
}

function Test-Running {
  if ($script:bot -ne $null -and -not $script:bot.HasExited) { return $true }
  # Also detect a bot launched outside this dashboard (e.g. the 2h test script).
  return [bool](Get-Process tbot -ErrorAction SilentlyContinue)
}

function Send-Bytes($ctx, $bytes, $ctype, $code = 200) {
  $ctx.Response.StatusCode = $code
  $ctx.Response.ContentType = $ctype
  $ctx.Response.ContentLength64 = $bytes.Length
  $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
  $ctx.Response.OutputStream.Close()
}
function Send-Text($ctx, $text, $ctype = "text/plain; charset=utf-8") {
  Send-Bytes $ctx ([Text.Encoding]::UTF8.GetBytes([string]$text)) $ctype
}
function Send-Json($ctx, $obj) {
  Send-Text $ctx ($obj | ConvertTo-Json -Depth 6 -Compress) "application/json; charset=utf-8"
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add(("http://{0}:{1}/" -f $Bind, $port))
$listener.Start()
$mode = if ($ReadOnly) { "READ-ONLY" } else { "full control" }
Write-Host ("tbot dashboard [{0}] -> http://{1}:{2}   (Ctrl+C to stop)" -f $mode, $Bind, $port) -ForegroundColor Green
if (-not $ReadOnly) { try { Start-Process "http://localhost:$port" } catch {} }

try {
  while ($listener.IsListening) {
    $ctx = $listener.GetContext()
    try {
      $path = $ctx.Request.Url.AbsolutePath
      $method = $ctx.Request.HttpMethod
      $qs = $ctx.Request.QueryString

      if ($path -eq "/" -or $path -eq "/index.html") {
        Send-Bytes $ctx ([IO.File]::ReadAllBytes("$root/webui/index.html")) "text/html; charset=utf-8"
      }
      elseif ($path -eq "/api/configs") {
        $cfgs = Get-ChildItem "$root/config/*.json" | ForEach-Object { $_.BaseName }
        Send-Json $ctx @{ configs = @($cfgs) }
      }
      elseif ($path -eq "/api/status") {
        Send-Json $ctx @{ running = (Test-Running); config = $script:botConfig }
      }
      elseif ($path -eq "/api/start" -and $method -eq "POST") {
        if (-not $ReadOnly -and -not (Test-Running)) {
          $cfg = $qs["config"]; if (-not $cfg) { $cfg = "demo-dca" }
          # Optional strategy override (env wins over the config file).
          $strat = $qs["strategy"]
          if ($strat -eq "scalping") {
            $env:TBOT_SCALPING__ENABLED = "true"; $env:TBOT_STRATEGY__ACTIVE = "trend"
          } elseif ($strat) {
            $env:TBOT_SCALPING__ENABLED = "false"; $env:TBOT_STRATEGY__ACTIVE = $strat
          } else {
            Remove-Item env:TBOT_SCALPING__ENABLED -ErrorAction SilentlyContinue
            Remove-Item env:TBOT_STRATEGY__ACTIVE -ErrorAction SilentlyContinue
          }
          # Optional symbol override(s). `symbols` (comma list) wins over `symbol`.
          $sym = $qs["symbol"]; $syms = $qs["symbols"]
          Remove-Item env:TBOT_SYMBOL -ErrorAction SilentlyContinue
          Remove-Item env:TBOT_SYMBOLS -ErrorAction SilentlyContinue
          if ($syms) { $env:TBOT_SYMBOLS = ($syms.ToUpper() -replace '\s','') }
          elseif ($sym) { $env:TBOT_SYMBOL = $sym.ToUpper() }
          $tag = if ($syms) { $syms } else { $sym }
          $script:botConfig = (@($cfg, $strat, $tag) | Where-Object { $_ }) -join " / "
          $script:bot = Start-Process -FilePath "$root\build\tbot.exe" `
            -ArgumentList @("--config", "config\$cfg.json") `
            -WorkingDirectory $root -WindowStyle Hidden -PassThru
        }
        Send-Json $ctx @{ running = (Test-Running); config = $script:botConfig }
      }
      elseif ($path -eq "/api/stop" -and $method -eq "POST") {
        if (-not $ReadOnly) {
          if (Test-Running) { try { $script:bot.Kill() } catch {} }
          Get-Process tbot -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
          $script:bot = $null
        }
        Send-Json $ctx @{ running = (Test-Running); readonly = [bool]$ReadOnly }
      }
      elseif ($path -eq "/api/logs") {
        $file = $qs["file"]; if ($file -notmatch "^(trading|system|scalping)$") { $file = "trading" }
        $n = [int]($qs["n"]); if ($n -le 0) { $n = 80 }
        $lf = "$root/logs/$file.log"
        $txt = if (Test-Path $lf) { (Get-Content $lf -Tail $n) -join "`n" } else { "" }
        Send-Text $ctx $txt
      }
      elseif ($path -eq "/api/orders") { Send-Json $ctx (Get-Orders) }
      elseif ($path -eq "/api/balance") { Send-Json $ctx (Get-Balance $qs["acct"]) }
      elseif ($path -eq "/api/prices") { Send-Json $ctx (Get-Prices) }
      elseif ($path -eq "/api/screener") { Send-Json $ctx (Get-Screener $qs["by"]) }
      elseif ($path -eq "/api/fills") { Send-Json $ctx (Get-Fills) }
      elseif ($path -eq "/api/history") { Send-Json $ctx (Get-History) }
      elseif ($path -eq "/api/trades") { Send-Json $ctx (Get-Trades) }
      elseif ($path -eq "/api/equity") { Send-Json $ctx (Get-Equity $qs["acct"]) }
      elseif ($path -eq "/api/kpi") { Send-Json $ctx (Get-Kpi) }
      elseif ($path -eq "/api/strategies") { Send-Json $ctx (Get-Strategies) }
      elseif ($path -eq "/api/tracks") {
        $t = Get-Tracks
        if ($t.ok) {
          # build a FRESH object — Get-Tracks returns the cached ref; mutating $t.tracks
          # in place would append E on every poll (duplicate E cards) until the cache expires.
          $merged = @($t.tracks)
          try { $e = Get-TracksE; $merged = @($merged + $e) } catch {}
          try { Get-Balance 'real' | Out-Null } catch {}   # keep sampling real equity for its chart
          Send-Json $ctx @{ ok = $true; since = $t.since; tracks = $merged }
        } else { Send-Json $ctx $t }
      }
      elseif ($path -eq "/api/execution") { Send-Json $ctx (Get-Execution $qs["acct"]) }
      elseif ($path -eq "/api/positions") { Send-Json $ctx (Get-Positions $qs["acct"]) }
      elseif ($path -eq "/api/bots") { Send-Json $ctx (Get-Bots) }
      else { Send-Text $ctx "not found" "text/plain" }
    } catch {
      try { Send-Text $ctx ("error: " + $_.Exception.Message) } catch {}
    }
  }
} finally {
  if (-not $ReadOnly -and (Test-Running)) { try { $script:bot.Kill() } catch {} }
  $listener.Stop()
}
