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

Write-Host "`nRisultato Test Math/DST/PVSRA: $Passed passati, $Failed falliti" -ForegroundColor $(if ($Failed -eq 0) { 'Green' } else { 'Red' })
if ($Failed -gt 0) { exit 1 }
