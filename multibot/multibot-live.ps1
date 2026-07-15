# MULTIBOT LIVE ALLOCATOR — ties tracks A+E+F into ONE coordinated portfolio (winner of mb-combos:
# Sharpe 3.41, maxDD 4.7%, 5/5 pro tests; C excluded from RP as ballast). Reads sleeve daily vols from
# portfolio-returns.csv -> inverse-vol (risk parity) weights, CAPS the short-vol sleeve F, checks
# per-sleeve feasibility vs exchange minimums, cascades infeasible capital, emits launch params.
# v2 (после ревизии): вола F по активным дням; расход E не превышает аллокацию; учёт занятой маржи;
# кэп $/имя для E (ликвидность тонких токен-перпов); гистерезис порога F (нет REAL<->DRY осцилляции);
# проверка свежести CSV; генерация ГОТОВОГО конфига A-real (track-A/A-breakout-real.json) для C++ tbot.
param(
  [double]$Equity=0,          # 0 = fetch REAL account equity + used margin (local keys in config/secrets.env)
  [double]$FCap=0.40,         # max portfolio weight of short-vol sleeve F (tail control)
  [double]$Reserve=0.10,      # cash buffer kept unallocated (fees/slippage/uPnL swings)
  [switch]$IncludeAReal,      # put A on real too (default: A stays demo; its capital goes to E/F)
  [double]$EMaxPerName=100.0, # кэп $/имя для E — токен-перпы тонкие, крупный клип двигает цену
  [double]$FHyst=0.05,        # гистерезис порога F: вкл при alloc>=Unit*(1+h), выкл при alloc<Unit*(1-h)
  [int]$VolMaxAgeDays=30,     # предупреждать, если portfolio-returns.csv старше N дней
  [string]$Root="D:\work\Pet\Trade_bot"
)
[System.Threading.Thread]::CurrentThread.CurrentCulture=[System.Globalization.CultureInfo]::InvariantCulture
$ErrorActionPreference="Stop"
# sleeve economics (exchange minimums + margin, from research/preflight)
$FUnit=300.0      # capital per 0.01 BTC straddle: IM ~$130-160 + hedge margin ~$35 + worst-trade buffer ~$100
$EMinName=5.75    # tokenized perp min notional $5 + step/buffer
$EMaxNames=12     # designed basket size
$AMinReal=150.0   # min for meaningful ATR-risk sizing on real

# --- sleeve daily vols from the exported return series (A/E/F cols; C excluded by design) ---
$csvPath="$Root\multibot\portfolio-returns.csv"
if(-not (Test-Path $csvPath)){ throw "нет $csvPath — сгенерируй: powershell -File multibot\multibot.ps1" }
$rows=Import-Csv $csvPath
$listA=New-Object System.Collections.Generic.List[double]
$listE=New-Object System.Collections.Generic.List[double]
$listF=New-Object System.Collections.Generic.List[double]
$lastDate=[datetime]::MinValue
foreach($rw in $rows){ $listA.Add([double]$rw.A); $listE.Add([double]$rw.E); $listF.Add([double]$rw.F)
  $dt=[datetime]::ParseExact($rw.date,"yyyy-MM-dd",[System.Globalization.CultureInfo]::InvariantCulture); if($dt -gt $lastDate){ $lastDate=$dt } }
$volAgeDays=((Get-Date)-$lastDate).TotalDays
$staleWarn= if($volAgeDays -gt $VolMaxAgeDays){ "ВОЛАТИЛЬНОСТИ УСТАРЕЛИ: CSV кончается $($lastDate.ToString('yyyy-MM-dd')) ($([math]::Round($volAgeDays))д назад) — перегенерируй multibot.ps1" } else { $null }
function SdOf($arr){ $n=$arr.Count; if($n -lt 2){ throw "SdOf: слишком мало точек ($n) — portfolio-returns.csv битый?" }
  $m=0.0; foreach($x in $arr){$m+=$x}; $m/=$n; $s2=0.0; foreach($x in $arr){$s2+=($x-$m)*($x-$m)}; return [math]::Sqrt($s2/($n-1)) }
# F: вола ТОЛЬКО по активным дням (51% дней = 0, гейт закрыт/нет цикла) — иначе sd занижен x1.42
$fActive=New-Object System.Collections.Generic.List[double]; foreach($x in $listF){ if($x -ne 0){ $fActive.Add($x) } }
$vol=@{A=(SdOf $listA);E=(SdOf $listE);F=(SdOf $fActive)}

# --- equity + USED MARGIN: fetch real if not given ---
$usedIM=0.0
if($Equity -le 0){
  $sec="$Root\config\secrets.env"
  if(Test-Path $sec){ foreach($line in (Get-Content $sec)){ if($line -notmatch "^\s*TBOT_[A-Z0-9_]+="){continue}; $tln=$line.Trim(); $ix=$tln.IndexOf('='); if($ix -gt 0){ $nm=$tln.Substring(0,$ix).Trim(); $vl=$tln.Substring($ix+1).Trim(); if($vl){ Set-Item "env:$nm" $vl } } } }
  $key=$env:TBOT_BYBIT_API_KEY; $skey=$env:TBOT_BYBIT_API_SECRET
  if(-not $key){ throw "нет real-ключей и не задан -Equity" }
  $apiBase="https://api.bybit.com"; $recv="20000"
  $srv=(Invoke-WebRequest -UseBasicParsing "$apiBase/v5/market/time" -TimeoutSec 20).Content|ConvertFrom-Json
  $off=[int64]([double]$srv.result.timeNano/1e6)-[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  $ts=([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()+$off).ToString(); $q="accountType=UNIFIED"
  $hm=New-Object System.Security.Cryptography.HMACSHA256; $hm.Key=[Text.Encoding]::UTF8.GetBytes($skey)
  $sig=(($hm.ComputeHash([Text.Encoding]::UTF8.GetBytes($ts+$key+$recv+$q)))|ForEach-Object{$_.ToString("x2")}) -join ""
  $hd=@{"X-BAPI-API-KEY"=$key;"X-BAPI-TIMESTAMP"=$ts;"X-BAPI-RECV-WINDOW"=$recv;"X-BAPI-SIGN"=$sig}
  $wb=(Invoke-WebRequest -UseBasicParsing "$apiBase/v5/account/wallet-balance?$q" -Headers $hd -TimeoutSec 20).Content|ConvertFrom-Json
  if($wb.retCode -ne 0){ throw "wallet-balance: $($wb.retMsg)" }
  $acct0=$wb.result.list[0]
  $Equity=[double]$acct0.totalEquity
  if($acct0.totalInitialMargin){ $usedIM=[double]$acct0.totalInitialMargin }   # маржа уже открытых позиций/ордеров
}
$usable=[math]::Max(0.0,($Equity-$usedIM))*(1.0-$Reserve)

# --- inverse-vol weights over REAL sleeves, F capped ---
$inc= if($IncludeAReal){ @("A","E","F") } else { @("E","F") }
$wts=@{}; $sInv=0.0; foreach($s in $inc){ $wts[$s]=1.0/[math]::Max(1e-9,$vol[$s]); $sInv+=$wts[$s] }
foreach($s in $inc){ $wts[$s]=$wts[$s]/$sInv }
if($wts.ContainsKey("F") -and $wts["F"] -gt $FCap){
  $excess=$wts["F"]-$FCap; $wts["F"]=$FCap
  $restSum=0.0; foreach($s in $inc){ if($s -ne "F"){ $restSum+=$wts[$s] } }
  foreach($s in $inc){ if($s -ne "F"){ $wts[$s]+=$excess*$wts[$s]/$restSum } } }

# --- allocations + feasibility cascade ---
$alloc=@{}; foreach($s in $inc){ $alloc[$s]=$usable*$wts[$s] }
$notes=@(); if($staleWarn){ $notes+=$staleWarn }
# F: включение с ГИСТЕРЕЗИСОМ (без осцилляции REAL<->DRY у границы $FUnit при дрожащем equity)
$prevFReal=$false
try{ $prevA=Get-Content "$Root\multibot\alloc.json" -Raw -ErrorAction Stop | ConvertFrom-Json
     $prevFReal=("$($prevA.sleeves.F.mode)" -eq "REAL") }catch{}
$fContracts=0.0; $fMode="DRY (shadow)"
if($alloc.ContainsKey("F")){
  $needF= if($prevFReal){ $FUnit*(1.0-$FHyst) } else { $FUnit*(1.0+$FHyst) }
  if($alloc["F"] -ge $needF){
    $fMode="REAL"; $units=[math]::Max(1,[math]::Floor($alloc["F"]/$FUnit)); $fContracts=$units*0.01
    $leftF=$alloc["F"]-$units*$FUnit
    if($leftF -ge 25){ $notes+=("F: остаток `$"+[math]::Round($leftF,0)+" сверх целых юнитов остаётся буфером маржи F") }
  }
  else{
    $notes+=("F: аллокация `$"+[math]::Round($alloc["F"],0)+" < порога `$"+[math]::Round($needF,0)+" (юнит `$$FUnit"+$(if($prevFReal){", гистерезис выкл"}else{", гистерезис вкл"})+") -> F остаётся DRY, капитал уходит в "+((($inc|Where-Object{$_ -ne 'F'}) -join "+")))
    $spill=$alloc["F"]; $alloc["F"]=0.0
    $restSum=0.0; foreach($s in $inc){ if($s -ne "F"){ $restSum+=$wts[$s] } }
    foreach($s in $inc){ if($s -ne "F"){ $alloc[$s]+=$spill*$wts[$s]/$restSum } } } }
# A (only if real requested): генерируем ГОТОВЫЙ конфиг для C++ tbot (demo=false -> возьмёт TBOT_BYBIT_API_KEY)
$aMode="DEMO (сервер, капитала не требует)"; $aCfgPath=""
if($IncludeAReal){
  if($alloc["A"] -lt $AMinReal){ $notes+=("A: аллокация `$"+[math]::Round($alloc["A"],0)+" < `$$AMinReal -> A остаётся на ДЕМО, капитал уходит в E"); $alloc["E"]+=$alloc["A"]; $alloc["A"]=0.0 }
  else{
    $aMode="REAL (risk 0.5%/сделку от `$"+[math]::Round($alloc["A"],0)+")"
    $srcCfg="$Root\track-A\A-breakout-all.json"
    if(Test-Path $srcCfg){
      $cfgA=Get-Content $srcCfg -Raw | ConvertFrom-Json
      $cfgA.profile="A-breakout-real"
      $cfgA.exchange.demo=$false; $cfgA.exchange.testnet=$false
      $cfgA.exchange.rest_base="https://api.bybit.com"
      $cfgA.exchange.ws_private="wss://stream.bybit.com/v5/private"
      $cfgA.risk.account_equity=[math]::Round($alloc["A"],2)
      $cfgA.risk.risk_per_trade_pct=0.5
      $cfgA.logging.dir="track-A/logs/breakout-real"
      $aCfgPath="$Root\track-A\A-breakout-real.json"
      $cfgA | ConvertTo-Json -Depth 10 | Set-Content $aCfgPath
      $notes+=("A: сгенерирован РЕАЛ-конфиг track-A/A-breakout-real.json (equity `$"+[math]::Round($alloc["A"],2)+", risk 0.5%; demo=false -> C++ возьмёт TBOT_BYBIT_API_KEY)")
    } else { $notes+=("A: не найден $srcCfg — конфиг не сгенерирован") }
  } }
# E: names + per-name notional. Раннер тратит max(perName, minNot)+0.25 -> подбираем names так, чтобы
# фактический расход НЕ превышал аллокацию; perName дополнительно капится EMaxPerName (ликвидность).
$eNames=[math]::Min($EMaxNames,[math]::Floor($alloc["E"]/$EMinName))
$ePer=0
while($eNames -ge 1){
  $ePer=[math]::Floor($alloc["E"]/$eNames-0.25)
  if($ePer -ge 5){ break }
  $eNames--
}
if($eNames -lt 1){ $ePer=0; $notes+=("E: аллокации `$"+[math]::Round($alloc["E"],2)+" не хватает даже на 1 имя (`$$EMinName)") }
elseif($ePer -gt $EMaxPerName){
  $eIdle=$alloc["E"]-$eNames*($EMaxPerName+0.25); $ePer=[math]::Floor($EMaxPerName)
  $notes+=("E: `$/имя закапен ликвидностью до `$$ePer (кэп EMaxPerName); `$"+[math]::Round($eIdle,0)+" остаётся буфером рукава E") }

# --- report ---
Write-Host ("="*84)
Write-Host ("MULTIBOT LIVE v2 — аллокация A+E+F. Капитал: `${0:N2}  занято маржой: `${1:N2}  резерв {2:P0} -> в работе `${3:N2}" -f $Equity,$usedIM,$Reserve,$usable)
Write-Host ("Волы из CSV по {0} (возраст {1}д). Веса (RP 1/vol, кэп F={2:P0}): " -f $lastDate.ToString('yyyy-MM-dd'),[math]::Round($volAgeDays),$FCap) -NoNewline
Write-Host (($inc|ForEach-Object{ "{0}={1:P0}" -f $_,$wts[$_] }) -join "  ")
Write-Host ("-"*84)
Write-Host (" A: {0}" -f $aMode)
Write-Host (" E: `${0:N0} -> имён {1} x `${2}/имя  (мин `$$EMinName, макс $EMaxNames имён, кэп `$$EMaxPerName/имя)" -f $alloc["E"],$eNames,$ePer)
Write-Host (" F: `${0:N0} -> {1}  контрактов {2:N2} BTC" -f $alloc["F"],$fMode,$fContracts)
foreach($nt in $notes){ Write-Host ("  ! "+$nt) -ForegroundColor Yellow }
Write-Host ("-"*84)
Write-Host "КОМАНДЫ ЗАПУСКА (сервер ~/tbot):"
if($eNames -ge 1){ Write-Host ("  E: setsid bash server/run-trackE-eq.sh -Real -NotionalPerName $ePer -MaxNames $eNames -PollSec 21600") }
$fCmd= if($fMode -eq "REAL"){ "setsid bash server/run-trackF.sh -Real -Contracts $fContracts -PollSec 21600" } else { "setsid bash server/run-trackF.sh -PollSec 21600" }
Write-Host ("  F: $fCmd" + $(if($fMode -ne "REAL"){"   (dry-shadow, ждёт капитала)"}else{""}))
if($aCfgPath){ Write-Host ("  A: scp track-A/A-breakout-real.json на сервер; затем setsid bash server/run-tbot.sh track-A/A-breakout-real.json") } else { Write-Host ("  A: "+$aMode) }
Write-Host ("-"*84)
# лестница капитала — ДИНАМИЧЕСКАЯ от фактических параметров (было захардкожено под кэп 40%)
$minEF=[math]::Ceiling($FUnit*(1.0+$FHyst)/0.60/(1.0-$Reserve))
$minFull=[math]::Ceiling($FUnit*(1.0+$FHyst)/$FCap/(1.0-$Reserve))
$minEFull=[math]::Ceiling(($EMaxNames*$EMinName)/(1.0-$Reserve))
Write-Host ("ЛЕСТНИЦА КАПИТАЛА (Reserve {0:P0}, кэп F {1:P0}, гистерезис {2:P0}):" -f $Reserve,$FCap,$FHyst)
Write-Host ("  ~`$15: только E (2 имени)   | ~`$${minEFull}: E полная корзина ($EMaxNames имён)")
Write-Host ("  ~`$${minEF}: E+F 1 стрэддл (при кэпе F 60%)   | ~`$${minFull}: ПОЛНЫЙ A+E+F при текущем кэпе <- рекомендуемый минимум")
# --- persist ---
$json=@{ ts=(Get-Date).ToString("u"); equity=[math]::Round($Equity,2); usedIM=[math]::Round($usedIM,2); usable=[math]::Round($usable,2); fcap=$FCap
  volCsvDate=$lastDate.ToString("yyyy-MM-dd")
  weights=$wts; alloc=@{}; sleeves=@{
    A=@{ mode=$aMode; cfg=$aCfgPath }
    E=@{ names=$eNames; perName=$ePer; cmd=("-Real -NotionalPerName $ePer -MaxNames $eNames -PollSec 21600") }
    F=@{ mode=$fMode; contracts=$fContracts; cmd=$fCmd } } }
foreach($s in $inc){ $json.alloc[$s]=[math]::Round($alloc[$s],2) }
$json|ConvertTo-Json -Depth 6|Set-Content "$Root\multibot\alloc.json"
Write-Host "`n-> $Root\multibot\alloc.json"
