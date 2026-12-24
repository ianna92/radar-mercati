# Pure financial, timezone (America/New_York -> Europe/Rome), PVSRA, Brinks ADR14, and Nasdaq-100 contribution math.
# Cross-platform compatible: Windows PowerShell 5.1 (.NET Framework) and PowerShell 7+ (Linux/GitHub Actions).

function Get-RadarTimeZone([string[]]$CandidateIds) {
  foreach ($id in $CandidateIds) {
    try { return [System.TimeZoneInfo]::FindSystemTimeZoneById($id) } catch {}
  }
  throw "Nessuna timezone trovata tra: $($CandidateIds -join ', ')"
}

$script:NyTz = Get-RadarTimeZone @('America/New_York', 'Eastern Standard Time')
$script:ItTz = Get-RadarTimeZone @('Europe/Rome', 'W. Europe Standard Time')
$script:ItCulture = [System.Globalization.CultureInfo]::GetCultureInfo('it-IT')

function Convert-UnixToNy([long]$UnixSec) {
  $utc = [DateTimeOffset]::FromUnixTimeSeconds($UnixSec).UtcDateTime
  return [System.TimeZoneInfo]::ConvertTimeFromUtc($utc, $script:NyTz)
}

function Convert-UnixToIt([long]$UnixSec) {
  $utc = [DateTimeOffset]::FromUnixTimeSeconds($UnixSec).UtcDateTime
  return [System.TimeZoneInfo]::ConvertTimeFromUtc($utc, $script:ItTz)
}

function Get-ItTzAbbr([datetime]$ItDt) {
  if ($script:ItTz.IsDaylightSavingTime($ItDt)) { return 'CEST' }
  return 'CET'
}

function Get-NyEasterUtc([int]$Year) {
  $a = $Year % 19
  $b = [Math]::Floor($Year / 100)
  $c = $Year % 100
  $d = [Math]::Floor($b / 4)
  $e = $b % 4
  $f = [Math]::Floor(($b + 8) / 25)
  $g = [Math]::Floor(($b - $f + 1) / 3)
  $h = (19 * $a + $b - $d - $g + 15) % 30
  $i = [Math]::Floor($c / 4)
  $k = $c % 4
  $l = (32 + 2 * $e + 2 * $i - $h - $k) % 7
  $m = [Math]::Floor(($a + 11 * $h + 22 * $l) / 451)
  $month = [int][Math]::Floor(($h + $l - 7 * $m + 114) / 31)
  $day = [int]((($h + $l - 7 * $m + 114) % 31) + 1)
  return (New-Object DateTime($Year, $month, $day, 0, 0, 0, [DateTimeKind]::Utc))
}

function Get-NthDow([int]$Year, [int]$Month, [int]$Dow, [int]$N) {
  if ($N -gt 0) {
    $d = New-Object DateTime($Year, $Month, 1, 0, 0, 0, [DateTimeKind]::Utc)
    $offset = ($Dow - [int]$d.DayOfWeek + 7) % 7
    return $d.AddDays($offset + ($N - 1) * 7)
  }
  $lastDay = [DateTime]::DaysInMonth($Year, $Month)
  $d = New-Object DateTime($Year, $Month, $lastDay, 0, 0, 0, [DateTimeKind]::Utc)
  $offset = ([int]$d.DayOfWeek - $Dow + 7) % 7
  return $d.AddDays(-$offset)
}

function Get-NyseHolidays([int]$Year) {
  $set = New-Object 'System.Collections.Generic.HashSet[string]'
  foreach ($pair in @(@(1, 1), @(6, 19), @(7, 4), @(12, 25))) {
    $d = New-Object DateTime($Year, $pair[0], $pair[1], 0, 0, 0, [DateTimeKind]::Utc)
    if ($d.DayOfWeek -eq [DayOfWeek]::Saturday) { $d = $d.AddDays(-1) }
    elseif ($d.DayOfWeek -eq [DayOfWeek]::Sunday) { $d = $d.AddDays(1) }
    [void]$set.Add($d.ToString('yyyy-MM-dd'))
  }
  [void]$set.Add((Get-NthDow $Year 1 1 3).ToString('yyyy-MM-dd'))   # MLK
  [void]$set.Add((Get-NthDow $Year 2 1 3).ToString('yyyy-MM-dd'))   # Presidents' Day
  [void]$set.Add((Get-NyEasterUtc $Year).AddDays(-2).ToString('yyyy-MM-dd')) # Good Friday
  [void]$set.Add((Get-NthDow $Year 5 1 -1).ToString('yyyy-MM-dd'))  # Memorial Day
  [void]$set.Add((Get-NthDow $Year 9 1 1).ToString('yyyy-MM-dd'))   # Labor Day
  [void]$set.Add((Get-NthDow $Year 11 4 4).ToString('yyyy-MM-dd'))  # Thanksgiving
  return $set
}

function Test-NyseHalfDay([datetime]$NyDate) {
  $ymd = $NyDate.ToString('yyyy-MM-dd')
  $y = $NyDate.Year
  $tgNext = (Get-NthDow $y 11 4 4).AddDays(1).ToString('yyyy-MM-dd')
  $j3 = New-Object DateTime($y, 7, 3, 0, 0, 0, [DateTimeKind]::Utc)
  $d24 = New-Object DateTime($y, 12, 24, 0, 0, 0, [DateTimeKind]::Utc)
  if ($ymd -eq $tgNext) { return $true }
  if ($ymd -eq $j3.ToString('yyyy-MM-dd') -and $j3.DayOfWeek -notin @([DayOfWeek]::Saturday, [DayOfWeek]::Sunday)) { return $true }
  if ($ymd -eq $d24.ToString('yyyy-MM-dd') -and $d24.DayOfWeek -notin @([DayOfWeek]::Saturday, [DayOfWeek]::Sunday)) { return $true }
  return $false
}

function Get-NyseSessionInfo([long]$UnixSec) {
  $ny = Convert-UnixToNy $UnixSec
  $it = Convert-UnixToIt $UnixSec
  $holidays = Get-NyseHolidays $ny.Year
  $ymd = $ny.ToString('yyyy-MM-dd')
  $min = $ny.Hour * 60 + $ny.Minute
  $isTradingDay = ($ny.DayOfWeek -notin @([DayOfWeek]::Saturday, [DayOfWeek]::Sunday)) -and (-not $holidays.Contains($ymd))
  $closeMin = if (Test-NyseHalfDay $ny) { 780 } else { 960 } # 13:00 ET or 16:00 ET

  $session = 'Mercati chiusi'
  if ($isTradingDay) {
    if ($min -ge 570 -and $min -lt $closeMin) { $session = 'NY Cash' }
    elseif ($min -ge 240 -and $min -lt 570) { $session = 'Pre-Market NY' }
    elseif ($min -ge $closeMin -and $min -lt 1200) { $session = 'After-Hours' }
  }
  if ($session -eq 'Mercati chiusi') {
    if ($min -ge 1200 -or $min -lt 120) { $session = 'Asia' }
    elseif ($min -ge 120 -and $min -lt 300) { $session = 'Londra' }
  }

  return [PSCustomObject][ordered]@{
    ny_dt          = $ny
    it_dt          = $it
    ny_ymd         = $ymd
    ny_min         = $min
    it_tz_abbr     = Get-ItTzAbbr $it
    is_trading_day = $isTradingDay
    cash_close_min = $closeMin
    session        = $session
  }
}

function Build-NormalizedBars($CompressedEntry) {
  $t0 = [long]$CompressedEntry.t0
  $bars = New-Object System.Collections.Generic.List[object]
  foreach ($r in $CompressedEntry.b) {
    $ut = $t0 + ([long]$r[0]) * 60L
    $ny = Convert-UnixToNy $ut
    $it = Convert-UnixToIt $ut
    $bars.Add([PSCustomObject]@{
      ut      = $ut
      ny      = $ny
      it      = $it
      ny_ymd  = $ny.ToString('yyyy-MM-dd')
      ny_min  = $ny.Hour * 60 + $ny.Minute
      it_min  = $it.Hour * 60 + $it.Minute
      o       = [double]$r[1]
      h       = [double]$r[2]
      l       = [double]$r[3]
      c       = [double]$r[4]
      v       = [double]$r[5]
    })
  }
  return $bars
}

function Round-ToTick([double]$Val, [double]$Tick = 0.25) {
  if ($Tick -le 0) { return [Math]::Round($Val, 2) }
  return [Math]::Round(([Math]::Round($Val / $Tick) * $Tick), 4)
}

function Get-GapFill {
  param(
    [double]$Prev,
    [double]$Open,
    [double]$DayLow,
    [double]$DayHigh,
    [double]$Last = 0
  )
  if ($Prev -le 0 -or $Open -le 0) {
    return [PSCustomObject]@{ fill = 0; closed = $false }
  }
  $denom = $Open - $Prev
  if ([Math]::Abs($denom) -le 0.0001) {
    return [PSCustomObject]@{ fill = 0; closed = $false }
  }
  $rawFill = 0.0
  if ($denom -gt 0) {
    $lowRef = if ($DayLow -gt 0) { $DayLow } elseif ($Last -gt 0) { $Last } else { $Open }
    $rawFill = (($Open - $lowRef) / $denom) * 100.0
  } else {
    $highRef = if ($DayHigh -gt 0) { $DayHigh } elseif ($Last -gt 0) { $Last } else { $Open }
    $rawFill = (($highRef - $Open) / ($Prev - $Open)) * 100.0
  }
  $clamped = [Math]::Max(0.0, [Math]::Min(100.0, $rawFill))
  $fillInt = [int][Math]::Round($clamped)
  return [PSCustomObject]@{
    fill   = $fillInt
    closed = ($clamped -ge 99.95 -or $fillInt -ge 100)
  }
}

function Get-SessionRvol {
  param(
    [double]$CurrentVol,
    [double]$AvgDailyVol,
    [long]$UnixSec
  )
  if ($CurrentVol -le 0 -or $AvgDailyVol -le 0) { return 0.0 }
  $info = Get-NyseSessionInfo $UnixSec
  $frac = 1.0
  if ($info.is_trading_day -and $info.ny_min -ge 570 -and $info.ny_min -lt $info.cash_close_min) {
    $sessionSpan = [Math]::Max(60.0, [double]($info.cash_close_min - 570))
    $elapsed = [double]($info.ny_min - 570)
    $frac = [Math]::Max(0.08, [Math]::Min(1.0, $elapsed / $sessionSpan))
  }
  return [Math]::Round($CurrentVol / ($AvgDailyVol * $frac), 2)
}

function Test-ValidPvsraBar($b) {
  if ($null -eq $b) { return $false }
  if ([double]::IsNaN($b.v) -or $b.v -le 0) { return $false }
  if ([double]::IsNaN($b.o) -or [double]::IsNaN($b.h) -or [double]::IsNaN($b.l) -or [double]::IsNaN($b.c)) { return $false }
  if ($b.c -le 0 -or (($b.h - $b.l) / $b.c) -ge 0.08) { return $false }
  return $true
}

function Get-PvsraVectors {
  param(
    [Parameter(Mandatory)]$Bars,
    [string]$Timeframe = '5m',
    [string]$FeedSource = 'Yahoo Finance (NQ=F/ES=F)',
    [int]$MaxItems = 10
  )
  $res = New-Object System.Collections.Generic.List[object]
  if (-not $Bars -or $Bars.Count -lt 12) { return $res }

  for ($k = 10; $k -lt $Bars.Count - 1; $k++) {
    $cur = $Bars[$k]
    if (-not (Test-ValidPvsraBar $cur)) { continue }

    # Media mobile sui 10 periodi validi precedenti (scarta candele a volume 0/NaN)
    $validVols = New-Object System.Collections.Generic.List[double]
    for ($j = $k - 1; $j -ge 0 -and $validVols.Count -lt 10; $j--) {
      if (Test-ValidPvsraBar $Bars[$j]) { $validVols.Add($Bars[$j].v) }
    }
    if ($validVols.Count -lt 5) { continue }
    $vAvg = ($validVols | Measure-Object -Average).Average
    if ($vAvg -le 0) { continue }

    $ratio = $cur.v / $vAvg
    if ($ratio -lt 2.0) { continue }

    $bl = [Math]::Min($cur.o, $cur.c)
    $bh = [Math]::Max($cur.o, $cur.c)
    $span = $bh - $bl
    if ($span -le 0) { continue }

    $isUp = $cur.c -ge $cur.o
    # Calcola mitigazione massima e zona residua non ancora ritoccata (rem_l / rem_h)
    $mitigatedPct = 0.0
    $remL = $bl
    $remH = $bh
    for ($m = $k + 1; $m -lt $Bars.Count; $m++) {
      $nb = $Bars[$m]
      if ($nb.l -le $bh -and $nb.h -ge $bl) {
        if ($isUp) {
          # Candela rialzista: prezzo ritraccia dall'alto verso bl -> parte residua resta [bl, min_low]
          if ($nb.l -lt $remH) { $remH = [Math]::Max($bl, $nb.l) }
          $pen = ($bh - $remH) / $span
        } else {
          # Candela ribassista: prezzo rimbalza dal basso verso bh -> parte residua resta [max_high, bh]
          if ($nb.h -gt $remL) { $remL = [Math]::Min($bh, $nb.h) }
          $pen = ($remL - $bl) / $span
        }
        $pct = [Math]::Max(0.0, [Math]::Min(100.0, $pen * 100.0))
        if ($pct -gt $mitigatedPct) { $mitigatedPct = $pct }
        if ($mitigatedPct -ge 99.9) { $mitigatedPct = 100.0; break }
      }
    }

    if ($mitigatedPct -lt 75.0) {
      $wd = $script:ItCulture.DateTimeFormat.GetAbbreviatedDayName($cur.it.DayOfWeek)
      $tzAbbr = Get-ItTzAbbr $cur.it
      $res.Add([PSCustomObject][ordered]@{
        dir            = if ($isUp) { 'up' } else { 'dn' }
        l              = [Math]::Round($bl, 2)
        h              = [Math]::Round($bh, 2)
        rem_l          = [Math]::Round($remL, 2)
        rem_h          = [Math]::Round($remH, 2)
        when           = "$wd $($cur.it.ToString('HH:mm'))"
        ts_utc         = $cur.ut
        timestamp_et   = $cur.ny.ToString('yyyy-MM-dd HH:mm') + ' ET'
        timestamp_it   = $cur.it.ToString('yyyy-MM-dd HH:mm') + " $tzAbbr"
        timeframe      = $Timeframe
        volume_ratio   = [Math]::Round($ratio, 2)
        mitigated_pct  = [int][Math]::Round($mitigatedPct)
        feed_source    = $FeedSource
      })
    }
  }

  $out = New-Object System.Collections.Generic.List[object]
  for ($k = $res.Count - 1; $k -ge 0 -and $out.Count -lt $MaxItems; $k--) {
    $out.Add($res[$k])
  }
  return $out
}

function Get-KeyLevelsAndBrinks {
  param(
    [Parameter(Mandatory)]$Bars,
    [Parameter(Mandatory)][string]$Sym,
    [Parameter(Mandatory)][string]$Title,
    [double]$LastPrice = 0,
    [double]$Adr14 = 0,
    [double]$BrinksAdrK = 0.035,
    [double]$TickSize = 0.25
  )
  if (-not $Bars -or $Bars.Count -eq 0) { return $null }
  if ($LastPrice -le 0) { $LastPrice = $Bars[-1].c }

  $lastNy = $Bars[-1].ny
  $lastNyYmd = $lastNy.ToString('yyyy-MM-dd')
  $lastNyMin = $Bars[-1].ny_min

  # Date NY distinte con candele Cash (09:30 - 16:00 ET)
  $cashDates = @($Bars | Where-Object { $_.ny_min -ge 570 -and $_.ny_min -lt 960 } | ForEach-Object { $_.ny_ymd } | Select-Object -Unique | Sort-Object)
  $allDates = @($Bars | ForEach-Object { $_.ny_ymd } | Select-Object -Unique | Sort-Object)

  # Determina la seduta corrente e precedente in ora di New York (sorgente canonica)
  if ($lastNyMin -ge 1080) {
    # Globex serale >= 18:00 ET: appartiene all'overnight della prossima seduta
    $prevNyYmd = $lastNyYmd
    $nextDt = $lastNy.Date.AddDays(1)
    while ($nextDt.DayOfWeek -in @([DayOfWeek]::Saturday, [DayOfWeek]::Sunday)) { $nextDt = $nextDt.AddDays(1) }
    $curNyYmd = $nextDt.ToString('yyyy-MM-dd')
  } else {
    $curNyYmd = $lastNyYmd
    $prevCand = @($cashDates | Where-Object { $_ -lt $curNyYmd })
    $prevNyYmd = if ($prevCand.Count -gt 0) { $prevCand[-1] } elseif ($allDates.Count -ge 2) { $allDates[-2] } else { $curNyYmd }
  }

  # Finestre canoniche in America/New_York
  # Overnight: 18:00 ET del giorno precedente -> 09:29 ET di oggi
  $overnightBars = @($Bars | Where-Object {
    ($_.ny_ymd -eq $prevNyYmd -and $_.ny_min -ge 1080) -or
    ($_.ny_ymd -eq $curNyYmd -and $_.ny_min -lt 570)
  })
  # Asia: 20:00 ET (prev day) -> 23:59 ET (prev day)  [= 02:00-06:00 CET/CEST standard; 01:00-05:00 CET in DST mismatch]
  $asiaBars = @($Bars | Where-Object {
    $_.ny_ymd -eq $prevNyYmd -and $_.ny_min -ge 1200
  })
  # Londra: 02:00 ET -> 04:59 ET (cur day) [= 08:00-11:00 CET/CEST standard; 07:00-10:00 CET in DST mismatch]
  $londonBars = @($Bars | Where-Object {
    $_.ny_ymd -eq $curNyYmd -and $_.ny_min -ge 120 -and $_.ny_min -lt 300
  })
  # Cash NY ieri: 09:30 ET -> 16:00 ET (13:00 ET su mezze giornate)
  $prevCloseMin = if (Test-NyseHalfDay ([DateTime]::ParseExact($prevNyYmd, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture))) { 780 } else { 960 }
  $yestNyBars = @($Bars | Where-Object {
    $_.ny_ymd -eq $prevNyYmd -and $_.ny_min -ge 570 -and $_.ny_min -lt $prevCloseMin
  })
  # Cash NY oggi: 09:30 ET -> 16:00 ET
  $curCloseMin = if (Test-NyseHalfDay ([DateTime]::ParseExact($curNyYmd, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture))) { 780 } else { 960 }
  $todayNyCashBars = @($Bars | Where-Object {
    $_.ny_ymd -eq $curNyYmd -and $_.ny_min -ge 570 -and $_.ny_min -lt $curCloseMin
  })

  # Fallback se overnight mancante su indici cash o inizio giornata
  $curAllSessionBars = @($overnightBars + $todayNyCashBars)

  $rows = New-Object System.Collections.Generic.List[object]
  function Add-LvExt([string]$labelH, [string]$labelL, [string]$tag, $sub) {
    if ($sub -and $sub.Count -gt 0) {
      $mx = ($sub | Measure-Object -Property h -Maximum).Maximum
      $mn = ($sub | Measure-Object -Property l -Minimum).Minimum
      if ($labelH) { $rows.Add([PSCustomObject][ordered]@{ label = $labelH; val = [Math]::Round($mx, 2); kind = 'static'; tag = $tag }) }
      if ($labelL) { $rows.Add([PSCustomObject][ordered]@{ label = $labelL; val = [Math]::Round($mn, 2); kind = 'static'; tag = $tag }) }
    }
  }

  Add-LvExt 'Massimo della notte' 'Minimo della notte' 'overnight' $overnightBars
  Add-LvExt 'Massimo Asia' 'Minimo Asia' 'asia' $asiaBars
  Add-LvExt 'Massimo Londra' 'Minimo Londra' 'londra' $londonBars
  Add-LvExt 'Massimo di ieri' 'Minimo di ieri' 'ieri' $yestNyBars
  if ($yestNyBars.Count -gt 0) {
    $rows.Add([PSCustomObject][ordered]@{ label = 'Chiusura di ieri'; val = [Math]::Round($yestNyBars[-1].c, 2); kind = 'static'; tag = 'ieri_c' })
  }
  Add-LvExt 'Massimo di oggi (NY)' 'Minimo di oggi (NY)' 'ny' $todayNyCashBars
  if ($todayNyCashBars.Count -gt 0) {
    $rows.Add([PSCustomObject][ordered]@{ label = 'Apertura New York'; val = [Math]::Round($todayNyCashBars[0].o, 2); kind = 'static'; tag = 'ny_open'; ts_utc = $todayNyCashBars[0].ut })
  }
  $rows.Add([PSCustomObject][ordered]@{ qui = $true; val = [Math]::Round($LastPrice, 2); kind = 'delayed' })
  $sortedRows = @($rows | Sort-Object -Property val -Descending)

  # ADR 14 giorni (bande esaurimento intraday primarie day_low+ADR14 / day_high-ADR14 arrotondate al tick)
  $adrObj = $null
  if ($Adr14 -gt 0 -and $curAllSessionBars.Count -gt 0) {
    $todayH = ($curAllSessionBars | Measure-Object -Property h -Maximum).Maximum
    $todayL = ($curAllSessionBars | Measure-Object -Property l -Minimum).Minimum
    $todayRange = [Math]::Round($todayH - $todayL, 2)
    $intraUpper = Round-ToTick ($todayL + $Adr14) $TickSize
    $intraLower = Round-ToTick ($todayH - $Adr14) $TickSize
    $pcUpper = if ($yestNyBars.Count -gt 0) { Round-ToTick ($yestNyBars[-1].c + $Adr14) $TickSize } else { $null }
    $pcLower = if ($yestNyBars.Count -gt 0) { Round-ToTick ($yestNyBars[-1].c - $Adr14) $TickSize } else { $null }
    $adrObj = [PSCustomObject][ordered]@{
      adr14             = Round-ToTick $Adr14 $TickSize
      today             = $todayRange
      pct               = [int][Math]::Round(($todayRange / $Adr14) * 100.0)
      intraday_upper    = $intraUpper
      intraday_lower    = $intraLower
      upper             = $intraUpper
      lower             = $intraLower
      prev_close_upper  = $pcUpper
      prev_close_lower  = $pcLower
    }
  }

  # Brinks canonici in ET: 03:45 ET (225) e 09:45 ET (585)
  $brinksList = New-Object System.Collections.Generic.List[object]
  foreach ($bm in @(@{ et_min = 225; et_str = '03:45 ET' }, @{ et_min = 585; et_str = '09:45 ET' })) {
    $bi = -1
    for ($k = 0; $k -lt $Bars.Count; $k++) {
      if ($Bars[$k].ny_ymd -eq $curNyYmd -and $Bars[$k].ny_min -eq $bm.et_min) { $bi = $k; break }
    }
    if ($bi -ge 0) {
      $bc = $Bars[$bi]
      $rng = [Math]::Max(0.01, $bc.h - $bc.l)
      $body = [Math]::Abs($bc.c - $bc.o)
      $uw = $bc.h - [Math]::Max($bc.o, $bc.c)
      $lw = [Math]::Min($bc.o, $bc.c) - $bc.l
      $pat = if ($body / $rng -lt 0.18) { 'doji' } elseif ($uw -gt $body * 2 -and $lw -lt $body) { 'inverted hammer' } elseif ($lw -gt $body * 2 -and $uw -lt $body) { 'hammer' } else { 'candela' }
      $status = 'ancora dentro'; $dir = 'flat'
      for ($k = $bi + 1; $k -lt $Bars.Count; $k++) {
        if ($Bars[$k].h -gt $bc.h) { $status = "rotto sopra alle $($Bars[$k].it.ToString('HH:mm')) $(Get-ItTzAbbr $Bars[$k].it)"; $dir = 'up'; break }
        if ($Bars[$k].l -lt $bc.l) { $status = "rotto sotto alle $($Bars[$k].it.ToString('HH:mm')) $(Get-ItTzAbbr $Bars[$k].it)"; $dir = 'dn'; break }
      }

      # "Possibile 2ª gamba" normalizzata su k * ADR(14) rispetto alle 2 ore precedenti
      $prev2hCut = $bc.ut - 7200L
      $prev2hBars = @($Bars | Where-Object { $_.ut -ge $prev2hCut -and $_.ut -lt $bc.ut })
      $secondLeg = $false; $distPts = $null; $adrPctDist = $null
      if ($prev2hBars.Count -gt 0 -and $Adr14 -gt 0) {
        $p2hH = ($prev2hBars | Measure-Object -Property h -Maximum).Maximum
        $p2hL = ($prev2hBars | Measure-Object -Property l -Minimum).Minimum
        $dH = [Math]::Abs($bc.h - $p2hH)
        $dL = [Math]::Abs($bc.l - $p2hL)
        $minDist = [Math]::Min($dH, $dL)
        $distPts = [Math]::Round($minDist, 2)
        $adrPctDist = [Math]::Round(($minDist / $Adr14) * 100.0, 2)
        $secondLeg = ($minDist -le ($BrinksAdrK * $Adr14))
      }

      $itAbbr = Get-ItTzAbbr $bc.it
      $brinksList.Add([PSCustomObject][ordered]@{
        label               = "Brinks $($bc.it.ToString('HH:mm'))"
        et_label            = $bm.et_str
        tz_it               = $itAbbr
        ts_utc              = $bc.ut
        l                   = [Math]::Round($bc.l, 2)
        h                   = [Math]::Round($bc.h, 2)
        pattern             = $pat
        status              = $status
        dir                 = $dir
        second_leg          = $secondLeg
        second_leg_dist_pts = $distPts
        second_leg_adr_pct  = $adrPctDist
        k                   = $BrinksAdrK
      })
    }
  }

  $vett = Get-PvsraVectors -Bars $Bars -Timeframe '5m' -FeedSource 'Yahoo Finance (NQ=F/ES=F)' -MaxItems 8

  return [PSCustomObject][ordered]@{
    sym        = $Sym
    title      = $Title
    last       = [Math]::Round($LastPrice, 2)
    ny_session = $curNyYmd
    prev_ny    = $prevNyYmd
    rows       = $sortedRows
    adr        = $adrObj
    brinks     = $brinksList
    vettoriali = $vett
  }
}

function Merge-ShareClassWeights {
  param(
    [Parameter(Mandatory)][hashtable]$RawWeights,
    $UniverseItems = $null
  )
  $aliasMap = @{
    'GOOG' = 'GOOGL'
    'FOX'  = 'FOXA'
    'NWS'  = 'NWSA'
  }
  $uSet = New-Object 'System.Collections.Generic.HashSet[string]'
  if ($UniverseItems) {
    foreach ($u in $UniverseItems) {
      if ($u.s) { [void]$uSet.Add(([string]$u.s).ToUpperInvariant()) }
    }
  }
  $merged = @{}
  foreach ($k in $RawWeights.Keys) {
    $sym = ([string]$k).ToUpperInvariant()
    $wt = [double]$RawWeights[$k]
    if ($aliasMap.ContainsKey($sym)) {
      $target = $aliasMap[$sym]
      if ($uSet.Count -eq 0 -or ($uSet.Contains($target) -and (-not $uSet.Contains($sym)))) {
        $sym = $target
      }
    }
    if ($merged.ContainsKey($sym)) { $merged[$sym] = [double]$merged[$sym] + $wt }
    else { $merged[$sym] = $wt }
  }
  return $merged
}

function Get-NasdaqContributions {
  param(
    [Parameter(Mandatory)]$NdxItems,
    [double]$NdxLevel = 27500.0,
    [hashtable]$RealWeights = $null
  )
  $useReal = ($null -ne $RealWeights -and $RealWeights.Count -ge 10)
  $weightSource = if ($useReal) { 'qqq' } else { 'mcap_fallback' }

  $foldedWeights = if ($useReal) { Merge-ShareClassWeights -RawWeights $RealWeights -UniverseItems $NdxItems } else { @{} }
  $ndxMap = @{}
  foreach ($it in $NdxItems) { $ndxMap[$it.s] = $it }

  $rawTotalWeight = 0.0
  $coveredRawWeight = 0.0
  if ($useReal) {
    foreach ($k in $foldedWeights.Keys) {
      $w = [double]$foldedWeights[$k]
      $rawTotalWeight += $w
      if ($ndxMap.ContainsKey($k)) { $coveredRawWeight += $w }
    }
  }

  $coveragePct = if ($rawTotalWeight -gt 0) { [Math]::Round(($coveredRawWeight / $rawTotalWeight) * 100.0, 2) } else { 0.0 }
  $renormScale = if ($useReal -and $coveredRawWeight -gt 0 -and $coveragePct -ge 95.0) { 100.0 / $coveredRawWeight } else { 1.0 }

  $assignedSum = 0.0
  $unassignedCap = 0.0
  foreach ($it in $NdxItems) {
    if ($useReal -and $foldedWeights.ContainsKey($it.s)) {
      $assignedSum += ([double]$foldedWeights[$it.s] * $renormScale)
    } else {
      $unassignedCap += [double]$it.c
    }
  }

  $remWeight = [Math]::Max(0.0, 100.0 - $assignedSum)
  $totalCap = ($NdxItems | Measure-Object -Property c -Sum).Sum
  $contribs = New-Object System.Collections.Generic.List[object]

  foreach ($it in $NdxItems) {
    $wPct = 0.0
    if ($useReal -and $foldedWeights.ContainsKey($it.s)) {
      $wPct = [double]$foldedWeights[$it.s] * $renormScale
    } elseif ($useReal -and $unassignedCap -gt 0 -and $remWeight -gt 0) {
      $wPct = ($it.c / $unassignedCap) * $remWeight
    } elseif ($totalCap -gt 0) {
      $wPct = ($it.c / $totalCap) * 100.0
    }
    $pts = [Math]::Round(($wPct / 100.0) * ($it.p / 100.0) * $NdxLevel, 1)
    $contribs.Add([PSCustomObject][ordered]@{ s = $it.s; pts = $pts; w = [Math]::Round($wPct, 2) })
  }

  $netPts = ($contribs | Measure-Object -Property pts -Sum).Sum
  $up = @($contribs | Where-Object { $_.pts -gt 0 } | Sort-Object -Property pts -Descending | Select-Object -First 10)
  $down = @($contribs | Where-Object { $_.pts -lt 0 } | Sort-Object -Property pts | Select-Object -First 10)

  return [PSCustomObject][ordered]@{
    net                 = [Math]::Round($netPts, 0)
    weight_source       = $weightSource
    weight_coverage_pct = $coveragePct
    renormalized        = ($coveragePct -ge 95.0)
    up                  = $up
    down                = $down
  }
}

function Protect-FinancialAcronyms([string]$Text) {
  if (-not $Text) { return [PSCustomObject]@{ masked = ''; tokens = @{} } }
  $state = @{ idx = 0; map = @{} }
  $evaluator = [System.Text.RegularExpressions.MatchEvaluator]{
    param($m)
    $key = "ZXQ$($state.idx)K"
    $state.map[$key] = $m.Value
    $state.idx = $state.idx + 1
    return $key
  }
  $masked = [regex]::Replace($Text, '\b(EIA|CPI|PCE|FOMC|NFP|GDP|OPEC|WTI|MOO|NQ|ES|PPI|ISM|PMI)\b', $evaluator)
  return [PSCustomObject]@{ masked = $masked; tokens = $state.map }
}

function Restore-AndApplyGlossaryIt([string]$Translated, [hashtable]$Tokens) {
  if (-not $Translated) { return '' }
  $out = $Translated
  if ($Tokens) {
    foreach ($k in $Tokens.Keys) {
      $out = $out -replace [regex]::Escape($k), $Tokens[$k]
    }
  }
  # Correzioni terminologiche finanziarie e navali
  $out = $out -replace '(?i)\bVIA\b(?=\s+(greggio|scorte|petrolio|benzina|distillati|gas|weekly))', 'EIA'
  $out = $out -replace '(?i)\balto rendimento all[\x27\u2019]?asta\b|\brendimento elevato effettivo\b|\brendimento elevato all[\x27\u2019]?asta\b', "rendimento massimo d'asta"
  $out = $out -replace '(?i)\b(colpit[ao]|urta(?:to)?|contro\s+una)\s+miniera\b', '$1 mina'
  $out = $out -replace '(?i)\buna miniera\b(?=.{0,45}(nav|mare|petrolier|hormuz|golfo|rosso|mar ))', 'una mina'
  $out = $out -replace '(?i)\bMOO Squilibrio\b|\bMOO Imbalance\b', 'Sbilanciamento MOO'
  # Aggiungi "di barili" su scorte petrolifere in milioni se omesso
  if ($out -match '(?i)\b(EIA|greggio|petrolio|benzina|distillati)\b') {
    $out = [regex]::Replace($out, '(?i)([+\-]?\d+(?:[.,]\d+)?\s*(?:mln|milioni|M))\b(?!\s+di\s+barili)', '$1 di barili')
  }
  return ($out -replace '\s{2,}', ' ').Trim()
}

function Test-IsNoiseHeadline([string]$RawHeadline) {
  if (-not $RawHeadline) { return $true }
  $h = $RawHeadline.Trim()
  if ($h -match '(?i)^US Treasury Auction Schedule\b') { return $true }
  if ($h -match '(?i)^Economic Calendar\b|^Market Wrap Schedule\b') { return $true }
  return $false
}

function Get-FjArticleId([string]$Url, [long]$FallbackTs = 0, [int]$FallbackIdx = 0) {
  if ($Url) {
    $m = [regex]::Match($Url, '/News/(\d+)/')
    if ($m.Success) { return "fj-$($m.Groups[1].Value)" }
  }
  return "fj-$FallbackTs-$FallbackIdx"
}

function Group-SimultaneousNews($RawItems) {
  if (-not $RawItems -or $RawItems.Count -eq 0) { return @() }
  $grouped = New-Object System.Collections.Generic.List[object]
  $buckets = @{}
  foreach ($it in $RawItems) {
    if (Test-IsNoiseHeadline $it.raw_h) { continue }
    $minKey = if ($it.ts) { [long][Math]::Floor([double]$it.ts / 60.0) } else { 0L }
    $theme = $null
    if ($it.raw_h -match '(?i)\bEIA\b|crude oil inventories|gasoline inventories|distillate') { $theme = "eia-$minKey" }
    elseif ($it.raw_h -match '(?i)\b(PCE|Core PCE|GDP|CPI|Core CPI|Nonfarm|Non-Farm)\b') { $theme = "macro-$($Matches[1].ToUpperInvariant())-$minKey" }
    if ($theme) {
      if (-not $buckets.ContainsKey($theme)) {
        $clone = [ordered]@{
          t = $it.t; ts = $it.ts; pub_iso = $it.pub_iso
          raw_h = $it.raw_h; it_h = $it.it_h; url = $it.url
          sub_raw = New-Object System.Collections.Generic.List[string]
          sub_it  = New-Object System.Collections.Generic.List[string]
        }
        $clone.sub_raw.Add($it.raw_h)
        if ($it.it_h) { $clone.sub_it.Add($it.it_h) }
        $buckets[$theme] = $clone
        $grouped.Add($clone)
      } else {
        $b = $buckets[$theme]
        $b.sub_raw.Add($it.raw_h)
        if ($it.it_h) { $b.sub_it.Add($it.it_h) }
      }
    } else {
      $grouped.Add([ordered]@{
        t = $it.t; ts = $it.ts; pub_iso = $it.pub_iso
        raw_h = $it.raw_h; it_h = $it.it_h; url = $it.url
        sub_raw = @($it.raw_h)
        sub_it  = if ($it.it_h) { @($it.it_h) } else { @() }
      })
    }
  }
  return ,($grouped.ToArray())
}

function Get-ArticleClassification {
  param(
    [string]$RawHeadline,
    [string]$ItHeadline = ''
  )
  $txt = "$RawHeadline $ItHeadline"
  $cat = 'macro'
  $assets = New-Object System.Collections.Generic.List[string]
  $includeIdxLevels = $false

  if ($txt -match '(?i)\b(bitcoin|btc|ethereum|eth|crypto|solana|xrp|stablecoin|binance|coinbase)\b') {
    $cat = 'crypto'
    if ($txt -match '(?i)\b(bitcoin|btc)\b') { $assets.Add('BTC') }
    if ($txt -match '(?i)\b(ethereum|eth)\b') { $assets.Add('ETH') }
    if ($assets.Count -eq 0) { $assets.Add('BTC'); $assets.Add('ETH') }
  }
  elseif ($txt -match '(?i)\b(EIA|crude|oil|petrolio|greggio|brent|wti|gasoline|benzina|distillat|natural gas|opec|hormuz|gold|oro|silver|copper|rame|wheat|gazprom|lng)\b') {
    $cat = 'materie'
    if ($txt -match '(?i)\b(EIA|crude|oil|petrolio|greggio|brent|wti|gasoline|benzina|distillat|opec|hormuz)\b') {
      $assets.Add('CL'); $assets.Add('RB'); $assets.Add('XLE')
    } elseif ($txt -match '(?i)\b(gold|oro)\b') {
      $assets.Add('GC'); $assets.Add('DXY')
    } else {
      $assets.Add('NG'); $assets.Add('XLE')
    }
  }
  elseif ($txt -match '(?i)\b(treasury|yield|bond|asta|auction|bid-to-cover|fed funds|rate cut|rate hike|tassi|fomc|powell|ecb|bce|lagarde|boe|boj|ueda|fx|yen|euro|dollar|dxy|stournaras|bund|gilt|note|bill)\b') {
    $cat = 'tassi'
    $assets.Add('US10Y'); $assets.Add('US05Y'); $assets.Add('DXY'); $assets.Add('NQ')
    $includeIdxLevels = $true
  }
  elseif ($txt -match '(?i)(\$[A-Z]{1,5}\b|\b(nvidia|apple|microsoft|amazon|meta|alphabet|google|tesla|broadcom|amd|intel|micron|palantir|spacex|anthropic|earnings|trimestral|buyback|ipo|sec filing|chip|semicondutt|nasdaq|s&p)\b)') {
    $cat = 'azionario'
    $tkMatches = [regex]::Matches($RawHeadline, '\$([A-Z]{1,5})\b')
    foreach ($tm in $tkMatches) {
      $tks = $tm.Groups[1].Value
      if (-not $assets.Contains($tks)) { $assets.Add($tks) }
    }
    if (-not $assets.Contains('NQ')) { $assets.Add('NQ') }
    if (-not $assets.Contains('ES')) { $assets.Add('ES') }
    $includeIdxLevels = $true
  }
  elseif ($txt -match '(?i)\b(recap|wrap|chiusura|apertura|sessione|weekly outlook|moo|sbilanciamento)\b') {
    $cat = 'review'
    $assets.Add('NQ'); $assets.Add('ES')
    $includeIdxLevels = $true
  }
  else {
    $cat = 'macro'
    $assets.Add('NQ'); $assets.Add('ES'); $assets.Add('DXY'); $assets.Add('US10Y')
    $includeIdxLevels = $true
  }

  return [PSCustomObject]@{
    categoria          = $cat
    asset_coinvolti    = $assets.ToArray()
    include_idx_levels = $includeIdxLevels
  }
}

function Fmt-ItSignedPct([double]$Pct) {
  $sign = if ($Pct -gt 0) { '+' } elseif ($Pct -lt 0) { '-' } else { '' }
  return "$sign$([Math]::Abs($Pct).ToString('N2', $script:ItCulture))%"
}

function Get-NeutralOrDirectionalBias([double]$Pct, [string]$PosText, [string]$NegText) {
  if ([Math]::Abs($Pct) -lt 0.25) { return 'neutro · in equilibrio' }
  if ($Pct -gt 0) { return $PosText }
  return $NegText
}

function Get-MacroEventWindows {
  param(
    [AllowNull()][AllowEmptyCollection()]$CalList = @(),
    [long]$NowUnixSec
  )
  $itNow = Convert-UnixToIt $NowUnixSec
  $todayItDate = $itNow.Date
  $horizon = $NowUnixSec + 48 * 3600
  $upcoming = New-Object System.Collections.Generic.List[string]
  $releasedToday = New-Object System.Collections.Generic.List[string]
  $hasCatalystSoon = $false

  $items = New-Object System.Collections.Generic.List[object]
  if ($null -ne $CalList) {
    foreach ($x in $CalList) {
      if ($null -ne $x) { $items.Add($x) }
    }
  }

  for ($idx = 0; $idx -lt $items.Count; $idx++) {
    $ev = $items[$idx]
    $isDict = ($ev -is [System.Collections.IDictionary])
    $tsRaw = if ($isDict) { $ev['ts_utc'] } else { $ev.ts_utc }
    if ($null -eq $tsRaw -or $tsRaw -eq '') { continue }
    $tsEv = [long]$tsRaw
    $evIt = Convert-UnixToIt $tsEv
    $evDay = if ($isDict) { [string]$ev['day'] } else { [string]$ev.day }
    $evTime = if ($isDict) { [string]$ev['time'] } else { [string]$ev.time }
    $evCc = if ($isDict) { [string]$ev['cc'] } else { [string]$ev.cc }
    $evImp = if ($isDict) { [string]$ev['imp'] } else { [string]$ev.imp }
    $evTitle = if ($isDict) { [string]$ev['title'] } else { [string]$ev.title }
    $evForecast = if ($isDict) { [string]$ev['forecast'] } else { [string]$ev.forecast }
    $evActual = if ($isDict) { [string]$ev['actual'] } else { [string]$ev.actual }

    if ($tsEv -gt $NowUnixSec -and $tsEv -le $horizon) {
      $line = "$evDay $evTime ($evCc/$evImp): $evTitle"
      if ($evForecast) { $line += " (attesa $evForecast)" }
      $upcoming.Add($line)
      if ($evImp -eq 'alto' -and ($tsEv - $NowUnixSec) -le 21600) {
        $hasCatalystSoon = $true
      }
    } elseif ($tsEv -le $NowUnixSec -and $evIt.Date -eq $todayItDate) {
      $actPart = if ($evActual) { " · uscito $evActual" } else { '' }
      $releasedToday.Add("$evTime ($evCc): $evTitle$actPart")
    }
  }
  return [PSCustomObject]@{
    key_risks         = $upcoming.ToArray()
    released_today    = $releasedToday.ToArray()
    has_catalyst_soon = $hasCatalystSoon
  }
}

function Test-ShouldRunScheduledUpdate([long]$UnixSec) {
  $utc = [DateTimeOffset]::FromUnixTimeSeconds($UnixSec).UtcDateTime
  $ny = Convert-UnixToNy $UnixSec
  $holidays = Get-NyseHolidays $ny.Year
  $ymd = $ny.ToString('yyyy-MM-dd')
  $nyMin = $ny.Hour * 60 + $ny.Minute

  # Domenica sera >= 18:00 ET: apertura futures CME se lunedì non è festivo
  if ($ny.DayOfWeek -eq [DayOfWeek]::Sunday) {
    $mon = $ny.AddDays(1)
    $monHolidays = Get-NyseHolidays $mon.Year
    if ($nyMin -ge 1080 -and (-not $monHolidays.Contains($mon.ToString('yyyy-MM-dd')))) {
      return ($utc.Minute -lt 15)
    }
    return $false
  }

  if ($ny.DayOfWeek -eq [DayOfWeek]::Saturday -or $holidays.Contains($ymd)) {
    return $false
  }
  $closeMin = if (Test-NyseHalfDay $ny) { 780 } else { 960 }
  # Durante la sessione NY (09:20 ET .. chiusura + 10 min): consenti tutti i tick da 10 minuti
  if ($nyMin -ge 560 -and $nyMin -le ($closeMin + 10)) {
    return $true
  }
  # Nelle altre sessioni: esegui solo allo scoccare dell'ora UTC (finestra 00..14 per assorbire jitter cron GitHub)
  return ($utc.Minute -lt 15)
}
