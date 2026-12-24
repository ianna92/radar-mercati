$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
. (Join-Path $Root 'lib\market-math.ps1')

$script:Passed = 0
$script:Failed = 0

function Assert-Eq($Actual, $Expected, [string]$Name) {
  if ($Actual -eq $Expected) {
    $script:Passed++
    Write-Host "  [PASS] $Name ($Actual)" -ForegroundColor Green
  } else {
    $script:Failed++
    Write-Host "  [FAIL] $Name : atteso '$Expected', ottenuto '$Actual'" -ForegroundColor Red
  }
}

function Assert-True([bool]$Cond, [string]$Name) {
  if ($Cond) {
    $script:Passed++
    Write-Host "  [PASS] $Name" -ForegroundColor Green
  } else {
    $script:Failed++
    Write-Host "  [FAIL] $Name" -ForegroundColor Red
  }
}

function New-NyUnix([int]$y, [int]$m, [int]$d, [int]$hh, [int]$mm) {
  $dt = New-Object DateTime($y, $m, $d, $hh, $mm, 0, [DateTimeKind]::Unspecified)
  $utc = [System.TimeZoneInfo]::ConvertTimeToUtc($dt, $script:NyTz)
  return ([DateTimeOffset]::new($utc)).ToUnixTimeSeconds()
}

Write-Host "=== 1. Test Timezone & DST (Inverno, Estate, Marzo/Ottobre DST Mismatch) ===" -ForegroundColor Cyan
$cases = @(
  @{ name = 'Inverno standard (15 gen 2026)'; y = 2026; m = 1; d = 15; expOpen = '15:30'; expBr1 = '09:45'; expBr2 = '15:45'; expTz = 'CET' },
  @{ name = 'DST mismatch marzo (18 mar 2026)'; y = 2026; m = 3; d = 18; expOpen = '14:30'; expBr1 = '08:45'; expBr2 = '14:45'; expTz = 'CET' },
  @{ name = 'Estate standard (15 lug 2026)'; y = 2026; m = 7; d = 15; expOpen = '15:30'; expBr1 = '09:45'; expBr2 = '15:45'; expTz = 'CEST' },
  @{ name = 'DST mismatch ottobre (28 ott 2026)'; y = 2026; m = 10; d = 28; expOpen = '14:30'; expBr1 = '08:45'; expBr2 = '14:45'; expTz = 'CET' }
)

foreach ($c in $cases) {
  $uOpen = New-NyUnix $c.y $c.m $c.d 9 30
  $uBr1 = New-NyUnix $c.y $c.m $c.d 3 45
  $uBr2 = New-NyUnix $c.y $c.m $c.d 9 45
  $itOpen = Convert-UnixToIt $uOpen
  $itBr1 = Convert-UnixToIt $uBr1
  $itBr2 = Convert-UnixToIt $uBr2
  Assert-Eq $itOpen.ToString('HH:mm') $c.expOpen "$($c.name) - Apertura NY 09:30 ET"
  Assert-Eq $itBr1.ToString('HH:mm') $c.expBr1 "$($c.name) - Brinks 03:45 ET"
  Assert-Eq $itBr2.ToString('HH:mm') $c.expBr2 "$($c.name) - Brinks 09:45 ET"
  Assert-Eq (Get-ItTzAbbr $itOpen) $c.expTz "$($c.name) - Etichetta TZ"

  # Costruisci barre sintetiche 5m per giorno precedente + giorno target e verifica Get-KeyLevelsAndBrinks
  $prevDay = (New-Object DateTime($c.y, $c.m, $c.d)).AddDays(-1)
  $barsList = New-Object System.Collections.Generic.List[object]
  $startU = New-NyUnix $prevDay.Year $prevDay.Month $prevDay.Day 9 30
  $endU = New-NyUnix $c.y $c.m $c.d 12 0
  for ($t = $startU; $t -le $endU; $t += 300) {
    $ny = Convert-UnixToNy $t
    $it = Convert-UnixToIt $t
    $nyMin = $ny.Hour * 60 + $ny.Minute
    $px = 25000.0
    if ($ny.ToString('yyyy-MM-dd') -eq ("{0:D4}-{1:D2}-{2:D2}" -f $c.y, $c.m, $c.d) -and $nyMin -eq 570) { $px = 25123.0 }
    if ($ny.ToString('yyyy-MM-dd') -eq ("{0:D4}-{1:D2}-{2:D2}" -f $c.y, $c.m, $c.d) -and $nyMin -eq 585) { $px = 25200.0 }
    $barsList.Add([PSCustomObject]@{
      ut = $t; ny = $ny; it = $it; ny_ymd = $ny.ToString('yyyy-MM-dd'); ny_min = $nyMin; it_min = $it.Hour * 60 + $it.Minute
      o = $px; h = $px + 10; l = $px - 10; c = $px + 5; v = 1000.0
    })
  }
  $lv = Get-KeyLevelsAndBrinks -Bars $barsList -Sym 'NQ=F' -Title 'NQ' -LastPrice 25210 -Adr14 700 -BrinksAdrK 0.07
  $nyOpenRow = $lv.rows | Where-Object { $_.label -eq 'Apertura New York' }
  Assert-Eq $nyOpenRow.val 25123.0 "$($c.name) - Apertura NY rilevata a 09:30 ET"
  $br2 = $lv.brinks | Where-Object { $_.et_label -eq '09:45 ET' }
  Assert-Eq $br2.label "Brinks $($c.expBr2)" "$($c.name) - Label Brinks dinamica ($($c.expBr2))"
}

Write-Host "`n=== 2. Test Brinks 2a gamba normalizzata su ADR(14) ===" -ForegroundColor Cyan
$tBase = New-NyUnix 2026 3 18 7 45
$bAdr = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -le 30; $i++) {
  $t = $tBase + $i * 300
  $ny = Convert-UnixToNy $t
  $it = Convert-UnixToIt $t
  $nyMin = $ny.Hour * 60 + $ny.Minute
  $hVal = 25100.0; $lVal = 25000.0
  # Alle 08:30 ET picco a 25200, alle 09:45 ET (Brinks) tocca 25180 (dist = 20 pt)
  if ($nyMin -eq 510) { $hVal = 25200.0 }
  if ($nyMin -eq 585) { $hVal = 25180.0; $lVal = 25030.0 }
  $bAdr.Add([PSCustomObject]@{
    ut = $t; ny = $ny; it = $it; ny_ymd = $ny.ToString('yyyy-MM-dd'); ny_min = $nyMin; it_min = $it.Hour * 60 + $it.Minute
    o = 25050.0; h = $hVal; l = $lVal; c = 25060.0; v = 500.0
  })
}
# Su NQ ADR14=700, k=0.07 -> soglia = 49 pt -> dist 20 <= 49 -> second_leg = true
$lvNq = Get-KeyLevelsAndBrinks -Bars $bAdr -Sym 'NQ=F' -Title 'NQ' -LastPrice 25070 -Adr14 700 -BrinksAdrK 0.07
$brNq = $lvNq.brinks | Where-Object { $_.et_label -eq '09:45 ET' }
Assert-True $brNq.second_leg "NQ: dist 20 pt <= 7% di ADR(700)=49 pt => second_leg = true"
Assert-Eq $brNq.second_leg_dist_pts 20 "NQ: distanza esposta in punti = 20"

# Su ES ADR14=120, k=0.07 -> soglia = 8.4 pt -> dist 20 > 8.4 -> second_leg = false
$lvEs = Get-KeyLevelsAndBrinks -Bars $bAdr -Sym 'ES=F' -Title 'ES' -LastPrice 25070 -Adr14 120 -BrinksAdrK 0.07
$brEs = $lvEs.brinks | Where-Object { $_.et_label -eq '09:45 ET' }
Assert-True (-not $brEs.second_leg) "ES: dist 20 pt > 7% di ADR(120)=8.4 pt => second_leg = false"

Write-Host "`n=== 3. Test PVSRA 200% (filtro volumi 0/NaN e metadati) ===" -ForegroundColor Cyan
$pvBars = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -lt 20; $i++) {
  $t = $tBase + $i * 300
  $ny = Convert-UnixToNy $t
  $it = Convert-UnixToIt $t
  # Alterna 6 barre con volume 0/NaN per verificare che non abbassino la media creando falsi 200%
  $vol = if ($i -in @(4, 5, 6, 7, 8)) { 0.0 } elseif ($i -eq 9) { [double]::NaN } elseif ($i -eq 15) { 2600.0 } else { 1000.0 }
  $o = 25000.0 + $i * 20; $c = $o + 15.0; $h = $c + 2; $l = $o - 2
  $pvBars.Add([PSCustomObject]@{
    ut = $t; ny = $ny; it = $it; ny_ymd = $ny.ToString('yyyy-MM-dd'); ny_min = $ny.Hour * 60 + $ny.Minute; it_min = $it.Hour * 60 + $it.Minute
    o = $o; h = $h; l = $l; c = $c; v = $vol
  })
}
$vecs = @(Get-PvsraVectors -Bars $pvBars -Timeframe '5m' -FeedSource 'Yahoo Finance (NQ=F/ES=F)')
Assert-Eq $vecs.Count 1 "PVSRA rileva solo la vera candela 2600 (2.6x) ignorando vol=0/NaN"
Assert-True ($vecs[0].volume_ratio -ge 2.5) "volume_ratio >= 2.5 ($($vecs[0].volume_ratio))"
Assert-True ($vecs[0].timestamp_et -like '*ET') "timestamp_et presente ($($vecs[0].timestamp_et))"
Assert-Eq $vecs[0].timeframe '5m' "timeframe = 5m"
Assert-Eq $vecs[0].mitigated_pct 0 "mitigated_pct = 0%"

Write-Host "`n=== 4. Test Gate Schedulazione (NY 10m / Altre sessioni 1h / Festivi nulla) ===" -ForegroundColor Cyan
Assert-True (-not (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 12 25 11 0))) "Natale 25 dic 11:00 ET => skip (festivo)"
Assert-True (-not (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 1 1 10 0))) "Capodanno 1 gen 10:00 ET => skip (festivo)"
Assert-True (-not (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 12 26 11 0))) "Sabato 11:00 ET => skip (weekend)"
Assert-True (-not (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 12 27 17 0))) "Domenica 17:00 ET (22:00 UTC) prima apertura CME => skip"
Assert-True (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 12 27 18 0)) "Domenica 18:00 ET (23:00 UTC) apertura CME => run"
Assert-True (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 7 12 18 0)) "Domenica estate 18:00 ET (22:00 UTC) apertura CME => run"
Assert-True (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 12 23 11 20)) "NY session 11:20 ET => run (10m)"
Assert-True (-not (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 12 24 14 20))) "Mezza giornata 24 dic 14:20 ET => skip (fuori sessione, non ora piena)"
Assert-True (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 12 24 20 0)) "Mezza giornata 24 dic 20:00 ET (Asia 01:00 UTC) => run (futures orario)"
Assert-True (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 12 24 2 0)) "Mezza giornata 24 dic 02:00 ET (Londra 07:00 UTC) => run (futures orario)"
Assert-True (-not (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 3 18 8 30))) "Pre-Market 18 mar 08:30 ET (12:30 UTC) => skip"
Assert-True (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 3 18 9 0)) "Pre-Market 18 mar 09:00 ET (13:00 UTC) => run (ora piena)"
Assert-True (Test-ShouldRunScheduledUpdate (New-NyUnix 2026 3 18 9 40)) "DST mismatch 18 mar 09:40 ET => run (10m NY)"

Write-Host "`n=== 5. Test Universo, Dual-Class QQQ & Simboli ===" -ForegroundColor Cyan
$uItems = Get-Content (Join-Path $Root 'universo.json') -Raw -Encoding UTF8 | ConvertFrom-Json
Assert-Eq (@($uItems | Where-Object { -not $_.g -or -not $_.d }).Count) 0 "Nessun titolo con settore/industria null in universo.json"
Assert-Eq (@($uItems | Where-Object { $_.t -and $_.t -ne $_.g }).Count) 0 "Nessuna contraddizione tra g e t in universo.json"
$pRow = $uItems | Where-Object { $_.s -eq 'P' }
Assert-Eq $pRow.n 'Everpure' "Ticker legittimo 'P' (Everpure) mantenuto"
$brkRow = $uItems | Where-Object { $_.s -eq 'BRK.B' }
Assert-Eq $brkRow.s 'BRK.B' "Simbolo display 'BRK.B' preservato in universo.json"

$ndxMock = @($uItems | Where-Object { $_.i -in @('N', 'SN') } | ForEach-Object { [PSCustomObject]@{ s = $_.s; p = 2.0; c = 2000000000000 } })
$rawMockW = @{ 'GOOGL' = 2.5; 'GOOG' = 2.4; 'AAPL' = 35.0; 'MSFT' = 30.0; 'NVDA' = 10.0; 'AMZN' = 5.0; 'AVGO' = 4.0; 'META' = 3.5; 'TSLA' = 3.0; 'COST' = 2.5; 'NFLX' = 2.1 }
$ctbRes = Get-NasdaqContributions -NdxItems $ndxMock -NdxLevel 28000 -RealWeights $rawMockW
$googlCtb = $ctbRes.up | Where-Object { $_.s -eq 'GOOGL' }
Assert-True ($ctbRes.weight_coverage_pct -ge 99.0) "Copertura pesi QQQ calcolata ($($ctbRes.weight_coverage_pct)%)"
Assert-True ($googlCtb.w -ge 4.8) "GOOG accorpato correttamente su GOOGL (peso $($googlCtb.w)%)"

Write-Host "`n=== 6. Test Calcoli Mercato Fase 3 (Gap, Brinks k=0.035, PVSRA rem_l/h, RVOL, ADR Tick) ===" -ForegroundColor Cyan
$gapArm = Get-GapFill -Prev 187.13 -Open 184.22 -DayHigh 188.36 -DayLow 183.90 -Last 184.30
Assert-Eq $gapArm.fill 100 "Gap ARM su estremo intraday = 100%"
Assert-True $gapArm.closed "Gap ARM closed = true"

$gapSpcx = Get-GapFill -Prev 150.35 -Open 153.99 -DayLow 152.02 -DayHigh 159.00 -Last 158.72
Assert-Eq $gapSpcx.fill 54 "Gap SPCX su minimi intraday = 54% (non 0%)"
Assert-True (-not $gapSpcx.closed) "Gap SPCX closed = false"

# Brinks k=0.035 con ADR14=744.23 -> soglia 26.05 pt
$bKBase = New-NyUnix 2026 3 18 7 45
$bFar = New-Object System.Collections.Generic.List[object]
$bNear = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -le 30; $i++) {
  $t = $bKBase + $i * 300; $ny = Convert-UnixToNy $t; $it = Convert-UnixToIt $t; $m = $ny.Hour * 60 + $ny.Minute
  $hF = 25100.0; $lF = 25000.0; $hN = 25100.0; $lN = 25000.0
  if ($m -eq 510) { $hF = 25200.0; $hN = 25200.0 }
  if ($m -eq 585) { $hF = 25152.5; $lF = 25100.0; $hN = 25198.25; $lN = 25100.0 } # dist far=47.5 pt; near=1.75 pt
  $bFar.Add([PSCustomObject]@{ ut=$t; ny=$ny; it=$it; ny_ymd=$ny.ToString('yyyy-MM-dd'); ny_min=$m; it_min=$it.Hour*60+$it.Minute; o=25120.0; h=$hF; l=$lF; c=25130.0; v=500.0 })
  $bNear.Add([PSCustomObject]@{ ut=$t; ny=$ny; it=$it; ny_ymd=$ny.ToString('yyyy-MM-dd'); ny_min=$m; it_min=$it.Hour*60+$it.Minute; o=25120.0; h=$hN; l=$lN; c=25130.0; v=500.0 })
}
$lvFar = Get-KeyLevelsAndBrinks -Bars $bFar -Sym 'NQ=F' -Title 'NQ' -LastPrice 25070 -Adr14 744.23 -BrinksAdrK 0.035
$lvNear = Get-KeyLevelsAndBrinks -Bars $bNear -Sym 'NQ=F' -Title 'NQ' -LastPrice 25070 -Adr14 744.23 -BrinksAdrK 0.035
Assert-True (-not (($lvFar.brinks | Where-Object { $_.et_label -eq '09:45 ET' }).second_leg)) "Brinks NQ k=0.035: 47.5 pt => second_leg = false"
Assert-True (($lvNear.brinks | Where-Object { $_.et_label -eq '09:45 ET' }).second_leg) "Brinks NQ k=0.035: 1.75 pt => second_leg = true"

# Vettoriali: mitigated_pct = 77 scartata; 46 conservata con rem_l/rem_h
$pvMitBars = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -lt 18; $i++) {
  $t = $bKBase + $i * 300; $ny = Convert-UnixToNy $t; $it = Convert-UnixToIt $t
  # Barra 11: up [25000..25100] vol 3000 -> mitigata al 77% (scende a 25023 -> rem_h=25023) -> esclusa (>= 75)
  # Barra 13: up [25200..25300] vol 3000 -> mitigata al 46% (scende a 25254 -> rem_h=25254) -> inclusa
  $o = 25000.0; $c = 25010.0; $h = 25015.0; $l = 24995.0; $v = 1000.0
  if ($i -eq 11) { $o = 25000.0; $c = 25100.0; $h = 25100.0; $l = 25000.0; $v = 3000.0 }
  elseif ($i -eq 12) { $o = 25080.0; $c = 25040.0; $h = 25090.0; $l = 25023.0; $v = 900.0 }
  elseif ($i -eq 13) { $o = 25200.0; $c = 25300.0; $h = 25300.0; $l = 25200.0; $v = 3000.0 }
  elseif ($i -eq 14) { $o = 25290.0; $c = 25260.0; $h = 25295.0; $l = 25254.0; $v = 900.0 }
  $pvMitBars.Add([PSCustomObject]@{ ut=$t; ny=$ny; it=$it; ny_ymd=$ny.ToString('yyyy-MM-dd'); ny_min=$ny.Hour*60+$ny.Minute; it_min=$it.Hour*60+$it.Minute; o=$o; h=$h; l=$l; c=$c; v=$v })
}
$mitVecs = @(Get-PvsraVectors -Bars $pvMitBars -Timeframe '5m' -FeedSource 'Yahoo Finance (NQ=F/ES=F)')
Assert-Eq $mitVecs.Count 1 "Vettoriale mitigata al 77% scartata, conservata solo 46%"
Assert-Eq $mitVecs[0].mitigated_pct 46 "Vettoriale conservata mitigated_pct = 46%"
Assert-Eq $mitVecs[0].rem_l 25200.0 "rem_l corretto (25200)"
Assert-Eq $mitVecs[0].rem_h 25254.0 "rem_h corretto (25254)"

# RVOL al 26% della seduta NY (09:30 + 101.4 min ≈ 11:11 ET -> usa 11:11 ET su 390 min ≈ 25.9%)
$rvolTs = New-NyUnix 2026 3 18 11 11
$rvolVal = Get-SessionRvol -CurrentVol 260000 -AvgDailyVol 1000000 -UnixSec $rvolTs
Assert-True ($rvolVal -ge 0.95 -and $rvolVal -le 1.05) "RVOL al 26% seduta NY con vol 26% = $rvolVal (~1.0)"
Assert-Eq (Round-ToTick 28123.38 0.25) 28123.5 "Tick rounding 0.25 (28123.38 -> 28123.5)"

Write-Host "`n=== 7. Test Glossario, Classificazione Articoli e Finestra Macro Fase 4 ===" -ForegroundColor Cyan
$prot = Protect-FinancialAcronyms "EIA crude oil inventories +2.4M; MOO Imbalance; ship hit mine"
$rest = Restore-AndApplyGlossaryIt -Translated ($prot.masked -replace 'EIA','VIA') -Tokens $prot.tokens
Assert-True ($rest -notlike '*VIA*' -and $rest -like '*EIA*') "Acronimo EIA protetto (nessun VIA)"
Assert-True ($rest -like '*di barili*') "Scorte petrolifere includono 'di barili'"
Assert-True ($rest -like '*Sbilanciamento MOO*') "MOO Imbalance tradotto in Sbilanciamento MOO"
$glMine = Restore-AndApplyGlossaryIt -Translated "Nave cisterna ha colpito una miniera nello Stretto di Hormuz" -Tokens @{}
Assert-True ($glMine -like '*colpito una mina*' -and $glMine -notlike '*miniera*') "Nave hit mine tradotto 'mina' (non miniera)"
$glAuction = Restore-AndApplyGlossaryIt -Translated "US Treasury alto rendimento all'asta 4,16%" -Tokens @{}
Assert-True ($glAuction -like "*rendimento massimo d'asta*") "High yield at auction tradotto correttamente"

Assert-True (Test-IsNoiseHeadline "US Treasury Auction Schedule for Dec 24") "US Treasury Auction Schedule filtrata come rumore"
Assert-Eq (Get-FjArticleId "https://www.financialjuice.com/News/9907466/MOO-Imbalance.aspx?xy=rss") "fj-9907466" "ID articolo stabile fj-9907466"

$clsEia = Get-ArticleClassification -RawHeadline "EIA Crude Oil Inventories +2.1M" -ItHeadline "EIA scorte greggio"
Assert-Eq $clsEia.categoria "materie" "Notizia EIA classificata in 'materie' (mai crypto/tassi)"
Assert-True ($clsEia.asset_coinvolti -contains 'CL' -and $clsEia.asset_coinvolti -contains 'XLE') "Notizia EIA mappa CL/RB/XLE"
Assert-True (-not $clsEia.include_idx_levels) "Notizia EIA non appiccica livelli NQ/ES"

$grp = @(Group-SimultaneousNews @(
  [ordered]@{ t='16:30'; ts=1798043400; pub_iso='2026-12-23T15:30:00Z'; raw_h='EIA Crude Oil Inventories +2M'; it_h='EIA Greggio +2M'; url='u1' },
  [ordered]@{ t='16:30'; ts=1798043410; pub_iso='2026-12-23T15:30:10Z'; raw_h='EIA Gasoline Inventories -1M'; it_h='EIA Benzina -1M'; url='u2' }
))
Assert-Eq $grp.Count 1 "Flash EIA simultanei raggruppati in 1 articolo"

$nowM = New-NyUnix 2026 3 18 10 0
$mWin = Get-MacroEventWindows -NowUnixSec $nowM -CalList @(
  [ordered]@{ day='mer 18 mar'; time='08:30'; ts_utc=($nowM - 5400); imp='alto'; cc='USD'; title='Past Event'; actual='3.1%'; forecast='3.0%' },
  [ordered]@{ day='mer 18 mar'; time='14:00'; ts_utc=($nowM + 14400); imp='alto'; cc='USD'; title='FOMC Statement'; forecast='4.25%' },
  [ordered]@{ day='ven 20 mar'; time='12:00'; ts_utc=($nowM + 180000); imp='medio'; cc='EUR'; title='Too Far Event'; forecast='' }
)
Assert-Eq $mWin.key_risks.Count 1 "key_risks contiene solo eventi futuri entro 48h"
Assert-Eq $mWin.released_today.Count 1 "released_today contiene eventi di oggi già usciti con actual"
Assert-True $mWin.has_catalyst_soon "In attesa di catalyst attivo per evento alto < 6h"
Assert-Eq (Get-NeutralOrDirectionalBias 0.03 'rialzista' 'ribassista') 'neutro · in equilibrio' "Bias ES +0.03% -> neutro · in equilibrio"

Write-Host "`nRisultato Test Math/DST/PVSRA: $Passed passati, $Failed falliti" -ForegroundColor $(if ($Failed -eq 0) { 'Green' } else { 'Red' })
if ($Failed -gt 0) { exit 1 }
