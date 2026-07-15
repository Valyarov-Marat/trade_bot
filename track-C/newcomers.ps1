# Track C: LIVE DEMO pump-fade on FRESH LISTINGS (hypothesis: newly-listed junk is extra
# fade-prone). SHORT via post-only limit on a volume+price hype spike; native exchange SL at
# stopATR*ATR; client-side timeout close after HOLD hours. Isolated from Track A (own process,
# own logs, own symbols; same demo account). Reuses mm.ps1's proven signed-REST primitives.
# Safety: post-only entries, one position/symbol, maxOpen cap, per-symbol cooldown, tiny notional.
# -DryRun (default ON) logs intended orders WITHOUT sending. Flip off to trade for real (demo).
param(
  # FreshDays 45->14: backtest (c-theories, 3693 сделки) — эдж живёт в <=14д (+2.7%/сд, PF 2.17),
  # а 14-45д ОТРИЦАТЕЛЕН (-0.37%/сд, PF 0.89). Гипотеза «свежак фейдится» подтверждена буквально.
  [int]$FreshDays=14,           # "newcomer" = listed within N days
  # Таймфрейм сигнала. 15m прошёл бэктест (c-15m: x2.8 сигналов при том же PF 1.265, хвост мягче):
  # запускать с -IntervalMin 15 -W 672 (окно baseline = те же 7 дней в барах ТФ). Дефолт 60m/168.
  [int]$IntervalMin=60,
  [int]$W=168,[double]$Kv=4.0,[double]$Kq=3.0,
  # WickMin: фильтр «внезапности» — шортим только спайки с ОТКЛОНЕНИЕМ (верхний фитиль >= доли бара).
  # Бэктест: wick>=0.3 -> +0.35%/сд PF 1.141 win 62.5% vs отсеяно PF 0.947 (монотонно 0.2->0.3, 0.4 ломается).
  [double]$WickMin=0.3,
  # BtcGate7d: пропуск входов при BTC 7d ret > порога. Соло работает (bull PF 0.91 vs 1.02), но ПОВЕРХ
  # фитиля пользы не добавил (PF 1.141->1.086) -> по умолчанию ВЫКЛ (0). Вкл: -BtcGate7d 0.05.
  # НЕ добавлены (теории ОПРОВЕРГНУТЫ бэктестом): запрет 2-го пампа кластера (инверсия: 2й+ памп фейдится
  # ЛУЧШЕ, PF 1.017 vs 0.981), фильтр низкого turnover (инверсия: <$1M PF 0.945 vs >=1M 1.016).
  [double]$BtcGate7d=0.0,
  # FundMin: вход только при funding >= порога. ОПРОВЕРГНУТ бэктестом (c-fundfilter, 1027 сд): глубоко
  # отрицательный funding на входе = ЛУЧШИЕ сделки (+0.825%/сд win 69.5%) — толпа шортов права, дамп
  # приходит. Фильтр на любом пороге отсеивал сделки лучше оставшихся -> ДЕФОЛТ ВЫКЛ (-999).
  # Ставка при этом ЛОГИРУЕТСЯ на каждом сигнале (телеметрия для live-статистики).
  [double]$FundMin=-999,
  [double]$stopATR=3.0,[int]$HoldHours=24,
  [double]$TpATR=2.0,           # take-profit at entry - TpATR*ATR (0 = off); captures the fade per pump-fade model
  [int]$CancelUnfilledH=4,      # cancel our unfilled post-only entries after N hours (no stale orphans)
  [double]$NotionalUSD=15.0,[int]$MaxOpen=4,[int]$CooldownH=12,
  [int]$PollSec=300,
  [double]$UniverseRefreshH=6.0, # автопересбор пула новичков каждые N часов (4-8ч)
  [switch]$Live,                # demo trading
  [switch]$Real,                # REAL mainnet trading (реальные ключи; сайзинг ужимать!)
  [switch]$Once,                # run exactly one cycle then exit (for validation)
  [string]$LogSuffix="",        # отдельный лог+STOP для второго инстанса (напр. "-shadow" для демо-шадоу)
  [string]$Root=(Split-Path $PSScriptRoot -Parent)
)
$ErrorActionPreference="Stop"
[System.Threading.Thread]::CurrentThread.CurrentCulture=[System.Globalization.CultureInfo]::InvariantCulture
if($IsWindows -ne $false){ $env:PATH="$Root\build\vcpkg_installed\x64-windows\bin;"+$env:PATH }
New-Item -ItemType Directory -Force "$Root/track-C/logs" | Out-Null
$logFile="$Root/track-C/logs/newcomers$LogSuffix.log"; $stopFlag="$Root/track-C/STOP$LogSuffix"
$dry = -not ($Live -or $Real)
function Log($m){ $l=(Get-Date).ToString("u")+" "+$m; Add-Content $logFile $l; Write-Host $l }

# --- keys: -Real -> mainnet + real keys (права Трека E); -Live -> demo; default dry ---
$sec= if(Test-Path "$Root/config/secrets.env"){"$Root/config/secrets.env"}else{"$Root/config/secrets.example.env"}
if(Test-Path $sec){ foreach($line in (Get-Content $sec)){ if($line -notmatch "^\s*TBOT_[A-Z0-9_]+="){ continue }; $t=$line.Trim(); $i=$t.IndexOf('='); if($i -gt 0){ $name=$t.Substring(0,$i).Trim(); $val=$t.Substring($i+1).Trim(); if($val){ Set-Item "env:$name" $val } } } }
if($Real){ $key=$env:TBOT_BYBIT_API_KEY; $skey=$env:TBOT_BYBIT_API_SECRET; $base="https://api.bybit.com" }
else{
  $key= if($env:TBOT_BYBIT_DEMO_API_KEY){$env:TBOT_BYBIT_DEMO_API_KEY}else{$env:TBOT_BYBIT_TESTNET_API_KEY}
  $skey=if($env:TBOT_BYBIT_DEMO_API_SECRET){$env:TBOT_BYBIT_DEMO_API_SECRET}else{$env:TBOT_BYBIT_TESTNET_API_SECRET}
  $base="https://api-demo.bybit.com" }
$recv="20000"
if(-not $key -or -not $skey){ throw "demo keys TBOT_BYBIT_DEMO_API_KEY/SECRET not set" }
$srv=(Invoke-WebRequest -UseBasicParsing "$base/v5/market/time" -TimeoutSec 20).Content|ConvertFrom-Json
$script:off=[int64]([double]$srv.result.timeNano/1e6)-[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
function Sign($ts,$p){ $h=New-Object System.Security.Cryptography.HMACSHA256; $h.Key=[Text.Encoding]::UTF8.GetBytes($skey); (($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($ts+$key+$recv+$p)))|ForEach-Object{$_.ToString("x2")}) -join "" }
function SGet($path,$q){ $ts=([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()+$script:off).ToString(); $hd=@{ "X-BAPI-API-KEY"=$key;"X-BAPI-TIMESTAMP"=$ts;"X-BAPI-RECV-WINDOW"=$recv;"X-BAPI-SIGN"=(Sign $ts $q) }; (Invoke-WebRequest -UseBasicParsing "$base$path`?$q" -Headers $hd -TimeoutSec 20).Content|ConvertFrom-Json }
function SPost($path,$obj){ $body=($obj|ConvertTo-Json -Compress); $ts=([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()+$script:off).ToString(); $hd=@{ "X-BAPI-API-KEY"=$key;"X-BAPI-TIMESTAMP"=$ts;"X-BAPI-RECV-WINDOW"=$recv;"X-BAPI-SIGN"=(Sign $ts $body);"Content-Type"="application/json" }; (Invoke-WebRequest -UseBasicParsing -Method Post "$base$path" -Headers $hd -Body $body -TimeoutSec 20).Content|ConvertFrom-Json }

# --- fresh-listing universe + instrument specs ---
# tokenized STOCKS are excluded: they are not pump-and-dump junk (equities have positive drift and our
# own Track E validated LONG daily trend on them — shorting their spikes fights a confirmed edge).
$stockSyms=@{}
$uniCsv="$Root/datasets/stocks-universe.csv"
if(Test-Path $uniCsv){ foreach($rw in (Import-Csv $uniCsv)){ if($rw.symbol){ $stockSyms[$rw.symbol]=1 } } }
$spec=@{}   # sym -> @{tick;step;minQty}
function Newcomers(){
  $r=(Invoke-WebRequest -UseBasicParsing "$base/v5/market/instruments-info?category=linear&limit=1000" -TimeoutSec 30).Content|ConvertFrom-Json
  $now=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); $out=@()
  foreach($it in $r.result.list){
    if($it.symbol -notlike "*USDT"){continue}; if($it.status -ne "Trading"){continue}
    if(("$($it.symbolType)" -eq "stock") -or $stockSyms.ContainsKey($it.symbol) -or $it.symbol -match "STOCK"){ continue }   # tokenized stock -> skip (API-маркер symbolType=stock + страховки)
    $lt=[int64]$it.launchTime; if($lt -le 0){continue}
    $ageD=($now-$lt)/86400000.0; if($ageD -gt $FreshDays){continue}
    $spec[$it.symbol]=@{ tick=[double]$it.priceFilter.tickSize; step=[double]$it.lotSizeFilter.qtyStep; minQty=[double]$it.lotSizeFilter.minOrderQty; ageD=[math]::Round($ageD,1) }
    $out+=$it.symbol
  }
  return ,$out }
function RStep($q,$s){ [math]::Round([math]::Round($q/$s)*$s,8) }
function RTick($p,$t){ [math]::Round([math]::Round($p/$t)*$t,8) }

function Klines($sym,$n){ $end=([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()+$script:off)
  $r=$null
  try{ $r=(Invoke-WebRequest -UseBasicParsing "$base/v5/market/kline?category=linear&symbol=$sym&interval=$IntervalMin&limit=$n&end=$end" -TimeoutSec 12).Content|ConvertFrom-Json }
  catch{ return $null }
  if($null -eq $r -or $r.retCode -ne 0 -or -not $r.result.list){return $null}
  $l=$r.result.list; [array]::Reverse($l)   # Bybit desc -> asc
  $m=$l.Count; $ot=[int64[]]::new($m);$hi=[double[]]::new($m);$lo=[double[]]::new($m);$cl=[double[]]::new($m);$vo=[double[]]::new($m)
  for($i=0;$i -lt $m;$i++){ $ot[$i]=[int64]$l[$i][0];$hi[$i]=[double]$l[$i][2];$lo[$i]=[double]$l[$i][3];$cl[$i]=[double]$l[$i][4];$vo[$i]=[double]$l[$i][5] }
  return @{ ot=$ot;hi=$hi;lo=$lo;cl=$cl;vo=$vo;n=$m } }

# spike test on the LAST CLOSED bar (index n-2; n-1 is forming). returns @{hit;ts;close;atr} or null
function SpikeCheck($d){
  $n=$d.n; if($n -lt ($W+5)){return $null}; $i=$n-2   # last closed
  $C=$d.cl;$Hi=$d.hi;$Lo=$d.lo;$Vo=$d.vo
  $sumA=0.0;$sumV=0.0;$cnt=0
  for($j=$i-$W;$j -lt $i;$j++){ if($j -lt 1){continue}; $sumA+=[math]::Abs([math]::Log($C[$j]/$C[$j-1])); $sumV+=$Vo[$j]; $cnt++ }
  if($cnt -lt 1){return $null}; $bA=$sumA/$cnt; $bV=$sumV/$cnt; if($bA -le 0 -or $bV -le 0){return $null}
  $ret=[math]::Log($C[$i]/$C[$i-1]); $ab=[math]::Abs($ret)
  # фильтр «внезапности»: верхний фитиль >= WickMin доли бара (спайк ОТКЛОНЁН от хая -> фейдится лучше)
  $rng=$Hi[$i]-$Lo[$i]; $wick= if($rng -gt 0){ ($Hi[$i]-$C[$i])/$rng } else { 0.0 }
  $hit = ($ab -ge $Kv*$bA) -and ($Vo[$i] -ge $Kq*$bV) -and ($ret -gt 0) -and ($wick -ge $WickMin)   # UP-spike + rejection
  # ATR14 (last)
  $k=2.0/15.0; $e=$Hi[0]-$Lo[0]; for($j=1;$j -le $i;$j++){ $tr=[math]::Max($Hi[$j]-$Lo[$j],[math]::Max([math]::Abs($Hi[$j]-$C[$j-1]),[math]::Abs($Lo[$j]-$C[$j-1]))); $e=$e+$k*($tr-$e) }
  return @{ hit=$hit; ts=$d.ot[$i]; close=$C[$i]; atr=$e; wick=[math]::Round($wick,2) } }

# BTC 7d return (для опц. режим-гейта BtcGate7d>0): публичный mainnet kline, не зависит от demo/real
function Btc7dRet(){
  try{ $r=(Invoke-WebRequest -UseBasicParsing "https://api.bybit.com/v5/market/kline?category=linear&symbol=BTCUSDT&interval=60&limit=169" -TimeoutSec 12).Content|ConvertFrom-Json
    if($r.retCode -ne 0 -or $r.result.list.Count -lt 169){ return $null }
    $lst=$r.result.list  # desc: [0]=новейший
    return ([double]$lst[0][4]/[double]$lst[168][4]-1.0) }catch{ return $null } }

$refreshCycles=[math]::Max(1,[int][math]::Round($UniverseRefreshH*3600.0/$PollSec))
$modeC= if($dry){"DRY-RUN (no orders)"}elseif($Real){"*** REAL MAINNET ***"}else{"*** LIVE DEMO ***"}
Log ("Track C START mode=$modeC TF=${IntervalMin}m W=$W freshDays=$FreshDays wickMin=$WickMin btcGate=$BtcGate7d notional=`$$NotionalUSD maxOpen=$MaxOpen stopATR=$stopATR tp=$TpATR hold=${HoldHours}h universeRefresh=${UniverseRefreshH}h($refreshCycles циклов)")
try{ $wb=SGet "/v5/account/wallet-balance" "accountType=UNIFIED"; Log ("auth self-test wallet retCode=$($wb.retCode) $($wb.retMsg)") }catch{ Log ("auth EXC "+$_.Exception.Message) }

$acted=@{}; $cooldownUntil=@{}; $slSet=@{}; $entryAtr=@{}; $skip=@{}   # openedAt убран: возраст позиции теперь из биржевого createdTime
$prevOpen=@{}   # для fill-rate feedback: новая позиция в manage-цикле = налив лимитки -> лог FILLED
$universe=@(); $cyc=0
try{
 while($true){
  if(Test-Path $stopFlag){ Log "STOP flag -> exit"; break }
  try{ Set-Content "$Root/track-C/.hb$LogSuffix" ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) }catch{}   # heartbeat для /api/bots (лог молчит без событий)
  if(($cyc % $refreshCycles) -eq 0){ try{ $universe=Newcomers; Log ("АВТОПЕРЕСБОР пула: newcomers=$($universe.Count): "+(($universe|Select-Object -First 12) -join ",")+"...") }catch{ Log ("universe EXC "+$_.Exception.Message) } }
  $cyc++
  # --- manage open positions (SL/TP + timeout). ONLY OURS: side=Sell AND symbol in the newcomer
  # universe ($spec). The demo account is SHARED with Track A (majors) — without this filter the
  # 24h timeout would market-close Track A's positions and foreign positions would eat MaxOpen.
  $openCount=0; $openSyms=@{}
  try{
    $pl=SGet "/v5/position/list" "category=linear&settleCoin=USDT"
    if($pl.retCode -eq 0 -and $pl.result.list){
      foreach($p0 in $pl.result.list){ $sz=[double]$p0.size; if($sz -le 0){continue}; $sym=[string]$p0.symbol; $side=[string]$p0.side
        if($side -ne "Sell" -or -not $spec.ContainsKey($sym)){ continue }   # не наша (Track A / чужая) — не трогаем и не считаем
        $openCount++; $openSyms[$sym]=1; $entry=[double]$p0.avgPrice
        if(-not $prevOpen.ContainsKey($sym)){ Log ("FILLED $sym size=$sz entry=$entry (лимитка налилась)") }
        # set native SL (+TP if TpATR>0) once, one trading-stop call (short -> SL above, TP below)
        if(-not $slSet.ContainsKey($sym) -and $entryAtr.ContainsKey($sym)){
          $sl=RTick ($entry+$stopATR*$entryAtr[$sym]) $spec[$sym].tick
          $body=@{ category="linear";symbol=$sym;stopLoss=("{0}" -f $sl);positionIdx=0 }
          $tpTxt=""
          if($TpATR -gt 0){ $tp=RTick ([math]::Max($spec[$sym].tick,$entry-$TpATR*$entryAtr[$sym])) $spec[$sym].tick; $body.takeProfit=("{0}" -f $tp); $tpTxt=" tp=$tp" }
          if($dry){ Log ("DRY setSL/TP $sym stop=$sl$tpTxt (entry=$entry)") ; $slSet[$sym]=1 }
          else { try{ $r=SPost "/v5/position/trading-stop" $body; Log ("setSL/TP $sym stop=$sl$tpTxt retCode=$($r.retCode) $($r.retMsg)"); if($r.retCode -eq 0){$slSet[$sym]=1} }catch{ Log ("setSL EXC $sym "+$_.Exception.Message) } }
        }
        # timeout close — age from the EXCHANGE position createdTime (survives restarts; no stale local clock)
        $crt=[int64]$p0.createdTime
        $ageH= if($crt -gt 0){ ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()-$crt)/3600000.0 } else { 0 }
        if($ageH -ge $HoldHours){
          if($dry){ Log ("DRY timeout-close $sym size=$sz (age=$([math]::Round($ageH,1))h)") }
          else{ try{ $r=SPost "/v5/order/create" @{ category="linear";symbol=$sym;side="Buy";orderType="Market";qty=("{0}" -f $sz);reduceOnly=$true }; Log ("TIMEOUT close $sym size=$sz retCode=$($r.retCode) $($r.retMsg)") }catch{ Log ("close EXC $sym "+$_.Exception.Message) } }
        }
      }
    }
    # cleanup: SL/TP flags of symbols that are flat again (allows fresh SL/TP on re-entry)
    foreach($ks in @($slSet.Keys)){ if(-not $openSyms.ContainsKey($ks)){ if($prevOpen.ContainsKey($ks)){ Log ("CLOSED $ks (позиция ушла — SL/TP/timeout)") }; $slSet.Remove($ks) } }
    $prevOpen=$openSyms
  }catch{ Log ("pos-manage EXC "+$_.Exception.Message) }
  # --- cancel OUR unfilled post-only entries older than CancelUnfilledH (no stale orphan limits) ---
  if(-not $dry){
    try{
      $oo=SGet "/v5/order/realtime" "category=linear&settleCoin=USDT&limit=50"
      if($oo.retCode -eq 0 -and $oo.result.list){
        $nowC=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        foreach($od in $oo.result.list){
          if(("$($od.orderLinkId)" -notlike "tcS*")){ continue }   # только наши
          $ageOH=($nowC-[int64]$od.createdTime)/3600000.0
          if($ageOH -ge $CancelUnfilledH){
            try{ $r=SPost "/v5/order/cancel" @{ category="linear";symbol=$od.symbol;orderId=$od.orderId }; Log ("CANCEL stale entry $($od.symbol) age=$([math]::Round($ageOH,1))h retCode=$($r.retCode)") }catch{ Log ("cancel EXC "+$_.Exception.Message) }
          } } }
    }catch{}
  }

  # --- scan newcomers for fresh up-spikes -> SHORT ---
  $nowMs=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  $gateOpen=$true
  if($BtcGate7d -gt 0){ $b7=Btc7dRet; if($null -ne $b7 -and $b7 -gt $BtcGate7d){ $gateOpen=$false; Log ("BTC-ГЕЙТ: 7d ret=$([math]::Round($b7*100,1))% > $($BtcGate7d*100)% (сильный бык) -> входы пропущены") } }
  foreach($sym in $universe){
    if(-not $gateOpen){ break }
    if($openCount -ge $MaxOpen){ break }
    if($skip.ContainsKey($sym)){ continue }   # untradeable (agreement-required / tokenized stock etc.)
    if($cooldownUntil.ContainsKey($sym) -and $nowMs -lt $cooldownUntil[$sym]){ continue }
    if(-not $spec.ContainsKey($sym)){ continue }
    $d=Klines $sym ($W+30); if($null -eq $d){ continue }
    $sc=SpikeCheck $d; if($null -eq $sc -or -not $sc.hit){ continue }
    if($acted.ContainsKey($sym) -and $acted[$sym] -ge $sc.ts){ continue }   # уже реагировали на этот бар
    # разместить post-only SELL по цене закрытия спайка (maker: заливается на возврате вверх)
    $tick=$spec[$sym].tick; $step=$spec[$sym].step; $minQty=$spec[$sym].minQty
    $px=RTick $sc.close $tick; if($px -le 0){continue}
    $qty=RStep ([math]::Max($minQty,$NotionalUSD/$px)) $step
    if($qty*$px -lt 5){ $qty=RStep ((5.5/$px)) $step }   # >= minNotional $5
    # $acted помечаем всегда (не спамить на тот же бар); cooldown — ТОЛЬКО при успешном ордере,
    # иначе отвергнутый по тех.причине сигнал (напр. dup-id) сгорал бы на 12ч.
    $acted[$sym]=$sc.ts; $entryAtr[$sym]=$sc.atr
    # funding на входе: телеметрия всегда + опциональный гейт FundMin (деф. ВЫКЛ — опровергнут бэктестом)
    $fRate=$null
    try{ $tk=(Invoke-WebRequest -UseBasicParsing "$base/v5/market/tickers?category=linear&symbol=$sym" -TimeoutSec 10).Content|ConvertFrom-Json
         if($tk.retCode -eq 0 -and $tk.result.list.Count -gt 0){ $fRate=[double]$tk.result.list[0].fundingRate } }catch{}
    $fTxt= if($null -ne $fRate){ "fund=$([math]::Round($fRate*100,4))%" } else { "fund=?" }
    if($FundMin -gt -900 -and $null -ne $fRate -and $fRate -lt $FundMin){ Log ("SKIP $sym по FundMin: $fTxt < $($FundMin*100)%"); continue }
    if($dry){ $cooldownUntil[$sym]=$nowMs+$CooldownH*3600000; Log ("DRY SHORT $sym (age=$($spec[$sym].ageD)d) sell limit qty=$qty @ $px  spikeClose=$($sc.close) atr=$([math]::Round($sc.atr,6)) wick=$($sc.wick) $fTxt") }
    else{
      # orderLinkId ДОЛЖЕН быть уникален на ордер: $nowMs один на цикл -> добавляем символ
      # (раньше все ордера цикла после первого умирали с retCode 110072 duplicate)
      try{ $r=SPost "/v5/order/create" @{ category="linear";symbol=$sym;side="Sell";orderType="Limit";qty=("{0}" -f $qty);price=("{0}" -f $px);timeInForce="PostOnly";positionIdx=0;orderLinkId=("tcS"+[string]$nowMs+"_"+$sym) }
        Log ("SHORT $sym (age=$($spec[$sym].ageD)d) qty=$qty @ $px wick=$($sc.wick) $fTxt retCode=$($r.retCode) $($r.retMsg)")
        if($r.retCode -eq 0){ $openCount++; $cooldownUntil[$sym]=$nowMs+$CooldownH*3600000 }
        elseif($r.retCode -eq 110126 -or ("$($r.retMsg)" -match "agreement")){ $skip[$sym]=1; Log ("BLOCKLIST $sym (agreement required -> tokenized stock, skip forever)") } }
      catch{ Log ("SHORT EXC $sym "+$_.Exception.Message) }
    }
  }
  if($Once){ Log "Once -> exit after one cycle"; break }
  Start-Sleep -Seconds $PollSec
 }
}catch{ Log ("FATAL "+$_.Exception.Message) }
Log "Track C stopped"