# Independent robustness test battery for the MULTIBOT portfolio (reads portfolio-returns.csv).
# Standard quant validation (Bailey & Lopez de Prado + robustness community):
#   1) Probabilistic Sharpe Ratio (PSR)  — is Sharpe>0 given non-normality (skew/kurt)?
#   2) Deflated Sharpe Ratio  (DSR)       — survives MULTIPLE-testing / data-mining correction?
#   3) Block bootstrap                    — resample blocks -> Sharpe distribution + CI + p(SR>0)
#   4) Monte-Carlo max-drawdown           — shuffle order -> is observed DD lucky/typical?
#   5) Random-benchmark                   — beat zero-mean noise of same vol? (p-value)
#   6) Walk-forward / OOS                 — IS vs OOS Sharpe + per-year Sharpe stability
#   7) Cost stress                        — Sharpe under extra daily frictions
param([string]$Csv="D:\work\Pet\Trade_bot\multibot\portfolio-returns.csv",[string]$Col="port_rp",
  [int]$K=4000,[int]$Block=20,[int]$Seed=12345,[string]$Out="D:\work\Pet\Trade_bot\findings\2026-07-02\multibot-tests.txt")
[System.Threading.Thread]::CurrentThread.CurrentCulture=[System.Globalization.CultureInfo]::InvariantCulture
$rng=[System.Random]::new($Seed); $AY=365.0

function NCDF($x){ $b1=0.319381530;$b2=-0.356563782;$b3=1.781477937;$b4=-1.821255978;$b5=1.330274429;$pp=0.2316419;$cc=0.39894228040
  $ax=[math]::Abs($x);$tt=1.0/(1.0+$pp*$ax);$poly=$tt*($b1+$tt*($b2+$tt*($b3+$tt*($b4+$tt*$b5))));$nd=$cc*[math]::Exp(-$ax*$ax/2.0)*$poly
  if($x -ge 0){return (1.0-$nd)}else{return $nd} }
function Probit($p){ $a=@(-3.969683028665376e1,2.209460984245205e2,-2.759285104469687e2,1.383577518672690e2,-3.066479806614716e1,2.506628277459239)
  $b=@(-5.447609879822406e1,1.615858368580409e2,-1.556989798598866e2,6.680131188771972e1,-1.328068155288572e1)
  $c=@(-7.784894002430293e-3,-3.223964580411365e-1,-2.400758277161838,-2.549732539343734,4.374664141464968,2.938163982698783)
  $d=@(7.784695709041462e-3,3.224671290700398e-1,2.445134137142996,3.754408661907416)
  $pl=0.02425; $ph=1-$pl
  if($p -lt $pl){ $q=[math]::Sqrt(-2*[math]::Log($p)); return ((((($c[0]*$q+$c[1])*$q+$c[2])*$q+$c[3])*$q+$c[4])*$q+$c[5])/(((($d[0]*$q+$d[1])*$q+$d[2])*$q+$d[3])*$q+1) }
  elseif($p -le $ph){ $q=$p-0.5;$r=$q*$q; return ((((($a[0]*$r+$a[1])*$r+$a[2])*$r+$a[3])*$r+$a[4])*$r+$a[5])*$q/((((($b[0]*$r+$b[1])*$r+$b[2])*$r+$b[3])*$r+$b[4])*$r+1) }
  else{ $q=[math]::Sqrt(-2*[math]::Log(1-$p)); return -((((($c[0]*$q+$c[1])*$q+$c[2])*$q+$c[3])*$q+$c[4])*$q+$c[5])/(((($d[0]*$q+$d[1])*$q+$d[2])*$q+$d[3])*$q+1) } }
function Gauss{ $u1=1.0-$rng.NextDouble(); $u2=1.0-$rng.NextDouble(); return [math]::Sqrt(-2*[math]::Log($u1))*[math]::Cos(2*[math]::PI*$u2) }
function Moments($a){ $n=$a.Count; $m=0.0; foreach($x in $a){$m+=$x}; $m/=$n
  $s2=0.0; foreach($x in $a){$s2+=($x-$m)*($x-$m)}; $sd=[math]::Sqrt($s2/($n-1))
  $g1=0.0;$g4=0.0; foreach($x in $a){ $z=($x-$m)/$sd; $g1+=$z*$z*$z; $g4+=$z*$z*$z*$z }; $g1/=$n; $g4/=$n
  return @{n=$n;mean=$m;sd=$sd;skew=$g1;kurt=$g4} }
function SharpeAnn($a){ $mm=Moments $a; if($mm.sd -le 0){return 0}; return $mm.mean/$mm.sd*[math]::Sqrt($AY) }
function MaxDD($a){ $eq=1.0;$peak=1.0;$mdd=0.0; foreach($x in $a){ $eq*=(1+$x); if($eq -gt $peak){$peak=$eq}; $dd=($peak-$eq)/$peak; if($dd -gt $mdd){$mdd=$dd} }; return $mdd*100.0 }
function Pctile($sorted,$q){ return $sorted[[int][math]::Floor($q*($sorted.Count-1))] }

# --- load ---
$rows=Import-Csv $Csv; $R=@(); foreach($rw in $rows){ $R+=[double]$rw.$Col }
$n=$R.Count; $mm=Moments $R
$SRd=$mm.mean/$mm.sd; $SRann=$SRd*[math]::Sqrt($AY); $ddObs=MaxDD $R
$denom=[math]::Sqrt(1 - $mm.skew*$SRd + (($mm.kurt-1)/4.0)*$SRd*$SRd)
$PSR=NCDF( ($SRd*[math]::Sqrt($n-1))/$denom )

# DSR: trials we actually ran across the research (annualized Sharpes) -> variance of estimates
$trials=@(1.99,0.44,2.18,2.21,2.24,2.08,1.46,1.44,1.22,0.94,1.22,1.53,1.66,2.43,1.00,1.18,1.93,1.37,3.22)
$trPP=@($trials|ForEach-Object{ $_/[math]::Sqrt($AY) })   # per-period
$Ntr=$trPP.Count; $mt=0.0; foreach($x in $trPP){$mt+=$x}; $mt/=$Ntr; $vt=0.0; foreach($x in $trPP){$vt+=($x-$mt)*($x-$mt)}; $vt/=($Ntr-1)
$emc=0.5772156649
$SRstar=[math]::Sqrt($vt)*((1-$emc)*(Probit(1-1.0/$Ntr))+$emc*(Probit(1-1.0/($Ntr*[math]::E))))
$DSR=NCDF( (($SRd-$SRstar)*[math]::Sqrt($n-1))/$denom )

# block bootstrap
$bsr=@(); for($sim=0;$sim -lt $K;$sim++){ $samp=New-Object System.Collections.Generic.List[double]
  while($samp.Count -lt $n){ $st=$rng.Next(0,$n-$Block); for($j=0;$j -lt $Block;$j++){ $samp.Add($R[$st+$j]) } }
  $arr=@($samp.GetRange(0,$n)); $bsr+=(SharpeAnn $arr) }
$bsr=@($bsr|Sort-Object); $bPos=(@($bsr|Where-Object{$_ -gt 0}).Count)/$K*100.0

# monte-carlo max-drawdown (shuffle order)
$mcdd=@(); $idx=0..($n-1)
for($sim=0;$sim -lt $K;$sim++){ $perm=@($R); for($i=$n-1;$i -gt 0;$i--){ $j=$rng.Next(0,$i+1); $tmp=$perm[$i];$perm[$i]=$perm[$j];$perm[$j]=$tmp }; $mcdd+=(MaxDD $perm) }
$mcdd=@($mcdd|Sort-Object); $ddRank=(@($mcdd|Where-Object{$_ -le $ddObs}).Count)/$K*100.0

# random-benchmark (zero-mean noise, same vol)
$rb=@(); for($sim=0;$sim -lt $K;$sim++){ $s=New-Object System.Collections.Generic.List[double]; for($i=0;$i -lt $n;$i++){ $s.Add((Gauss)*$mm.sd) }; $rb+=(SharpeAnn @($s)) }
$rb=@($rb|Sort-Object); $pRand=(@($rb|Where-Object{$_ -ge $SRann}).Count)/$K

# walk-forward / OOS
$cut=[int]($n*0.7); $isR=@($R[0..($cut-1)]); $oosR=@($R[$cut..($n-1)])
$srIS=SharpeAnn $isR; $srOOS=SharpeAnn $oosR
$yr=@(); for($s=0;$s -lt $n;$s+=[int]$AY){ $e=[math]::Min($n-1,$s+[int]$AY-1); if($e-$s -lt 30){break}; $yr+=(SharpeAnn @($R[$s..$e])) }

$sb=New-Object System.Text.StringBuilder; function add($x){ [void]$sb.AppendLine($x); Write-Host $x }
add ("="*88)
add ("НЕЗАВИСИМЫЕ ТЕСТЫ МУЛЬТИБОТА (portfolio-returns.csv :: $Col). N=$n дней, K=$K симуляций.")
add ("="*88)
add ("")
add ("БАЗА: Sharpe(год)={0:N2}  доход/день={1:P3}  vol/день={2:P2}  skew={3:N2}  kurt={4:N2}  maxDD={5:N1}%" -f $SRann,$mm.mean,$mm.sd,$mm.skew,$mm.kurt,$ddObs)
add ("")
add ("1) PSR (Probabilistic Sharpe vs 0, поправка на не-нормальность):  {0:P2}   [>=95% = Sharpe значим]" -f $PSR)
add ("2) DSR (Deflated Sharpe, поправка на $Ntr испытаний, E[max]SR*={0:N2}год):  {1:P2}   [>=95% = НЕ дата-майнинг]" -f ($SRstar*[math]::Sqrt($AY)),$DSR)
add ("")
add ("3) BLOCK-BOOTSTRAP (блок $Block дн, $K ресэмплов) Sharpe(год):")
add ("     5%={0:N2}  медиана={1:N2}  95%={2:N2}   доля Sharpe>0 = {3:N1}%   [нижняя граница CI>0 = робастно]" -f (Pctile $bsr 0.05),(Pctile $bsr 0.50),(Pctile $bsr 0.95),$bPos)
add ("")
add ("4) MC-ПРОСАДКА (перемешка порядка, $K): наблюдаемая maxDD={0:N1}% — перцентиль {1:N0}% распределения" -f $ddObs,$ddRank)
add ("     распределение maxDD: 50%={0:N1}%  95%={1:N1}%  99%={2:N1}%   [набл. ниже 95% = не аномально везучая]" -f (Pctile $mcdd 0.50),(Pctile $mcdd 0.95),(Pctile $mcdd 0.99))
add ("")
add ("5) RANDOM-BENCHMARK (шум mean=0, та же vol, $K): p-value = {0:N4}   [<0.05 = бьёт случайность]" -f $pRand)
add ("     потолок случайного Sharpe: 95%={0:N2}  99%={1:N2}  vs наш {2:N2}" -f (Pctile $rb 0.95),(Pctile $rb 0.99),$SRann)
add ("")
add ("6) WALK-FORWARD / OOS (сплит 70/30): IS Sharpe={0:N2}  OOS Sharpe={1:N2}   [оба>0 = устойчиво]" -f $srIS,$srOOS)
add (("     по годам Sharpe: "+(($yr|ForEach-Object{ "{0:N2}" -f $_ }) -join "  ")))
add ("")
add ("7) СТРЕСС КОСТАМИ (доп. дневная фрикция сверх заложенной):")
foreach($h in @(1,2,5)){ $rr=@($R|ForEach-Object{ $_-$h/1e4 }); add ("     +{0} bps/день -> Sharpe(год)={1:N2}" -f $h,(SharpeAnn $rr)) }
add ("")
$pass=0; $tot=6
if($PSR -ge 0.95){$pass++}; if($DSR -ge 0.95){$pass++}; if((Pctile $bsr 0.05) -gt 0){$pass++}; if($ddRank -lt 95){$pass++}; if($pRand -lt 0.05){$pass++}; if($srIS -gt 0 -and $srOOS -gt 0){$pass++}
add ("ИТОГ: пройдено $pass/$tot ключевых тестов (PSR, DSR, bootstrap-CI, MC-DD, random-bench, OOS).")
add ("ОГОВОРКА: тесты валидируют РЯД ДОХОДНОСТЕЙ портфеля; они НЕ лечат смещения самих прокси (A/C — дневные,")
add ("E оптимистичен, F 70% веса). DSR-N=$Ntr — оценка числа испытаний; реальное множественное тестирование больше.")
$dir=Split-Path $Out -Parent; New-Item -ItemType Directory -Force $dir|Out-Null
[System.IO.File]::WriteAllText($Out,$sb.ToString()); Write-Host "`n-> $Out"
