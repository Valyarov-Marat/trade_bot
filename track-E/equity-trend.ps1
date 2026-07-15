# Track E: LIVE (demo) daily TREND bot on tokenized stocks. Signal: daily close > SMA(Nsma)
# (aggregated from Bybit 60m), long-flat, equal-weight basket (excludes crypto-proxies). Holds
# uptrending names, flat others; daily rebalance. Diversifier vs crypto Track A (corr~0.19).
# -DryRun (default) = compute signals + intended targets from PUBLIC data (no keys). -Live = trade demo.
# NOTE: tokenized stocks require a trading agreement on the account (Bybit retCode 110126) — that
# account-level step is the gate to actual market-testing. Signal/logic here are self-contained.
param(
  [int]$Nsma=100,[double]$NotionalPerName=30.0,[int]$MaxNames=12,
  [switch]$Live,[switch]$Real,[switch]$Once,[int]$PollSec=3600,
  [string]$Root=(Split-Path $PSScriptRoot -Parent)
)
$UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64)"
$ErrorActionPreference="Stop"
[System.Threading.Thread]::CurrentThread.CurrentCulture=[System.Globalization.CultureInfo]::InvariantCulture
if($IsWindows -ne $false){ $env:PATH="$Root\build\vcpkg_installed\x64-windows\bin;"+$env:PATH }
New-Item -ItemType Directory -Force "$Root/track-E/logs" | Out-Null
$logFile="$Root/track-E/logs/equity-trend.log"; $stopFlag="$Root/track-E/STOP"
$dry = -not ($Live -or $Real)
function Log($m){ $l=(Get-Date).ToString("u")+" "+$m; Add-Content $logFile $l; Write-Host $l }
$base = if($Real){"https://api.bybit.com"}elseif($Live){"https://api-demo.bybit.com"}else{"https://api.bybit.com"}  # dry uses public mainnet
$exclude=@("MSTRUSDT","COINUSDT","CRCLUSDT","HOODUSDT","TUSDT","CVXUSDT","FUSDT")  # крипто-прокси/ложняки
# universe = tokenized-stock symbols
$uniFile="$Root\datasets\stocks-universe.csv"
$universe=@(); if(Test-Path $uniFile){ foreach($r in (Import-Csv $uniFile)){ if($exclude -notcontains $r.symbol){ $universe+=$r.symbol } } }

# --- auth (needed for -Live demo or -Real mainnet) ---
if($Live -or $Real){
  $sec= if(Test-Path "$Root/config/secrets.env"){"$Root/config/secrets.env"}else{"$Root/config/secrets.example.env"}
  if(Test-Path $sec){ foreach($line in (Get-Content $sec)){ if($line -notmatch "^\s*TBOT_[A-Z0-9_]+="){continue}; $t=$line.Trim(); $i=$t.IndexOf('='); if($i -gt 0){ $nm=$t.Substring(0,$i).Trim(); $vl=$t.Substring($i+1).Trim(); if($vl){ Set-Item "env:$nm" $vl } } } }
  if($Real){ $key=$env:TBOT_BYBIT_API_KEY; $skey=$env:TBOT_BYBIT_API_SECRET }
  else { $key= if($env:TBOT_BYBIT_DEMO_API_KEY){$env:TBOT_BYBIT_DEMO_API_KEY}else{$env:TBOT_BYBIT_TESTNET_API_KEY}; $skey=if($env:TBOT_BYBIT_DEMO_API_SECRET){$env:TBOT_BYBIT_DEMO_API_SECRET}else{$env:TBOT_BYBIT_TESTNET_API_SECRET} }
  $recv="20000"; if(-not $key){ throw ($(if($Real){"real mainnet"}else{"demo"})+" keys not set") }
  $srv=(Invoke-WebRequest -UseBasicParsing "$base/v5/market/time" -TimeoutSec 20).Content|ConvertFrom-Json
  $script:off=[int64]([double]$srv.result.timeNano/1e6)-[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  function Sign($ts,$p){ $h=New-Object System.Security.Cryptography.HMACSHA256;$h.Key=[Text.Encoding]::UTF8.GetBytes($skey);(($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($ts+$key+$recv+$p)))|ForEach-Object{$_.ToString("x2")}) -join "" }
  function SGet($path,$q){ $ts=([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()+$script:off).ToString();$hd=@{"X-BAPI-API-KEY"=$key;"X-BAPI-TIMESTAMP"=$ts;"X-BAPI-RECV-WINDOW"=$recv;"X-BAPI-SIGN"=(Sign $ts $q)};(Invoke-WebRequest -UseBasicParsing "$base$path`?$q" -Headers $hd -TimeoutSec 20).Content|ConvertFrom-Json }
  function SPost($path,$obj){ $body=($obj|ConvertTo-Json -Compress);$ts=([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()+$script:off).ToString();$hd=@{"X-BAPI-API-KEY"=$key;"X-BAPI-TIMESTAMP"=$ts;"X-BAPI-RECV-WINDOW"=$recv;"X-BAPI-SIGN"=(Sign $ts $body);"Content-Type"="application/json"};(Invoke-WebRequest -UseBasicParsing -Method Post "$base$path" -Headers $hd -Body $body -TimeoutSec 20).Content|ConvertFrom-Json }
}
# signal from the UNDERLYING equity daily (Yahoo, deep history -> robust SMA). AAPLUSDT->AAPL, AMDSTOCK->AMD.
function Underlying($sym){ $u=$sym -replace 'USDT',''; if($u -match 'STOCK$'){ $u=$u -replace 'STOCK$','' }; return $u }
function DailyCloses($sym){ $u=Underlying $sym
  try{ $r=(Invoke-WebRequest -UseBasicParsing "https://query1.finance.yahoo.com/v8/finance/chart/$u`?interval=1d&range=1y" -Headers @{ "User-Agent"=$UA } -TimeoutSec 20).Content|ConvertFrom-Json }catch{ return $null }
  if($r.chart.error -or -not $r.chart.result){ return $null }
  $res=$r.chart.result[0]; $q=$res.indicators.quote[0]; if(-not $q.close){ return $null }
  $arr=@(); foreach($c in $q.close){ if($null -ne $c){ $arr+=[double]$c } }; return ,$arr }
function InTrend($daily){ $n=$daily.Count; if($n -lt ($Nsma+2)){ return $null }
  $s=0.0; for($i=$n-$Nsma;$i -lt $n;$i++){ $s+=$daily[$i] }; $sma=$s/$Nsma
  return @{ close=$daily[$n-1]; sma=$sma; up=($daily[$n-1] -gt $sma); days=$n } }

$modeStr = if($dry){"DRY-RUN (signals only)"}elseif($Real){"*** REAL MAINNET ***"}else{"*** LIVE DEMO ***"}
Log ("Track E START mode=$modeStr base=$base SMA$Nsma экв.вес notional=`$$NotionalPerName maxNames=$MaxNames universe=$($universe.Count)")
try{
 while($true){
  if(Test-Path $stopFlag){ Log "STOP"; break }
  $trend=@()
  foreach($sym in $universe){ $d=DailyCloses $sym; if($null -eq $d){continue}; $t=InTrend $d; if($null -eq $t){continue}
    if($t.up){ $trend+=[pscustomobject]@{ sym=$sym; close=$t.close; sma=[math]::Round($t.sma,2); days=$t.days } } }
  $targets=$trend | Select-Object -First $MaxNames
  Log ("СИГНАЛ: в аптренде $($trend.Count)/$($universe.Count); целевая корзина (лонг, экв.вес): " + (($targets|ForEach-Object{$_.sym -replace 'USDT',''}) -join ','))
  if($dry){
    foreach($x in $targets){ Log ("  DRY LONG {0}: close={1} > SMA$Nsma={2} (дней {3}) notional=`$$NotionalPerName" -f ($x.sym -replace 'USDT',''),$x.close,$x.sma,$x.days) }
  } else {
    # live: query positions, rebalance to target longs (market), close non-targets
    $have=@{}; try{ $pl=SGet "/v5/position/list" "category=linear&settleCoin=USDT"; if($pl.retCode -eq 0){ foreach($p in $pl.result.list){ $sz=[double]$p.size; if($sz -gt 0){ $have[$p.symbol]=$sz } } } }catch{ Log ("pos EXC "+$_.Exception.Message) }
    $tset=@{}; foreach($x in $targets){ $tset[$x.sym]=1 }
    foreach($sym in $tset.Keys){ if(-not $have.ContainsKey($sym)){
        $ins=(Invoke-WebRequest -UseBasicParsing "$base/v5/market/instruments-info?category=linear&symbol=$sym" -TimeoutSec 15).Content|ConvertFrom-Json
        $tick=[double]$ins.result.list[0].priceFilter.tickSize; $step=[double]$ins.result.list[0].lotSizeFilter.qtyStep; $minNot=[double]$ins.result.list[0].lotSizeFilter.minNotionalValue; $px=[double]((Invoke-WebRequest -UseBasicParsing "$base/v5/market/tickers?category=linear&symbol=$sym" -TimeoutSec 15).Content|ConvertFrom-Json).result.list[0].lastPrice
        if($px -le 0){continue}
        # round UP to meet the exchange min notional (Bybit 110094 иначе). notional = max(запрошенный, min биржи)+буфер.
        $notl=[math]::Max($NotionalPerName,$(if($minNot -gt 0){$minNot}else{5.0}))+0.25
        $qty=[math]::Round([math]::Ceiling(($notl/$px)/$step)*$step,8); if($qty -le 0){continue}
        try{ $r=SPost "/v5/order/create" @{ category="linear";symbol=$sym;side="Buy";orderType="Market";qty=("{0}" -f $qty);positionIdx=0 }; Log ("BUY $sym qty=$qty retCode=$($r.retCode) $($r.retMsg)") }catch{ Log ("BUY EXC $sym "+$_.Exception.Message) } } }
    foreach($sym in $have.Keys){ if(-not $tset.ContainsKey($sym)){
        try{ $r=SPost "/v5/order/create" @{ category="linear";symbol=$sym;side="Sell";orderType="Market";qty=("{0}" -f $have[$sym]);reduceOnly=$true }; Log ("CLOSE $sym qty=$($have[$sym]) retCode=$($r.retCode) $($r.retMsg)") }catch{ Log ("CLOSE EXC $sym "+$_.Exception.Message) } } }
  }
  if($Once){ Log "Once -> exit"; break }
  Start-Sleep -Seconds $PollSec
 }
}catch{ Log ("FATAL "+$_.Exception.Message) }
Log "Track E stopped"