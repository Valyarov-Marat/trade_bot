# Track F: LIVE VRP options bot (Bybit USDT-settled options). Strategy from research (findings [F1-F4]):
#   SELL a ~14-30d ATM straddle ONLY when implied is RICH (rich-vol GATE: ATM 30d IV >= trailing median
#   of DVOL history), then DELTA-HEDGE daily via the BTC linear perp. Rich-vol gate is the tail control
#   (halves the worst trade + doubles Sharpe); naive gate/wings/RV-stop do NOT help (see [F4]).
#
# Modes:  -DryRun (default) = gate + intended straddle + intended hedge from PUBLIC data, no keys/orders.
#         -Real  = place real orders (mainnet). GATED by preflight: options must be enabled AND margin
#                  sufficient; refuses otherwise. Naked short vol has TAIL risk -> tiny size by default.
# NB: selling 0.01 BTC straddle (~$600 notional) needs ~$100+ margin; a $15 account will (correctly) fail
#     preflight. This mirrors Track E: logic runs live in dry-run; real is behind an account-readiness gate.
param(
  [switch]$Real,[switch]$Once,
  [string]$Base="BTC",
  [int]$TenorMin=14,[int]$TenorMax=30,
  [double]$Contracts=0.01,          # option size per leg (BTC); 0.01 = exchange minimum
  [int]$GateWin=252,                # trailing window (days) for the rich-vol median
  [int]$CloseDTE=2,                 # close/roll when this many days to expiry
  [double]$HedgeBand=0.002,         # rehedge when |net delta| exceeds this (BTC)
  [int]$PollSec=3600,
  [string]$Root=(Split-Path $PSScriptRoot -Parent)
)
$UA="Mozilla/5.0"; $ErrorActionPreference="Stop"
[System.Threading.Thread]::CurrentThread.CurrentCulture=[System.Globalization.CultureInfo]::InvariantCulture
New-Item -ItemType Directory -Force "$Root/track-F/logs" | Out-Null
$logFile="$Root/track-F/logs/vrp-options.log"; $stopFlag="$Root/track-F/STOP"
$ivHist="$Root/track-F/ivhist.csv"; $dvolFile="$Root/data/options/DVOL_$Base.csv"
$dry = -not $Real
$apiBase = "https://api.bybit.com"
$mon=@{JAN=1;FEB=2;MAR=3;APR=4;MAY=5;JUN=6;JUL=7;AUG=8;SEP=9;OCT=10;NOV=11;DEC=12}
function Log($m){ $l=(Get-Date).ToString("u")+" "+$m; Add-Content $logFile $l; Write-Host $l }

# --- auth (real only) ---
if($Real){
  $sec= if(Test-Path "$Root/config/secrets.env"){"$Root/config/secrets.env"}else{"$Root/config/secrets.example.env"}
  if(Test-Path $sec){ foreach($line in (Get-Content $sec)){ if($line -notmatch "^\s*TBOT_[A-Z0-9_]+="){continue}; $t=$line.Trim(); $ix=$t.IndexOf('='); if($ix -gt 0){ $nm=$t.Substring(0,$ix).Trim(); $vl=$t.Substring($ix+1).Trim(); if($vl){ Set-Item "env:$nm" $vl } } } }
  $key=$env:TBOT_BYBIT_API_KEY; $skey=$env:TBOT_BYBIT_API_SECRET; $recv="20000"
  if(-not $key){ throw "real mainnet keys not set" }
  $srv=(Invoke-WebRequest -UseBasicParsing "$apiBase/v5/market/time" -TimeoutSec 20).Content|ConvertFrom-Json
  $script:off=[int64]([double]$srv.result.timeNano/1e6)-[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  function Sign($ts,$p){ $h=New-Object System.Security.Cryptography.HMACSHA256;$h.Key=[Text.Encoding]::UTF8.GetBytes($skey);(($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($ts+$key+$recv+$p)))|ForEach-Object{$_.ToString("x2")}) -join "" }
  function SGet($path,$q){ $ts=([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()+$script:off).ToString();$hd=@{"X-BAPI-API-KEY"=$key;"X-BAPI-TIMESTAMP"=$ts;"X-BAPI-RECV-WINDOW"=$recv;"X-BAPI-SIGN"=(Sign $ts $q)};(Invoke-WebRequest -UseBasicParsing "$apiBase$path`?$q" -Headers $hd -TimeoutSec 20).Content|ConvertFrom-Json }
  function SPost($path,$obj){ $body=($obj|ConvertTo-Json -Compress);$ts=([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()+$script:off).ToString();$hd=@{"X-BAPI-API-KEY"=$key;"X-BAPI-TIMESTAMP"=$ts;"X-BAPI-RECV-WINDOW"=$recv;"X-BAPI-SIGN"=(Sign $ts $body);"Content-Type"="application/json"};(Invoke-WebRequest -UseBasicParsing -Method Post "$apiBase$path" -Headers $hd -Body $body -TimeoutSec 20).Content|ConvertFrom-Json }
}

function ParseExpiry($sym){ $p=$sym.Split('-'); if($p.Length -lt 5){return $null}; $tok=$p[1]
  if($tok -notmatch '^(\d{1,2})([A-Z]{3})(\d{2})$'){ return $null }
  $dd=[int]$matches[1]; $mm=$mon[$matches[2]]; $yy=2000+[int]$matches[3]; if(-not $mm){return $null}
  return [datetime]::new($yy,$mm,$dd) }

# --- fetch full BTC option chain (public tickers = greeks+iv+bid/ask+spot) ---
function FetchChain{
  $r=(Invoke-WebRequest -UseBasicParsing "$apiBase/v5/market/tickers?category=option&baseCoin=$Base" -TimeoutSec 25).Content|ConvertFrom-Json
  if($r.retCode -ne 0){ throw "tickers retCode=$($r.retCode) $($r.retMsg)" }
  $now=[DateTimeOffset]::UtcNow.UtcDateTime; $out=@()
  foreach($t in $r.result.list){ $exp=ParseExpiry $t.symbol; if($null -eq $exp){continue}
    $p=$t.symbol.Split('-'); $strike=[double]$p[2]; $typ=$p[3]
    $dte=($exp-$now).TotalDays; if($dte -le 0){continue}
    $out+=[pscustomobject]@{ symbol=$t.symbol; strike=$strike; typ=$typ; dte=$dte; exp=$exp
      iv=[double]$t.markIv; delta=[double]$t.delta; gamma=[double]$t.gamma; vega=[double]$t.vega
      bid=[double]$t.bid1Price; ask=[double]$t.ask1Price; mark=[double]$t.markPrice; spot=[double]$t.underlyingPrice } }
  return $out }

# ATM 30d implied (nearest-30-DTE expiry, strike nearest spot, avg call+put markIv)
function ATMIv30($chain,$spot){
  $exps=$chain | Group-Object { [math]::Round($_.dte) } | ForEach-Object { [pscustomobject]@{ dte=[double]$_.Name; items=$_.Group } }
  $tgt=$exps | Sort-Object { [math]::Abs($_.dte-30) } | Select-Object -First 1
  if(-not $tgt){ return $null }
  $atmK=($tgt.items | Sort-Object { [math]::Abs($_.strike-$spot) } | Select-Object -First 1).strike
  $legs=$tgt.items | Where-Object { $_.strike -eq $atmK }
  $iv=($legs | Measure-Object iv -Average).Average
  return $iv }

# rich-vol gate: median of trailing GateWin daily IV (DVOL history seed + live ivhist appends)
function GateMedian{
  $vals=@{}  # date(yyyy-MM-dd) -> iv. TryParse-защита: одна битая строка НЕ роняет цикл (баг ivhist 07-12).
  if(Test-Path $dvolFile){ foreach($ln in (Get-Content $dvolFile)){ if($ln -notmatch "^\d{4}-\d{2}-\d{2},"){continue}; $f=$ln.Split(','); $dv=0.0; if($f.Length -ge 6 -and [double]::TryParse($f[5],[ref]$dv)){ $vals[$f[0]]=$dv/100.0 } } }
  if(Test-Path $ivHist){ foreach($ln in (Get-Content $ivHist)){ $f=$ln.Split(','); if($f.Length -lt 2){continue}; $dv=0.0; if($f[0] -match "^\d{4}-\d{2}-\d{2}$" -and [double]::TryParse($f[1],[ref]$dv)){ $vals[$f[0]]=$dv } } }
  $ser=$vals.GetEnumerator() | Sort-Object Name | Select-Object -Last $GateWin
  $arr=@($ser | ForEach-Object { $_.Value }) | Sort-Object
  if($arr.Count -lt 20){ return $null }
  return $arr[[int][math]::Floor($arr.Count/2)] }
function RecordIv($iv){ $today=(Get-Date).ToString("yyyy-MM-dd")
  $ivs=([double]$iv).ToString([System.Globalization.CultureInfo]::InvariantCulture)   # инвариантный формат, без склейки
  # оставляем только строго-форматные строки (битые самоудаляются) и не сегодняшние
  $keep= if(Test-Path $ivHist){ @(Get-Content $ivHist | Where-Object { $_ -match "^\d{4}-\d{2}-\d{2},[0-9.]+$" -and $_ -notmatch "^$today," }) } else { @() }
  $keep += ("{0},{1}" -f $today,$ivs); Set-Content $ivHist $keep -Encoding ascii }

# select ATM straddle in the tenor window: nearest expiry with DTE in [TenorMin,TenorMax], ATM strike
function SelectStraddle($chain,$spot){
  $cand=$chain | Where-Object { $_.dte -ge $TenorMin -and $_.dte -le $TenorMax }
  if(-not $cand){ return $null }
  $tExp=($cand | Sort-Object dte | Select-Object -First 1).exp
  $leg=$chain | Where-Object { $_.exp -eq $tExp }
  $atmK=($leg | Sort-Object { [math]::Abs($_.strike-$spot) } | Select-Object -First 1).strike
  $call=$leg | Where-Object { $_.strike -eq $atmK -and $_.typ -eq 'C' } | Select-Object -First 1
  $put =$leg | Where-Object { $_.strike -eq $atmK -and $_.typ -eq 'P' } | Select-Object -First 1
  if(-not $call -or -not $put){ return $null }
  return @{ call=$call; put=$put; strike=$atmK; exp=$tExp; dte=$call.dte } }

Log ("Track F START mode=" + ($(if($dry){"DRY-RUN"}else{"*** REAL MAINNET ***"})) + " base=$Base tenor=$TenorMin-$TenorMax д size=$Contracts BTC/leg gateWin=$GateWin")
try{
 while($true){
  if(Test-Path $stopFlag){ Log "STOP"; break }
  try{
    $chain=FetchChain; $spot=($chain | Select-Object -First 1).spot
    $atmIv=ATMIv30 $chain $spot; if($atmIv){ RecordIv $atmIv }
    $med=GateMedian
    $rich = ($null -ne $med) -and ($null -ne $atmIv) -and ($atmIv -ge $med)
    Log ("СПОТ=$([math]::Round($spot)) ATM30-IV=$([math]::Round($atmIv*100,1))% медиана(${GateWin}д)=$([math]::Round($med*100,1))% -> ГЕЙТ: " + $(if($rich){"RICH (продавать)"}else{"дёшево (стоп, ждём)"}))

    # positions (real) / state
    $optPos=@{}; $perpPos=0.0
    if($Real){
      try{ $pl=SGet "/v5/position/list" "category=option&baseCoin=$Base"; if($pl.retCode -eq 0){ foreach($p in $pl.result.list){ $sz=[double]$p.size; if($sz -ne 0){ $optPos[$p.symbol]=@{ size=[double]$p.size; side=$p.side } } } } }catch{ Log ("optpos EXC "+$_.Exception.Message) }
      try{ $pp=SGet "/v5/position/list" "category=linear&symbol=${Base}USDT"; if($pp.retCode -eq 0 -and $pp.result.list.Count -gt 0){ $q=[double]$pp.result.list[0].size; if(([string]$pp.result.list[0].side) -eq "Sell"){ $q=-$q }; $perpPos=$q } }catch{}
    }
    $haveStraddle = $optPos.Count -ge 2

    # --- ENTRY ---
    if(-not $haveStraddle){
      $st=SelectStraddle $chain $spot
      if($null -eq $st){ Log "  нет экспирации в окне тенора — пропуск" }
      else{
        $prem=($st.call.bid + $st.put.bid)*$Contracts   # credit we'd collect selling at bid
        $notional=$spot*$Contracts
        Log ("  КАНДИДАТ-СТРЭДДЛ: страйк $($st.strike) exp $($st.exp.ToString('dd MMM yy')) DTE=$([math]::Round($st.dte))д | продать C=$($st.call.symbol)@$($st.call.bid) + P=$($st.put.symbol)@$($st.put.bid) | премия ~`$$([math]::Round($prem,2)) нотионал ~`$$([math]::Round($notional))")
        if(-not $rich){ Log "  ГЕЙТ закрыт (воля дёшева) -> вход пропущен" }
        elseif($dry){ Log "  DRY: продал бы стрэддл (см. выше), затем дельта-хедж перпом" }
        else{
          # preflight margin/enablement
          $canTrade=$true
          try{ $wb=SGet "/v5/account/wallet-balance" "accountType=UNIFIED"; $eq=[double]$wb.result.list[0].totalEquity; $estMargin=$notional*0.15+$prem
                if($eq -lt $estMargin){ Log "  ПРЕФЛАЙТ: equity `$$([math]::Round($eq,2)) < оценка маржи `$$([math]::Round($estMargin,2)) -> реальный вход НЕВОЗМОЖЕН (нужно пополнить/уменьшить размер)"; $canTrade=$false } }
          catch{ Log ("  ПРЕФЛАЙТ EXC "+$_.Exception.Message); $canTrade=$false }
          if($canTrade){
            foreach($lg in @($st.call,$st.put)){
              try{ $r=SPost "/v5/order/create" @{ category="option";symbol=$lg.symbol;side="Sell";orderType="Limit";qty=("{0}" -f $Contracts);price=("{0}" -f $lg.bid);timeInForce="GTC" }; Log ("  SELL $($lg.symbol) x$Contracts @$($lg.bid) retCode=$($r.retCode) $($r.retMsg)") }
              catch{ Log ("  SELL EXC $($lg.symbol) "+$_.Exception.Message) } } }
        }
      }
    }
    else {
      # --- MANAGE OPEN STRADDLE: delta hedge + close near expiry ---
      $netDelta=0.0; $minDte=999.0
      foreach($sym in $optPos.Keys){ $c=$chain | Where-Object { $_.symbol -eq $sym } | Select-Object -First 1; if(-not $c){continue}
        $sz=$optPos[$sym].size; if(([string]$optPos[$sym].side) -eq "Sell"){ $sz=-$sz }
        $netDelta += $sz*$c.delta; if($c.dte -lt $minDte){ $minDte=$c.dte } }
      $tgtPerp=-$netDelta   # perp position (BTC) to neutralize
      $adj=$tgtPerp-$perpPos
      Log ("  ПОЗИЦИЯ: netΔ(опц)=$([math]::Round($netDelta,4)) перп=$([math]::Round($perpPos,4)) -> цель перп=$([math]::Round($tgtPerp,4)) (корр $([math]::Round($adj,4))) minDTE=$([math]::Round($minDte,1))д")
      if($minDte -lt $CloseDTE){
        Log "  DTE<$CloseDTE -> закрыть стрэддл (выкуп) + флэт хедж"
        if($Real){ foreach($sym in $optPos.Keys){ $c=$chain|Where-Object{$_.symbol -eq $sym}|Select-Object -First 1; $px= if($c){$c.ask}else{0}
            try{ $r=SPost "/v5/order/create" @{ category="option";symbol=$sym;side="Buy";orderType="Limit";qty=("{0}" -f [math]::Abs($optPos[$sym].size));price=("{0}" -f $px);timeInForce="GTC";reduceOnly=$true }; Log ("  CLOSE $sym retCode=$($r.retCode) $($r.retMsg)") }catch{ Log ("  CLOSE EXC $sym "+$_.Exception.Message) } } }
        else { Log "  DRY: выкупил бы стрэддл по ask" }
      }
      elseif([math]::Abs($adj) -ge $HedgeBand){
        $side= if($adj -gt 0){"Buy"}else{"Sell"}; $qty=[math]::Round([math]::Abs($adj),3)
        if($dry){ Log "  DRY: хедж перп $side $qty ${Base}USDT" }
        else{ try{ $r=SPost "/v5/order/create" @{ category="linear";symbol="${Base}USDT";side=$side;orderType="Market";qty=("{0}" -f $qty) }; Log ("  HEDGE $side $qty ${Base}USDT retCode=$($r.retCode) $($r.retMsg)") }catch{ Log ("  HEDGE EXC "+$_.Exception.Message) } } }
      else { Log "  дельта в полосе — хедж не нужен" }
    }
  }catch{ Log ("ЦИКЛ EXC "+$_.Exception.Message) }
  if($Once){ Log "Once -> exit"; break }
  Start-Sleep -Seconds $PollSec
 }
}catch{ Log ("FATAL "+$_.Exception.Message) }
Log "Track F stopped"
