# Run the pro robustness battery on EVERY subset of {A,C,E,F} (15 combos): singles, pairs, triples, quad.
# Each combo = risk-parity (1/vol) weighting of its sleeves. Reports Sharpe/maxDD/skew/kurt, PSR, DSR,
# block-bootstrap 5%/95% Sharpe CI, MC-drawdown percentile, OOS(70/30), and #tests passed. Ranks the bundles.
param([string]$Csv="D:\work\Pet\Trade_bot\multibot\portfolio-returns.csv",[int]$K=1200,[int]$Block=20,[int]$Seed=12345,
  [string]$Out="D:\work\Pet\Trade_bot\findings\2026-07-02\multibot-combos.txt")
[System.Threading.Thread]::CurrentThread.CurrentCulture=[System.Globalization.CultureInfo]::InvariantCulture
$rng=[System.Random]::new($Seed); $AY=365.0
function NCDF($x){ $b1=0.319381530;$b2=-0.356563782;$b3=1.781477937;$b4=-1.821255978;$b5=1.330274429;$pp=0.2316419;$cc=0.39894228040
  $ax=[math]::Abs($x);$tt=1.0/(1.0+$pp*$ax);$poly=$tt*($b1+$tt*($b2+$tt*($b3+$tt*($b4+$tt*$b5))));$nd=$cc*[math]::Exp(-$ax*$ax/2.0)*$poly
  if($x -ge 0){return (1.0-$nd)}else{return $nd} }
function Probit($p){ $a=@(-3.969683028665376e1,2.209460984245205e2,-2.759285104469687e2,1.383577518672690e2,-3.066479806614716e1,2.506628277459239)
  $b=@(-5.447609879822406e1,1.615858368580409e2,-1.556989798598866e2,6.680131188771972e1,-1.328068155288572e1)
  $c=@(-7.784894002430293e-3,-3.223964580411365e-1,-2.400758277161838,-2.549732539343734,4.374664141464968,2.938163982698783)
  $d=@(7.784695709041462e-3,3.224671290700398e-1,2.445134137142996,3.754408661907416); $pl=0.02425;$ph=1-$pl
  if($p -lt $pl){ $q=[math]::Sqrt(-2*[math]::Log($p)); return ((((($c[0]*$q+$c[1])*$q+$c[2])*$q+$c[3])*$q+$c[4])*$q+$c[5])/(((($d[0]*$q+$d[1])*$q+$d[2])*$q+$d[3])*$q+1) }
  elseif($p -le $ph){ $q=$p-0.5;$r=$q*$q; return ((((($a[0]*$r+$a[1])*$r+$a[2])*$r+$a[3])*$r+$a[4])*$r+$a[5])*$q/((((($b[0]*$r+$b[1])*$r+$b[2])*$r+$b[3])*$r+$b[4])*$r+1) }
  else{ $q=[math]::Sqrt(-2*[math]::Log(1-$p)); return -((((($c[0]*$q+$c[1])*$q+$c[2])*$q+$c[3])*$q+$c[4])*$q+$c[5])/(((($d[0]*$q+$d[1])*$q+$d[2])*$q+$d[3])*$q+1) } }
function Mom($a){ $nn=$a.Count; $m=0.0; foreach($x in $a){$m+=$x}; $m/=$nn; $s2=0.0; foreach($x in $a){$s2+=($x-$m)*($x-$m)}; $sd=[math]::Sqrt($s2/($nn-1))
  $g1=0.0;$g4=0.0; if($sd -gt 0){ foreach($x in $a){ $z=($x-$m)/$sd; $g1+=$z*$z*$z; $g4+=$z*$z*$z*$z } }; $g1/=$nn;$g4/=$nn; return @{mean=$m;sd=$sd;skew=$g1;kurt=$g4} }
function ShAnn($a){ $mm=Mom $a; if($mm.sd -le 0){return 0}; return $mm.mean/$mm.sd*[math]::Sqrt($AY) }
function MDD($a){ $eq=1.0;$pk=1.0;$md=0.0; foreach($x in $a){ $eq*=(1+$x); if($eq -gt $pk){$pk=$eq}; $dd=($pk-$eq)/$pk; if($dd -gt $md){$md=$dd} }; return $md*100.0 }
function Pct($s,$q){ return $s[[int][math]::Floor($q*($s.Count-1))] }

# DSR deflated benchmark from the trials we ran (annualized -> per-period)
$trials=@(1.99,0.44,2.18,2.21,2.24,2.08,1.46,1.44,1.22,0.94,1.22,1.53,1.66,2.43,1.00,1.18,1.93,1.37,3.22)
$trPP=@($trials|ForEach-Object{$_/[math]::Sqrt($AY)}); $Ntr=$trPP.Count
$mt=0.0; foreach($x in $trPP){$mt+=$x}; $mt/=$Ntr; $vt=0.0; foreach($x in $trPP){$vt+=($x-$mt)*($x-$mt)}; $vt/=($Ntr-1); $emc=0.5772156649
$SRstar=[math]::Sqrt($vt)*((1-$emc)*(Probit(1-1.0/$Ntr))+$emc*(Probit(1-1.0/($Ntr*[math]::E))))

# load sleeve columns
$rows=Import-Csv $Csv; $names=@("A","C","E","F"); $data=@{}; foreach($nm in $names){ $data[$nm]=@() }
foreach($rw in $rows){ foreach($nm in $names){ $data[$nm]+=[double]$rw.$nm } }
$n=$data["A"].Count; foreach($nm in $names){ $data[$nm]=[double[]]$data[$nm] }
$sd=@{}; foreach($nm in $names){ $sd[$nm]=(Mom $data[$nm]).sd }

function Combine($cols){ $ws=@{}; $sInv=0.0; foreach($c in $cols){ $w=1.0/[math]::Max(1e-9,$sd[$c]); $ws[$c]=$w; $sInv+=$w }
  foreach($c in $cols){ $ws[$c]=$ws[$c]/$sInv }
  $out=[double[]]::new($n); for($i=0;$i -lt $n;$i++){ $v=0.0; foreach($c in $cols){ $v+=$ws[$c]*$data[$c][$i] }; $out[$i]=$v }
  return @{ ret=$out; w=$ws } }

function TestCombo($R){ $mm=Mom $R; $SRd= if($mm.sd -gt 0){$mm.mean/$mm.sd}else{0}; $SRann=$SRd*[math]::Sqrt($AY)
  $den=[math]::Sqrt([math]::Max(1e-9,1-$mm.skew*$SRd+(($mm.kurt-1)/4.0)*$SRd*$SRd))
  $psr=NCDF( ($SRd*[math]::Sqrt($n-1))/$den ); $dsr=NCDF( (($SRd-$SRstar)*[math]::Sqrt($n-1))/$den )
  $bs=@(); for($sim=0;$sim -lt $K;$sim++){ $sm=New-Object System.Collections.Generic.List[double]
    while($sm.Count -lt $n){ $st=$rng.Next(0,$n-$Block); for($j=0;$j -lt $Block;$j++){ $sm.Add($R[$st+$j]) } }
    $bs+=(ShAnn @($sm.GetRange(0,$n))) }
  $bs=@($bs|Sort-Object); $bpos=(@($bs|Where-Object{$_ -gt 0}).Count)/$K*100.0
  $ddObs=MDD $R; $mc=@(); for($sim=0;$sim -lt $K;$sim++){ $p=@($R); for($i=$n-1;$i -gt 0;$i--){ $j=$rng.Next(0,$i+1); $tmp=$p[$i];$p[$i]=$p[$j];$p[$j]=$tmp }; $mc+=(MDD $p) }
  $mc=@($mc|Sort-Object); $ddPct=(@($mc|Where-Object{$_ -le $ddObs}).Count)/$K*100.0
  $cut=[int]($n*0.7); $srIS=ShAnn @($R[0..($cut-1)]); $srOOS=ShAnn @($R[$cut..($n-1)])
  $b5=Pct $bs 0.05
  $pass=0; if($psr -ge 0.95){$pass++}; if($dsr -ge 0.95){$pass++}; if($b5 -gt 0){$pass++}; if($ddPct -lt 95){$pass++}; if($srIS -gt 0 -and $srOOS -gt 0){$pass++}
  return @{ SR=$SRann; dd=$ddObs; skew=$mm.skew; kurt=$mm.kurt; psr=$psr; dsr=$dsr; b5=$b5; b95=(Pct $bs 0.95); bpos=$bpos; ddPct=$ddPct; is=$srIS; oos=$srOOS; pass=$pass } }

# enumerate all 15 subsets
$res=@()
for($mask=1;$mask -le 15;$mask++){ $cols=@(); for($bi=0;$bi -lt 4;$bi++){ if($mask -band (1 -shl $bi)){ $cols+=$names[$bi] } }
  $cm=Combine $cols; $t=TestCombo $cm.ret
  $wstr=($cols|ForEach-Object{ "{0}{1:N0}" -f $_,($cm.w[$_]*100) }) -join "/"
  $res+=[pscustomobject]@{ combo=($cols -join "+"); k=$cols.Count; w=$wstr; SR=$t.SR; dd=$t.dd; skew=$t.skew; kurt=$t.kurt; psr=$t.psr; dsr=$t.dsr; b5=$t.b5; b95=$t.b95; is=$t.is; oos=$t.oos; pass=$t.pass } }

$sb=New-Object System.Text.StringBuilder; function add($x){ [void]$sb.AppendLine($x); Write-Host $x }
add ("="*112)
add ("МУЛЬТИБОТ — ПРО-ТЕСТЫ ПО ВСЕМ 15 СВЯЗКАМ {A,C,E,F}. risk-parity внутри связки. N=$n дн, K=$K. Ранг по boot5% (консерв. Sharpe).")
add ("A=крипто-брейкаут C=фейд-памп E=акции-тренд F=VRP-опционы.  pass = из 5: PSR>=95, DSR>=95, boot5%>0, MC-DD<95pct, OOS(IS&OOS)>0")
add ("="*112)
add ("  {0,-9}{1,-14}{2,7}{3,7}{4,7}{5,7}{6,8}{7,8}{8,8}{9,8}{10,6}" -f "связка","веса%","Sharpe","maxDD","skew","kurt","PSR","DSR","boot5%","OOS","pass")
foreach($r in ($res|Sort-Object b5 -Descending)){
  add ("  {0,-9}{1,-14}{2,7:N2}{3,7:N1}{4,7:N2}{5,7:N1}{6,8:P0}{7,8:P0}{8,8:N2}{9,8:N2}{10,4}/5" -f $r.combo,$r.w,$r.SR,$r.dd,$r.skew,$r.kurt,$r.psr,$r.dsr,$r.b5,([math]::Min($r.is,$r.oos)),$r.pass) }
add ("")
$allpass=@($res|Where-Object{$_.pass -eq 5}|Sort-Object b5 -Descending)
$bestRobust=$allpass|Select-Object -First 1
$bestSharpe=($res|Sort-Object SR -Descending|Select-Object -First 1)
$bestDiv=@($res|Where-Object{$_.pass -eq 5 -and $_.k -ge 3}|Sort-Object b5 -Descending|Select-Object -First 1)
add ("--- ЛУЧШИЕ ---")
if($bestRobust){ add ("  РОБАСТНОСТЬ (5/5, макс boot5%): {0}  [веса {1}]  Sharpe {2:N2}, boot5% {3:N2}, maxDD {4:N1}%, DSR {5:P0}" -f $bestRobust.combo,$bestRobust.w,$bestRobust.SR,$bestRobust.b5,$bestRobust.dd,$bestRobust.dsr) }
add ("  МАКС Sharpe (без учёта прочего): {0}  Sharpe {1:N2}, maxDD {2:N1}%, pass {3}/5" -f $bestSharpe.combo,$bestSharpe.SR,$bestSharpe.dd,$bestSharpe.pass)
if($bestDiv){ add ("  ЛУЧШАЯ ДИВЕРСИФИЦИРОВАННАЯ (>=3 трека, 5/5): {0}  Sharpe {1:N2}, boot5% {2:N2}, maxDD {3:N1}%" -f $bestDiv.combo,$bestDiv.SR,$bestDiv.b5,$bestDiv.dd) }
add ("")
add ("ЧТЕНИЕ: risk-parity грузит низковолатильный F -> связки с F имеют высокий Sharpe, но концентрация в шорт-воле")
add ("(хвост: смотри skew/kurt). boot5% = нижняя 5% граница Sharpe при ресэмпле (консерв. оценка эджа). Ищем высокий")
add ("boot5% + приемлемый хвост + участие >=3 треков (истинная диверсификация, а не один эдж).")
add ("ОГОВОРКА: тесты на РЯДАХ; смещения прокси (A/C дневные, E оптимистичен, F 70%) не лечатся. C одиночный проваливается.")
$dir=Split-Path $Out -Parent; New-Item -ItemType Directory -Force $dir|Out-Null
[System.IO.File]::WriteAllText($Out,$sb.ToString()); Write-Host "`n-> $Out"
