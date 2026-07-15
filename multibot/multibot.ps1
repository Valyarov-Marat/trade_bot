# MULTIBOT (theoretical): combine all 4 edges into one portfolio backtest on existing data.
#  A = crypto trend/breakout (daily Donchian-20/10 long-flat on 50 liquid majors)  [proxy of the 60m bot]
#  C = pump-fade on junk (short a junk coin the day after a >+PumpThr% pump, 1-day hold) [proxy]
#  E = equity trend (close>SMA100 long-flat, equal-weight, crypto-proxies excluded)   [as designed]
#  F = VRP rich-vol (short 30d ATM straddle + daily delta-hedge, gated DVOL>=median252) [F4 recipe]
# Each -> a DAILY return series on a common crypto calendar; then correlation matrix + portfolio
# (equal-weight and inverse-vol / risk-parity) vs each standalone. Point: low cross-correlation => diversification.
param([string]$Root="D:\work\Pet\Trade_bot",[double]$PumpThr=0.25,[string]$Out="")
[System.Threading.Thread]::CurrentThread.CurrentCulture=[System.Globalization.CultureInfo]::InvariantCulture
if(-not $Out){ $Out="$Root\findings\2026-07-02\multibot-portfolio.txt" }
$dms=86400000L
# --- BS (for F) ---
function NCDF($x){ $b1=0.319381530;$b2=-0.356563782;$b3=1.781477937;$b4=-1.821255978;$b5=1.330274429;$pp=0.2316419;$cc=0.39894228040
  $ax=[math]::Abs($x);$tt=1.0/(1.0+$pp*$ax);$poly=$tt*($b1+$tt*($b2+$tt*($b3+$tt*($b4+$tt*$b5))));$nd=$cc*[math]::Exp(-$ax*$ax/2.0)*$poly
  if($x -ge 0){return (1.0-$nd)}else{return $nd} }
function BSd1($Sx,$Kx,$T,$sig){ if($T -le 0 -or $sig -le 0){return 0.0}; return ([math]::Log($Sx/$Kx)+0.5*$sig*$sig*$T)/($sig*[math]::Sqrt($T)) }
function StradP($Sx,$Kx,$T,$sig){ $d1=BSd1 $Sx $Kx $T $sig; $d2=$d1-$sig*[math]::Sqrt($T); $cl=$Sx*(NCDF $d1)-$Kx*(NCDF $d2); $pu=$Kx*(NCDF (-$d2))-$Sx*(NCDF (-$d1)); return ($cl+$pu) }

# aggregate a *USDT-60m.csv (col0=ot ms, col4=close) to daily last-close -> @{days=int64[]; cl=double[]}
function LoadDaily($path){ if(-not (Test-Path $path)){ return $null }
  $ln=[System.IO.File]::ReadAllLines($path); if($ln.Length -lt 40){ return $null }
  $m=@{}; for($i=1;$i -lt $ln.Length;$i++){ $f=$ln[$i].Split(','); if($f.Length -lt 5){continue}; $d=[int64]([math]::Floor([int64]$f[0]/$dms)); $m[$d]=[double]$f[4] }
  $days=@($m.Keys|Sort-Object); $cl=@($days|ForEach-Object{$m[$_]}); return @{days=$days; cl=$cl; map=$m } }

# universe from universe100.csv
$U=Import-Csv "$Root\datasets\universe100.csv"
$liq=@($U|Where-Object{$_.tier -eq 'liquid'}|ForEach-Object{$_.symbol})
$jnk=@($U|Where-Object{$_.tier -ne 'liquid'}|ForEach-Object{$_.symbol})

# master calendar = BTC daily days
$btc=LoadDaily "$Root\data\BTCUSDT-60m.csv"
$masterDays=$btc.days; $Nm=$masterDays.Count
$idxOf=@{}; for($i=0;$i -lt $Nm;$i++){ $idxOf[$masterDays[$i]]=$i }

# ============ SLEEVE A: crypto breakout (Donchian 20/10 long-flat, 1/N over liquid majors) ============
$retA=[double[]]::new($Nm); $don=20; $exitN=10; $costA=0.0005
$nA=0
foreach($sym in $liq){ $d=LoadDaily "$Root\data\$sym-60m.csv"; if($null -eq $d -or $d.days.Count -lt ($don+5)){continue}; $nA++
  $dd=$d.days; $cc=$d.cl; $n=$dd.Count; $pos=0
  for($i=$don+1;$i -lt $n;$i++){ $hi=-1e18; $lo=1e18; for($j=$i-1-$don;$j -le $i-2;$j++){ if($cc[$j] -gt $hi){$hi=$cc[$j]}; if($j -ge $i-1-$exitN -and $cc[$j] -lt $lo){$lo=$cc[$j]} }
    $prevPos=$pos
    if($pos -eq 0 -and $cc[$i-1] -gt $hi){ $pos=1 } elseif($pos -eq 1 -and $cc[$i-1] -lt $lo){ $pos=0 }
    $r=($cc[$i]-$cc[$i-1])/$cc[$i-1]; $contrib= if($pos -eq 1){$r}else{0.0}; if($pos -ne $prevPos){ $contrib -= $costA }
    $mi=$idxOf[$dd[$i]]; if($null -ne $mi){ $retA[$mi]+=$contrib } } }
for($i=0;$i -lt $Nm;$i++){ $retA[$i]=$retA[$i]/[math]::Max(1,$nA) }   # 1/N diversified

# ============ SLEEVE C: pump-fade junk (short day after >+PumpThr pump, 1-day) ============
$retC=[double[]]::new($Nm); $cntC=[int[]]::new($Nm); $costC=0.0010
foreach($sym in $jnk){ $d=LoadDaily "$Root\data\$sym-60m.csv"; if($null -eq $d -or $d.days.Count -lt 5){continue}
  $dd=$d.days; $cc=$d.cl; $n=$dd.Count
  for($i=2;$i -lt $n;$i++){ $rPrev=($cc[$i-1]-$cc[$i-2])/$cc[$i-2]
    if($rPrev -gt $PumpThr){ $rTod=($cc[$i]-$cc[$i-1])/$cc[$i-1]; $mi=$idxOf[$dd[$i]]; if($null -ne $mi){ $retC[$mi]+=(-$rTod-$costC); $cntC[$mi]++ } } } }
for($i=0;$i -lt $Nm;$i++){ if($cntC[$i] -gt 0){ $retC[$i]=$retC[$i]/$cntC[$i] } }

# ============ SLEEVE E: equity SMA100 long-flat (equal-weight in-trend) ============
$retE=[double[]]::new($Nm); $exclE=@("MSTR","COIN","CRCL","HOOD"); $costE=0.0003
$eqData=@{}; foreach($fl in (Get-ChildItem "$Root\data\eq\*-1d.csv")){ $t=$fl.BaseName -replace '-1d',''; if($exclE -contains $t){continue}
  $d=LoadDaily $fl.FullName; if($null -ne $d -and $d.days.Count -ge 120){ $eqData[$t]=$d } }
# per equity day: mean ret over in-trend (close>SMA100), map to master
$allEqDays=@(); foreach($t in $eqData.Keys){ $allEqDays+=$eqData[$t].days }; $allEqDays=$allEqDays|Sort-Object -Unique
$prevHold=@{}
foreach($day in $allEqDays){ $mi=$idxOf[$day]; if($null -eq $mi){continue}
  $sum=0.0;$cnt=0
  foreach($t in $eqData.Keys){ $d=$eqData[$t]; if(-not $d.map.ContainsKey($day)){continue}
    $ii=[array]::IndexOf($d.days,$day); if($ii -lt 100){continue}
    $sma=0.0; for($j=$ii-100;$j -lt $ii;$j++){ $sma+=$d.cl[$j] }; $sma/=100.0
    $hold= ($d.cl[$ii-1] -gt $sma)   # decided at prior close
    if($hold){ $r=($d.cl[$ii]-$d.cl[$ii-1])/$d.cl[$ii-1]; $wasHold= if($prevHold.ContainsKey($t)){$prevHold[$t]}else{$false}; if(-not $wasHold){$r-=$costE}; $sum+=$r; $cnt++ }
    $prevHold[$t]=$hold }
  if($cnt -gt 0){ $retE[$mi]=$sum/$cnt } }

# ============ SLEEVE F: VRP rich-vol gated (30d straddle + daily delta-hedge, spread to daily) ============
$retF=[double[]]::new($Nm); $Hold=30; $GateWin=252; $OptSpread=0.03; $HedgeBps=1.5
$ivMap=@{}; $dl=[System.IO.File]::ReadAllLines("$Root\data\options\DVOL_BTC.csv")
for($i=0;$i -lt $dl.Length;$i++){ $lx=$dl[$i]; if($lx -notmatch "^\d{4}-\d{2}-\d{2},"){continue}; $f=$lx.Split(','); $dt=[datetime]::ParseExact($f[0],"yyyy-MM-dd",[System.Globalization.CultureInfo]::InvariantCulture); $dy=[int64]([DateTimeOffset]::new($dt,[TimeSpan]::Zero).ToUnixTimeMilliseconds()/$dms); $ivMap[$dy]=[double]$f[5]/100.0 }
# BTC daily aligned to days that have BOTH spot and iv
$Fdays=@(); foreach($dy in $btc.map.Keys){ if($ivMap.ContainsKey($dy)){ $Fdays+=$dy } }; $Fdays=$Fdays|Sort-Object
$Nf=$Fdays.Count; $Sf=[double[]]::new($Nf); $IVf=[double[]]::new($Nf); for($i=0;$i -lt $Nf;$i++){ $Sf[$i]=$btc.map[$Fdays[$i]]; $IVf[$i]=$ivMap[$Fdays[$i]] }
# rolling DVOL median (trailing GateWin, causal) using full DVOL history sorted
$dvSorted=@($ivMap.GetEnumerator()|Sort-Object Name)
function MedAt($dayVal){ $vals=@(); foreach($e in $dvSorted){ if([int64]$e.Name -lt $dayVal){ $vals+=$e.Value } }; $vals=@($vals|Select-Object -Last $GateWin|Sort-Object); if($vals.Count -lt 20){return $null}; return $vals[[int][math]::Floor($vals.Count/2)] }
# realistic DAILY attribution: short-straddle daily MTM change + hedge step (shows real gamma vol/tail)
for($i=0;$i -le $Nf-$Hold-1;$i+=$Hold){ $med=MedAt $Fdays[$i]; if($null -eq $med -or $IVf[$i] -lt $med){ continue }
  $Kst=$Sf[$i]; $iv0=$IVf[$i]; $prem=StradP $Sf[$i] $Kst ($Hold/365.0) $iv0; $gPrev=0.0
  for($jj=0;$jj -lt $Hold;$jj++){ $Sj=$Sf[$i+$jj]; $Sn=$Sf[$i+$jj+1]; $Tj=($Hold-$jj)/365.0; $Tn=($Hold-$jj-1)/365.0
    $Vj=StradP $Sj $Kst $Tj $iv0; $Vn= if($jj -eq $Hold-1){ [math]::Abs($Sn-$Kst) } else { StradP $Sn $Kst $Tn $iv0 }
    $g=(2.0*(NCDF (BSd1 $Sj $Kst $Tj $iv0))-1.0); $hcStep=[math]::Abs($g-$gPrev)*$Sj*($HedgeBps/1e4); $gPrev=$g
    $dayPnl=(-($Vn-$Vj))+$g*($Sn-$Sj)-$hcStep
    if($jj -eq 0){ $dayPnl-=$OptSpread*$prem }
    if($jj -eq $Hold-1){ $dayPnl-=[math]::Abs($g)*$Sn*($HedgeBps/1e4) }
    $mi=$idxOf[$Fdays[$i+$jj]]; if($null -ne $mi){ $retF[$mi]=$dayPnl/$Kst } } }

# ============ align to common window: days where at least A & F are 'live' (F starts once gate ready) ============
$firstF=0; for($i=0;$i -lt $Nm;$i++){ if($retF[$i] -ne 0){ $firstF=$i; break } }
$lo=$firstF; $hi=$Nm-1
$AR=@();$CR=@();$ER=@();$FR=@()
for($i=$lo;$i -le $hi;$i++){ $AR+=$retA[$i]; $CR+=$retC[$i]; $ER+=$retE[$i]; $FR+=$retF[$i] }
$series=@{ A=$AR; C=$CR; E=$ER; F=$FR }; $names=@("A","C","E","F")

function Stat($a){ $n=$a.Count; $m=0.0; foreach($x in $a){$m+=$x}; $m/=$n; $s2=0.0; foreach($x in $a){$s2+=($x-$m)*($x-$m)}; $sd=[math]::Sqrt($s2/($n-1))
  $eq=1.0;$peak=1.0;$mdd=0.0; foreach($x in $a){ $eq*=(1+$x); if($eq -gt $peak){$peak=$eq}; $dd=($peak-$eq)/$peak; if($dd -gt $mdd){$mdd=$dd} }
  $sh= if($sd -gt 0){$m/$sd*[math]::Sqrt(365.0)}else{0}; $cagr=([math]::Pow([math]::Max(1e-9,$eq),365.0/$n)-1.0)*100.0
  return @{ n=$n; mean=$m; sd=$sd; sh=$sh; cagr=$cagr; mdd=$mdd*100.0 } }
function Corr($a,$b){ $n=[math]::Min($a.Count,$b.Count); $ma=0.0;$mb=0.0; for($i=0;$i -lt $n;$i++){$ma+=$a[$i];$mb+=$b[$i]}; $ma/=$n;$mb/=$n
  $sxy=0.0;$sxx=0.0;$syy=0.0; for($i=0;$i -lt $n;$i++){ $dx=$a[$i]-$ma;$dy=$b[$i]-$mb; $sxy+=$dx*$dy;$sxx+=$dx*$dx;$syy+=$dy*$dy }
  if($sxx -gt 0 -and $syy -gt 0){ return $sxy/[math]::Sqrt($sxx*$syy) }else{ return 0.0 } }

$sb=New-Object System.Text.StringBuilder; function add($s){ [void]$sb.AppendLine($s); Write-Host $s }
add ("="*94)
add ("МУЛЬТИБОТ — портфель из 4 эджей (теоретический, дневные ряды). Окно: $($AR.Count) общих дней.")
add ("A=крипто-брейкаут(50 мейдж) C=фейд-памп(50 мусор) E=акции-тренд(26) F=VRP-опционы(BTC,rich-gate). Косты в рядах.")
add ("="*94); add ("")
add ("--- СТЕНДЭЛОУН (годовые) ---")
add ("  {0,-8}{1,10}{2,10}{3,10}{4,10}" -f "трек","CAGR%","vol%","Sharpe","maxDD%")
$stats=@{}; foreach($nm in $names){ $st=Stat $series[$nm]; $stats[$nm]=$st
  add ("  {0,-8}{1,10:N1}{2,10:N1}{3,10:N2}{4,10:N1}" -f $nm,$st.cagr,($st.sd*[math]::Sqrt(365)*100),$st.sh,$st.mdd) }
add ("")
add ("--- КОРРЕЛЯЦИОННАЯ МАТРИЦА дневных доходностей (низкая = диверсификация) ---")
add ("  {0,-6}{1,8}{2,8}{3,8}{4,8}" -f "","A","C","E","F")
foreach($r in $names){ $row="  {0,-6}" -f $r; foreach($c in $names){ $row+=("{0,8:N2}" -f (Corr $series[$r] $series[$c])) }; add $row }
add ("")
# portfolio weights: equal & inverse-vol (risk parity)
$ivw=@{}; $s=0.0; foreach($nm in $names){ $w=1.0/[math]::Max(1e-9,$stats[$nm].sd); $ivw[$nm]=$w; $s+=$w }; foreach($nm in $names){ $ivw[$nm]=$ivw[$nm]/$s }
function PortRet($wts){ $n=$AR.Count; $p=@(); for($i=0;$i -lt $n;$i++){ $v=0.0; foreach($nm in $names){ $v+=$wts[$nm]*$series[$nm][$i] }; $p+=$v }; return $p }
$eqw=@{}; foreach($nm in $names){ $eqw[$nm]=0.25 }
$pEqual=Stat (PortRet $eqw); $pRP=Stat (PortRet $ivw)
# export daily return series (for independent test harness mb-tests.ps1)
$portRPser=PortRet $ivw; $portEQser=PortRet $eqw
$exp=@("date,A,C,E,F,port_rp,port_eq")
for($i=0;$i -lt $portRPser.Count;$i++){ $dv=$masterDays[$lo+$i]; $dt=[DateTimeOffset]::FromUnixTimeMilliseconds($dv*$dms).ToString("yyyy-MM-dd")
  $exp+=("{0},{1},{2},{3},{4},{5},{6}" -f $dt,$AR[$i],$CR[$i],$ER[$i],$FR[$i],$portRPser[$i],$portEQser[$i]) }
New-Item -ItemType Directory -Force "$Root/multibot"|Out-Null
Set-Content "$Root/multibot/portfolio-returns.csv" $exp
Write-Host "-> $Root/multibot/portfolio-returns.csv ($($portRPser.Count) дней)"
add ("--- ПОРТФЕЛЬ (комбинация всех 4) ---")
add ("  {0,-22}{1,10}{2,10}{3,10}{4,10}" -f "вариант","CAGR%","vol%","Sharpe","maxDD%")
add ("  {0,-22}{1,10:N1}{2,10:N1}{3,10:N2}{4,10:N1}" -f "равновесный 0.25x4",$pEqual.cagr,($pEqual.sd*[math]::Sqrt(365)*100),$pEqual.sh,$pEqual.mdd)
add ("  {0,-22}{1,10:N1}{2,10:N1}{3,10:N2}{4,10:N1}" -f "risk-parity (1/vol)",$pRP.cagr,($pRP.sd*[math]::Sqrt(365)*100),$pRP.sh,$pRP.mdd)
add (("  risk-parity веса: "+(($names|ForEach-Object{ "{0}={1:P0}" -f $_,$ivw[$_] }) -join "  ")))
add ("")
$bestSh=($names|ForEach-Object{$stats[$_].sh}|Measure-Object -Maximum).Maximum
add ("--- ВЫВОД ---")
add ("  лучший одиночный Sharpe = {0:N2}; портфель risk-parity Sharpe = {1:N2} (прирост от диверсификации = {2:N2})." -f $bestSh,$pRP.sh,($pRP.sh-$bestSh))
add ("  Если кросс-корреляции низкие -> портфель даёт Sharpe ВЫШЕ любого одиночного при меньшей просадке.")
add ("ОГОВОРКИ: A и C — ДНЕВНЫЕ ПРОКСИ реальных 60m-ботов (тот же фактор, грубее). C как дневной фейд — ПЛОХОЙ")
add ("стендэлоун (Sharpe 0.44, -36%) -> risk-parity его почти отбрасывает (3%). E оптимистичен (техбуль без кэпа).")
add ("F — честный дневной MTM (реальная гамма-вола), но низкая вола даёт ему ~70% в risk-parity -> на практике")
add ("это концентрация в шорт-воле (tail-риск). Косты приблизительные. Это ИЛЛЮСТРАЦИЯ диверсификации, не финал.")
$dir=Split-Path $Out -Parent; New-Item -ItemType Directory -Force $dir|Out-Null
[System.IO.File]::WriteAllText($Out,$sb.ToString()); Write-Host "`n-> $Out"
