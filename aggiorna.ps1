param(
  [switch]$SkipCandles,
  [switch]$SkipAI
)

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$ItTz = $null
foreach ($tzId in @('Europe/Rome', 'W. Europe Standard Time')) {
  try { $ItTz = [System.TimeZoneInfo]::FindSystemTimeZoneById($tzId); break } catch {}
}
$Inv = [System.Globalization.CultureInfo]::InvariantCulture
$ItCulture = [System.Globalization.CultureInfo]::GetCultureInfo('it-IT')

function Write-Utf8([string]$Path, [string]$Text) {
  [System.IO.File]::WriteAllText($Path, $Text, $Utf8NoBom)
}

function Read-JsonFile([string]$Path) {
  if (Test-Path $Path) {
    try {
      return ([System.IO.File]::ReadAllText($Path, $Utf8NoBom) | ConvertFrom-Json)
    } catch {}
  }
  return $null
}

function To-YahooSym([string]$s) {
  return $s -replace '\.', '-'
}

function To-ItDateTime([long]$unixSec) {
  $utc = [DateTimeOffset]::FromUnixTimeSeconds($unixSec).UtcDateTime
  return [System.TimeZoneInfo]::ConvertTimeFromUtc($utc, $ItTz)
}

function Fmt-ItNum([double]$v, [int]$dec = 2) {
  return $v.ToString("N$dec", $ItCulture)
}

function Translate-EnToIt([string]$text) {
  if (-not $text) { return $text }
  try {
    $u = "https://translate.googleapis.com/translate_a/single?client=gtx&sl=en&tl=it&dt=t&q=$([Uri]::EscapeDataString($text))"
    $wc = New-Object System.Net.WebClient
    $wc.Encoding = [System.Text.Encoding]::UTF8
    $wc.Headers.Add('User-Agent', 'Mozilla/5.0')
    $raw = $wc.DownloadString($u)
    $wc.Dispose()
    $parsed = $raw | ConvertFrom-Json
    return (($parsed[0] | ForEach-Object { $_[0] }) -join '')
  } catch {
    return $text
  }
}

function Translate-LinesEnToIt([string[]]$lines) {
  if (-not $lines -or $lines.Count -eq 0) { return @() }
  $clean = @($lines | ForEach-Object { ($_ -replace '\r?\n', ' ').Trim() })
  $out = New-Object System.Collections.Generic.List[string]
  $batchSize = 10
  for ($i = 0; $i -lt $clean.Count; $i += $batchSize) {
    $end = [Math]::Min($i + $batchSize - 1, $clean.Count - 1)
    $chunk = @($clean[$i..$end])
    $joined = $chunk -join "`n"
    $tr = Translate-EnToIt $joined
    $parts = @($tr -split '\r?\n')
    if ($parts.Count -eq $chunk.Count) {
      foreach ($p in $parts) { $out.Add($p.Trim()) }
    } else {
      foreach ($c in $chunk) { $out.Add((Translate-EnToIt $c).Trim()) }
    }
  }
  return $out.ToArray()
}

Write-Host "[Radar Mercati] Avvio aggiornamento $(Get-Date -Format 'dd/MM/yyyy HH:mm:ss')..." -ForegroundColor Cyan

# 1. Configurazione e universo simboli
$cfg = Read-JsonFile (Join-Path $Root 'config.json')
$geminiKey = ''
if ($cfg -and $cfg.gemini_api_key) { $geminiKey = $cfg.gemini_api_key.Trim() }
if (-not $geminiKey -and $env:GEMINI_API_KEY) { $geminiKey = $env:GEMINI_API_KEY.Trim() }
$geminiModel = if ($cfg -and $cfg.gemini_model) { $cfg.gemini_model } else { 'gemini-3.8-flash' }

$universo = @(Read-JsonFile (Join-Path $Root 'universo.json'))
if (-not $universo -or $universo.Count -eq 0) {
  throw "universo.json non trovato o vuoto."
}

# 2. Yahoo Finance Session + Crumb
$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
$headers = @{ 'User-Agent' = $ua }
$sess = New-Object Microsoft.PowerShell.Commands.WebRequestSession
try { Invoke-WebRequest -Uri 'https://fc.yahoo.com' -WebSession $sess -Headers $headers -UseBasicParsing -TimeoutSec 10 -ErrorAction SilentlyContinue | Out-Null } catch {}
$crumb = ''
try {
  $crumb = (Invoke-WebRequest -Uri 'https://query1.finance.yahoo.com/v1/test/getcrumb' -WebSession $sess -Headers $headers -UseBasicParsing -TimeoutSec 10).Content.Trim()
} catch {
  Write-Warning "Impossibile ottenere crumb Yahoo Finance: $($_.Exception.Message)"
}

# 3. Quote batch Yahoo Finance (514 titoli + 7 indici/futures)
$indexMeta = @(
  @{ sym = 'NQ=F'; short = 'NQ'; name = 'Nasdaq 100 future' },
  @{ sym = 'ES=F'; short = 'ES'; name = 'S&P 500 future' },
  @{ sym = 'GC=F'; short = 'GC'; name = 'Oro future' },
  @{ sym = '^NDX'; short = 'NDX'; name = 'Nasdaq 100' },
  @{ sym = '^GSPC'; short = 'SPX'; name = 'S&P 500' },
  @{ sym = '^VIX'; short = 'VIX'; name = "VIX volatilita'" },
  @{ sym = 'DX-Y.NYB'; short = 'DXY'; name = 'Dollaro DXY' }
)

$allYahooSyms = New-Object System.Collections.Generic.List[string]
foreach ($im in $indexMeta) { $allYahooSyms.Add($im.sym) }
foreach ($u in $universo) {
  $ys = To-YahooSym $u.s
  if (-not $allYahooSyms.Contains($ys)) { $allYahooSyms.Add($ys) }
}

$quotes = @{}
$batchSize = 85
for ($i = 0; $i -lt $allYahooSyms.Count; $i += $batchSize) {
  $end = [Math]::Min($i + $batchSize - 1, $allYahooSyms.Count - 1)
  $chunk = @($allYahooSyms[$i..$end])
  $joined = [Uri]::EscapeDataString(($chunk -join ','))
  $url = "https://query1.finance.yahoo.com/v7/finance/quote?symbols=$joined&crumb=$([Uri]::EscapeDataString($crumb))"
  try {
    $resp = Invoke-RestMethod -Uri $url -WebSession $sess -Headers $headers -TimeoutSec 15
    foreach ($q in @($resp.quoteResponse.result)) {
      if ($q -and $q.symbol) { $quotes[$q.symbol] = $q }
    }
  } catch {
    Write-Warning "Batch quote fallito ($i..$end): $($_.Exception.Message)"
  }
}
Write-Host "  Quote scaricate: $($quotes.Count) simboli" -ForegroundColor Gray

$nowIso = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')

# 4. Costruzione heatmap.json
$prevHeat = Read-JsonFile (Join-Path $Root 'heatmap.json')
$prevHeatMap = @{}
if ($prevHeat -and $prevHeat.items) {
  foreach ($pi in $prevHeat.items) { $prevHeatMap[$pi.s] = $pi }
}

$heatItems = New-Object System.Collections.Generic.List[object]
foreach ($u in $universo) {
  $ys = To-YahooSym $u.s
  $q = $quotes[$ys]
  $old = $prevHeatMap[$u.s]
  $last = if ($q -and $null -ne $q.regularMarketPrice) { [Math]::Round([double]$q.regularMarketPrice, 2) } elseif ($old) { [double]$old.l } else { 0 }
  $pct = if ($q -and $null -ne $q.regularMarketChangePercent) { [Math]::Round([double]$q.regularMarketChangePercent, 2) } elseif ($old) { [double]$old.p } else { 0 }
  $cap = if ($q -and $q.marketCap -gt 0) { [long]$q.marketCap } elseif ($old -and $old.c -gt 0) { [long]$old.c } else { 10000000000 }
  if ($last -le 0) { continue }
  $obj = [ordered]@{
    s = $u.s
    n = $u.n
    i = $u.i
    g = $u.g
    d = $u.d
    l = $last
    p = $pct
    c = $cap
  }
  if ($u.t) { $obj['t'] = $u.t }
  $heatItems.Add(([PSCustomObject]$obj))
}

$heatmapObj = [ordered]@{
  aggiornato = $nowIso
  fonte      = "Yahoo Finance, azioni dall'ultimo bilancio trimestrale"
  items      = $heatItems
}
$heatJson = $heatmapObj | ConvertTo-Json -Depth 5 -Compress
Write-Utf8 (Join-Path $Root 'heatmap.json') $heatJson

# 5. Candele intraday (5m 5d) e giornaliere (1d 1y) in parallelo per 106 simboli
$chartSyms = New-Object System.Collections.Generic.List[string]
foreach ($im in $indexMeta) { $chartSyms.Add($im.sym) }
foreach ($u in $universo) {
  if ($u.i -eq 'N' -or $u.i -eq 'SN') {
    if (-not $chartSyms.Contains($u.s)) { $chartSyms.Add($u.s) }
  }
}

$pvData = if ($SkipCandles) { Read-JsonFile (Join-Path $Root 'pv.json') } else { $null }
$pvdData = if ($SkipCandles) { Read-JsonFile (Join-Path $Root 'pvd.json') } else { $null }
$pvsraSignals = @{}
$livelliList = New-Object System.Collections.Generic.List[object]

function Fetch-YahooChartsParallel([string[]]$Symbols, [string]$Interval, [string]$Range) {
  $pool = [RunspaceFactory]::CreateRunspacePool(1, 12)
  $pool.Open()
  $jobs = New-Object System.Collections.Generic.List[object]
  $sb = {
    param($sym, $ySym, $interval, $range, $ua)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add('User-Agent', $ua)
    $wc.Encoding = [System.Text.Encoding]::UTF8
    $url = "https://query1.finance.yahoo.com/v8/finance/chart/$([Uri]::EscapeDataString($ySym))?interval=$interval&range=$range&includePrePost=true"
    try {
      $raw = $wc.DownloadString($url)
      return @{ sym = $sym; ok = $true; raw = $raw }
    } catch {
      return @{ sym = $sym; ok = $false; err = $_.Exception.Message }
    } finally {
      $wc.Dispose()
    }
  }
  foreach ($s in $Symbols) {
    $ps = [PowerShell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript($sb).AddArgument($s).AddArgument((To-YahooSym $s)).AddArgument($Interval).AddArgument($Range).AddArgument($ua)
    $jobs.Add(@{ ps = $ps; ar = $ps.BeginInvoke() })
  }
  $out = @{}
  foreach ($j in $jobs) {
    try {
      $res = $j.ps.EndInvoke($j.ar)
      if ($res -and $res[0].ok) {
        $parsed = $res[0].raw | ConvertFrom-Json
        $r0 = $parsed.chart.result[0]
        if ($r0) { $out[$res[0].sym] = $r0 }
      }
    } catch {} finally {
      $j.ps.Dispose()
    }
  }
  $pool.Close()
  $pool.Dispose()
  return $out
}

function Compress-Bars($r0, [bool]$isDaily) {
  $ts = @($r0.timestamp)
  $q0 = $r0.indicators.quote[0]
  if (-not $ts -or $ts.Count -eq 0 -or -not $q0) { return $null }
  $t0 = 0L
  $div = if ($isDaily) { 86400L } else { 60L }
  $bars = New-Object System.Collections.Generic.List[object]
  for ($i = 0; $i -lt $ts.Count; $i++) {
    $o = $q0.open[$i]; $h = $q0.high[$i]; $l = $q0.low[$i]; $c = $q0.close[$i]; $v = $q0.volume[$i]
    if ($null -eq $o -or $null -eq $h -or $null -eq $l -or $null -eq $c) { continue }
    $t = [long]$ts[$i]
    if ($t0 -eq 0L) { $t0 = $t }
    $off = [int][Math]::Round(($t - $t0) / $div)
    $vol = if ($null -ne $v) { [long]$v } else { 0L }
    $bars.Add(@($off, [Math]::Round([double]$o, 2), [Math]::Round([double]$h, 2), [Math]::Round([double]$l, 2), [Math]::Round([double]$c, 2), $vol))
  }
  if ($bars.Count -eq 0) { return $null }
  return [ordered]@{ t0 = $t0; b = $bars }
}

if (-not $SkipCandles) {
  Write-Host "  Scaricamento candele intraday 5m (106 simboli)..." -ForegroundColor Gray
  $raw5m = Fetch-YahooChartsParallel $chartSyms.ToArray() '5m' '5d'
  $pvMap = [ordered]@{}
  foreach ($s in $chartSyms) {
    if ($raw5m.ContainsKey($s)) {
      $cb = Compress-Bars $raw5m[$s] $false
      if ($cb) {
        $pvMap[$s] = $cb
        # Segnale PVSRA sull'ultima candela chiusa a 5m
        $bList = $cb.b
        if ($bList.Count -ge 12) {
          $idx = $bList.Count - 2
          $cur = $bList[$idx]
          $vSum = 0.0
          for ($k = $idx - 10; $k -lt $idx; $k++) { $vSum += [double]$bList[$k][5] }
          $vAvg = $vSum / 10.0
          if ($vAvg -gt 0 -and [double]$cur[5] -gt 0) {
            $rat = [double]$cur[5] / $vAvg
            if ($rat -ge 1.5) {
              $pvsraSignals[$s] = @{
                pv = if ($rat -ge 2.0) { 200 } else { 150 }
                dir = if ([double]$cur[4] -ge [double]$cur[1]) { 'up' } else { 'dn' }
              }
            }
          }
        }
      }
    }
  }
  $pvObj = [ordered]@{ aggiornato = $nowIso; s = $pvMap }
  $pvJson = $pvObj | ConvertTo-Json -Depth 5 -Compress
  Write-Utf8 (Join-Path $Root 'pv.json') $pvJson
  Write-Utf8 (Join-Path $Root 'pv_bundle.js') "window.__RADAR_PV__=$pvJson;"

  Write-Host "  Scaricamento candele 1m (NQ=F, ES=F, GC=F)..." -ForegroundColor Gray
  $raw1m = Fetch-YahooChartsParallel @('NQ=F', 'ES=F', 'GC=F') '1m' '1d'
  $pv1mMap = [ordered]@{}
  foreach ($s in @('NQ=F', 'ES=F', 'GC=F')) {
    if ($raw1m.ContainsKey($s)) {
      $cb = Compress-Bars $raw1m[$s] $false
      if ($cb) { $pv1mMap[$s] = $cb }
    }
  }
  $pv1mObj = [ordered]@{ aggiornato = $nowIso; s = $pv1mMap }
  $pv1mJson = $pv1mObj | ConvertTo-Json -Depth 5 -Compress
  Write-Utf8 (Join-Path $Root 'pv1m.json') $pv1mJson
  Write-Utf8 (Join-Path $Root 'pv1m_bundle.js') "window.__RADAR_PV1M__=$pv1mJson;"

  Write-Host "  Scaricamento candele giornaliere 1G (106 simboli)..." -ForegroundColor Gray
  $raw1d = Fetch-YahooChartsParallel $chartSyms.ToArray() '1d' '1y'
  $pvdMap = [ordered]@{}
  foreach ($s in $chartSyms) {
    if ($raw1d.ContainsKey($s)) {
      $cb = Compress-Bars $raw1d[$s] $true
      if ($cb) { $pvdMap[$s] = $cb }
    }
  }
  $pvdObj = [ordered]@{ aggiornato = $nowIso; s = $pvdMap }
  $pvdJson = $pvdObj | ConvertTo-Json -Depth 5 -Compress
  Write-Utf8 (Join-Path $Root 'pvd.json') $pvdJson
  Write-Utf8 (Join-Path $Root 'pvd_bundle.js') "window.__RADAR_PVD__=$pvdJson;"

  # Calcolo Livelli chiave NQ=F e ES=F (Sessioni, Brinks, ADR, Vettoriali 200%)
  foreach ($spec in @(@{ sym = 'NQ=F'; title = 'NQ · Nasdaq 100 future' }, @{ sym = 'ES=F'; title = 'ES · S&P 500 future' })) {
    $sym = $spec.sym
    if (-not $pvMap.Contains($sym)) { continue }
    $entry = $pvMap[$sym]
    $t0 = [long]$entry.t0
    $bars = @()
    foreach ($r in $entry.b) {
      $ut = $t0 + ([long]$r[0]) * 60L
      $dt = To-ItDateTime $ut
      $bars += [PSCustomObject]@{
        ut = $ut; dt = $dt; ymd = $dt.ToString('yyyy-MM-dd'); min = $dt.Hour * 60 + $dt.Minute
        o = [double]$r[1]; h = [double]$r[2]; l = [double]$r[3]; c = [double]$r[4]; v = [double]$r[5]
      }
    }
    if ($bars.Count -eq 0) { continue }
    $lastPrice = $bars[-1].c
    if ($quotes.ContainsKey($sym) -and $null -ne $quotes[$sym].regularMarketPrice) {
      $lastPrice = [double]$quotes[$sym].regularMarketPrice
    }
    $uniqueDays = @($bars | ForEach-Object { $_.ymd } | Select-Object -Unique | Sort-Object)
    $todayYmd = $uniqueDays[-1]
    $yestYmd = if ($uniqueDays.Count -ge 2) { $uniqueDays[-2] } else { $todayYmd }

    $rows = New-Object System.Collections.Generic.List[object]
    function Add-SessionExt([string]$labelH, [string]$labelL, $subBars) {
      if ($subBars -and $subBars.Count -gt 0) {
        $mx = ($subBars | Measure-Object -Property h -Maximum).Maximum
        $mn = ($subBars | Measure-Object -Property l -Minimum).Minimum
        if ($labelH) { $rows.Add([ordered]@{ label = $labelH; val = $mx }) }
        if ($labelL) { $rows.Add([ordered]@{ label = $labelL; val = $mn }) }
      }
    }
    $todayBars = @($bars | Where-Object { $_.ymd -eq $todayYmd })
    $yestNy = @($bars | Where-Object { $_.ymd -eq $yestYmd -and $_.min -ge 930 -and $_.min -lt 1320 })
    $nightBars = @($todayBars | Where-Object { $_.min -ge 0 -and $_.min -lt 930 })
    $asiaBars = @($todayBars | Where-Object { $_.min -ge 120 -and $_.min -lt 360 })
    $londonBars = @($todayBars | Where-Object { $_.min -ge 480 -and $_.min -lt 660 })
    $nyBars = @($todayBars | Where-Object { $_.min -ge 930 -and $_.min -lt 1320 })

    Add-SessionExt 'Massimo della notte' 'Minimo della notte' $nightBars
    Add-SessionExt 'Massimo Asia' 'Minimo Asia' $asiaBars
    Add-SessionExt 'Massimo Londra' 'Minimo Londra' $londonBars
    Add-SessionExt 'Massimo di ieri' 'Minimo di ieri' $yestNy
    if ($yestNy.Count -gt 0) { $rows.Add([ordered]@{ label = 'Chiusura di ieri'; val = $yestNy[-1].c }) }
    Add-SessionExt 'Massimo di oggi (NY)' 'Minimo di oggi (NY)' $nyBars
    if ($nyBars.Count -gt 0) { $rows.Add([ordered]@{ label = 'Apertura New York'; val = $nyBars[0].o }) }
    $rows.Add([ordered]@{ qui = $true; val = $lastPrice })
    $sortedRows = @($rows | Sort-Object -Property val -Descending)

    # ADR 14 giorni da pvdMap
    $adrObj = $null
    if ($pvdMap.Contains($sym) -and $pvdMap[$sym].b.Count -ge 15) {
      $db = $pvdMap[$sym].b
      $startIdx = [Math]::Max(0, $db.Count - 15)
      $ranges = New-Object System.Collections.Generic.List[double]
      for ($k = $startIdx; $k -lt $db.Count - 1; $k++) { $ranges.Add([double]$db[$k][2] - [double]$db[$k][3]) }
      $adr14 = [Math]::Round(($ranges | Measure-Object -Average).Average, 2)
      $todayRange = [Math]::Round((($todayBars | Measure-Object -Property h -Maximum).Maximum - ($todayBars | Measure-Object -Property l -Minimum).Minimum), 2)
      if ($adr14 -gt 0) {
        $adrObj = [ordered]@{ adr14 = $adr14; today = $todayRange; pct = [int][Math]::Round(($todayRange / $adr14) * 100) }
      }
    }

    # Brinks (09:45 e 15:45 IT)
    $brinksList = New-Object System.Collections.Generic.List[object]
    foreach ($bm in @(@{ min = 585; label = 'Brinks 09:45' }, @{ min = 945; label = 'Brinks 15:45' })) {
      $bi = -1
      for ($k = 0; $k -lt $todayBars.Count; $k++) { if ($todayBars[$k].min -eq $bm.min) { $bi = $k; break } }
      if ($bi -ge 0) {
        $bc = $todayBars[$bi]
        $rng = [Math]::Max(0.01, $bc.h - $bc.l)
        $body = [Math]::Abs($bc.c - $bc.o)
        $uw = $bc.h - [Math]::Max($bc.o, $bc.c)
        $lw = [Math]::Min($bc.o, $bc.c) - $bc.l
        $pat = if ($body / $rng -lt 0.18) { 'doji' } elseif ($uw -gt $body * 2 -and $lw -lt $body) { 'inverted hammer' } elseif ($lw -gt $body * 2 -and $uw -lt $body) { 'hammer' } else { 'candela' }
        $status = 'ancora dentro'; $dir = 'flat'
        for ($k = $bi + 1; $k -lt $todayBars.Count; $k++) {
          if ($todayBars[$k].h -gt $bc.h) { $status = "rotto sopra alle $($todayBars[$k].dt.ToString('HH:mm'))"; $dir = 'up'; break }
          if ($todayBars[$k].l -lt $bc.l) { $status = "rotto sotto alle $($todayBars[$k].dt.ToString('HH:mm'))"; $dir = 'dn'; break }
        }
        $brinksList.Add([ordered]@{ label = $bm.label; l = $bc.l; h = $bc.h; pattern = $pat; status = $status; dir = $dir })
      }
    }

    # Vettoriali 200% non recuperate (5m)
    $vecList = New-Object System.Collections.Generic.List[object]
    for ($k = 10; $k -lt $bars.Count - 1; $k++) {
      $vSum = 0.0
      for ($j = $k - 10; $j -lt $k; $j++) { $vSum += $bars[$j].v }
      $vAvg = $vSum / 10.0
      if ($vAvg -le 0 -or $bars[$k].v -lt $vAvg * 2.0) { continue }
      $bl = [Math]::Min($bars[$k].o, $bars[$k].c)
      $bh = [Math]::Max($bars[$k].o, $bars[$k].c)
      $rec = $false
      for ($m = $k + 1; $m -lt $bars.Count; $m++) {
        if ($bars[$m].l -le $bh -and $bars[$m].h -ge $bl) { $rec = $true; break }
      }
      if (-not $rec) {
        $wd = $ItCulture.DateTimeFormat.GetAbbreviatedDayName($bars[$k].dt.DayOfWeek)
        $vecList.Add([ordered]@{
          dir = if ($bars[$k].c -ge $bars[$k].o) { 'up' } else { 'dn' }
          l = $bl; h = $bh; when = "$wd $($bars[$k].dt.ToString('HH:mm'))"
        })
      }
    }
    $vecRev = New-Object System.Collections.Generic.List[object]
    for ($k = $vecList.Count - 1; $k -ge 0 -and $vecRev.Count -lt 8; $k--) { $vecRev.Add($vecList[$k]) }

    $livelliList.Add([ordered]@{
      sym = $sym; title = $spec.title; last = $lastPrice
      rows = $sortedRows; adr = $adrObj; brinks = $brinksList; vettoriali = $vecRev
    })
  }
}

# 6. Costruzione sintesi, breadth, chi_muove_nasdaq, gaps, indici, movers, trimestrali
$sintesi = @(
  @{ sym = 'NQ=F'; label = 'Nasdaq future' },
  @{ sym = 'ES=F'; label = 'S&P future' },
  @{ sym = 'GC=F'; label = 'Oro future' },
  @{ sym = '^VIX'; label = 'Volatilità' }
) | ForEach-Object {
  $q = $quotes[$_.sym]
  [ordered]@{
    sym = $_.sym; label = $_.label
    last = if ($q -and $null -ne $q.regularMarketPrice) { [Math]::Round([double]$q.regularMarketPrice, 2) } else { 0 }
    pct  = if ($q -and $null -ne $q.regularMarketChangePercent) { [Math]::Round([double]$q.regularMarketChangePercent, 2) } else { 0 }
  }
}

$ndxItems = @($heatItems | Where-Object { $_.i -eq 'N' -or $_.i -eq 'SN' })
$ndxUp = @($ndxItems | Where-Object { $_.p -gt 0 }).Count
$ndxDn = @($ndxItems | Where-Object { $_.p -lt 0 }).Count
$ndxAvg = if ($ndxItems.Count -gt 0) { [Math]::Round((($ndxItems | Measure-Object -Property p -Average).Average), 2) } else { 0 }
$breadth = [ordered]@{ up = $ndxUp; down = $ndxDn; total = $ndxItems.Count; avg = $ndxAvg }

# Chi muove il Nasdaq
$ndxCapSum = ($ndxItems | Measure-Object -Property c -Sum).Sum
$ndxLevel = if ($quotes.ContainsKey('^NDX') -and $quotes['^NDX'].regularMarketPrice) { [double]$quotes['^NDX'].regularMarketPrice } else { 27500.0 }
$contribs = New-Object System.Collections.Generic.List[object]
foreach ($it in $ndxItems) {
  if ($ndxCapSum -gt 0) {
    $pts = [Math]::Round(($it.c / $ndxCapSum) * ($it.p / 100.0) * $ndxLevel, 1)
    $contribs.Add(([PSCustomObject][ordered]@{ s = $it.s; pts = $pts }))
  }
}
$netPts = ($contribs | Measure-Object -Property pts -Sum).Sum
$ctbUp = @($contribs | Where-Object { $_.pts -gt 0 } | Sort-Object -Property pts -Descending | Select-Object -First 10)
$ctbDn = @($contribs | Where-Object { $_.pts -lt 0 } | Sort-Object -Property pts | Select-Object -First 10)
$chiMuoveNdx = [ordered]@{ net = [Math]::Round($netPts, 0); up = $ctbUp; down = $ctbDn }

# Gap di apertura
$gapCandidates = New-Object System.Collections.Generic.List[object]
foreach ($it in $heatItems) {
  $q = $quotes[(To-YahooSym $it.s)]
  if (-not $q) { continue }
  $prev = $q.regularMarketPreviousClose; $open = $q.regularMarketOpen; $last = $q.regularMarketPrice
  if ($null -eq $prev -or $null -eq $open -or $null -eq $last -or $prev -le 0) { continue }
  $gapPct = (($open - $prev) / $prev) * 100.0
  if ([Math]::Abs($gapPct) -lt 0.3) { continue }
  $denom = $open - $prev
  $fill = 0
  if ([Math]::Abs($denom) -gt 0) {
    $rawFill = (($open - $last) / $denom) * 100.0
    $fill = [int][Math]::Max(0, [Math]::Min(100, [Math]::Round($rawFill)))
  }
  $gapCandidates.Add([ordered]@{
    s = $it.s; open = [Math]::Round([double]$open, 2); prev = [Math]::Round([double]$prev, 2)
    last = [Math]::Round([double]$last, 2); gap = [Math]::Round($gapPct, 2); fill = $fill
  })
}
$gapsTop = @($gapCandidates | Sort-Object { [Math]::Abs($_.gap) } -Descending | Select-Object -First 20)

# Indici e futures
$indiciOut = foreach ($im in $indexMeta) {
  $q = $quotes[$im.sym]
  $last = if ($q -and $null -ne $q.regularMarketPrice) { [double]$q.regularMarketPrice } else { 0 }
  [ordered]@{
    sym = $im.sym; short = $im.short; name = $im.name
    last = [Math]::Round($last, 2)
    pct  = if ($q -and $null -ne $q.regularMarketChangePercent) { [Math]::Round([double]$q.regularMarketChangePercent, 2) } else { 0 }
    min  = if ($q -and $null -ne $q.regularMarketDayLow) { [Math]::Round([double]$q.regularMarketDayLow, 2) } else { $last }
    max  = if ($q -and $null -ne $q.regularMarketDayHigh) { [Math]::Round([double]$q.regularMarketDayHigh, 2) } else { $last }
  }
}

# Movers ("Chi si muove": Nasdaq 100 + Indici/Futures)
$moversOut = New-Object System.Collections.Generic.List[object]
foreach ($it in $ndxItems) {
  $q = $quotes[(To-YahooSym $it.s)]
  $volx = 0.0
  if ($q -and $q.regularMarketVolume -gt 0 -and $q.averageDailyVolume10Day -gt 0) {
    $volx = [Math]::Round([double]$q.regularMarketVolume / [double]$q.averageDailyVolume10Day, 2)
  }
  $sig = $pvsraSignals[$it.s]
  $moversOut.Add(([PSCustomObject][ordered]@{
    s = $it.s; n = $it.n; kind = 'azione'
    sec = if ($it.t) { $it.t } else { $it.g }
    cap = $it.c; last = $it.l; pct = $it.p
    min = if ($q -and $q.regularMarketDayLow) { [Math]::Round([double]$q.regularMarketDayLow, 2) } else { $it.l }
    max = if ($q -and $q.regularMarketDayHigh) { [Math]::Round([double]$q.regularMarketDayHigh, 2) } else { $it.l }
    pv = if ($sig) { $sig.pv } else { 0 }
    pv_dir = if ($sig) { $sig.dir } else { '' }
    volx = $volx
  }))
}
foreach ($im in $indiciOut) {
  $moversOut.Add(([PSCustomObject][ordered]@{
    s = $im.sym; n = $im.name; kind = 'indice'; sec = ''; cap = 0
    last = $im.last; pct = $im.pct; min = $im.min; max = $im.max
    pv = 0; pv_dir = ''; volx = 0
  }))
}

# Trimestrali (prossimi 10 giorni da Yahoo quote earningsTimestamp)
$trimList = New-Object System.Collections.Generic.List[object]
$nowUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$maxEarnUnix = $nowUnix + 10 * 86400
foreach ($it in $ndxItems) {
  $q = $quotes[(To-YahooSym $it.s)]
  if ($q -and $q.earningsTimestamp -ge $nowUnix -and $q.earningsTimestamp -le $maxEarnUnix) {
    $edt = To-ItDateTime ([long]$q.earningsTimestamp)
    $trimList.Add(([PSCustomObject][ordered]@{
      sym = $it.s; name = $it.n; date = $edt.ToString('dd/MM'); when = $edt.ToString('HH:mm'); ts = [long]$q.earningsTimestamp
    }))
  }
}
$trimSorted = @($trimList | Sort-Object -Property ts)

# 7. News FinancialJuice RSS
$fjNews = New-Object System.Collections.Generic.List[object]
try {
  $fjRaw = (Invoke-WebRequest -Uri 'https://www.financialjuice.com/feed.ashx?xy=rss' -Headers $headers -UseBasicParsing -TimeoutSec 12).Content
  [xml]$fjXml = $fjRaw
  foreach ($item in @($fjXml.rss.channel.item | Select-Object -First 25)) {
    $tStr = ''
    try {
      $dto = [DateTimeOffset]::Parse($item.pubDate)
      $itDt = [System.TimeZoneInfo]::ConvertTimeFromUtc($dto.UtcDateTime, $ItTz)
      $tStr = $itDt.ToString('HH:mm')
    } catch { $tStr = '--:--' }
    $titleClean = ($item.title -replace '^\s*FinancialJuice:\s*', '').Trim()
    $fjNews.Add([ordered]@{ t = $tStr; h = $titleClean; url = $item.link })
  }
  if ($fjNews.Count -gt 0) {
    $trTitles = Translate-LinesEnToIt @($fjNews | ForEach-Object { $_.h })
    for ($k = 0; $k -lt $fjNews.Count -and $k -lt $trTitles.Count; $k++) {
      if ($trTitles[$k]) { $fjNews[$k].h = $trTitles[$k] }
    }
  }
  Write-Host "  News FinancialJuice (tradotte IT): $($fjNews.Count)" -ForegroundColor Gray
} catch {
  Write-Warning "FinancialJuice RSS non raggiungibile: $($_.Exception.Message)"
}

# 8. Calendario ForexFactory JSON
$calList = New-Object System.Collections.Generic.List[object]
try {
  $ffItems = Invoke-RestMethod -Uri 'https://nfs.faireconomy.media/ff_calendar_thisweek.json' -Headers $headers -TimeoutSec 12
  $todayItDate = [System.TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::UtcNow, $ItTz).Date
  foreach ($ev in @($ffItems)) {
    if ($ev.impact -notin @('High', 'Medium')) { continue }
    $dto = [DateTimeOffset]::Parse($ev.date)
    $itDt = [System.TimeZoneInfo]::ConvertTimeFromUtc($dto.UtcDateTime, $ItTz)
    if ($itDt.Date -lt $todayItDate) { continue }
    $dayLabel = $itDt.ToString('dddd d MMMM', $ItCulture)
    $actualStr = ''; $actualDir = ''
    if ($ev.actual) {
      $actualStr = $ev.actual
      try {
        $aVal = [double]($ev.actual -replace '[^0-9\.-]', '')
        $fVal = if ($ev.forecast) { [double]($ev.forecast -replace '[^0-9\.-]', '') } else { $null }
        if ($null -ne $fVal) { $actualDir = if ($aVal -ge $fVal) { 'up' } else { 'dn' } }
      } catch {}
    }
    $calList.Add([ordered]@{
      day = $dayLabel; time = $itDt.ToString('HH:mm')
      imp = if ($ev.impact -eq 'High') { 'alto' } else { 'medio' }
      cc = $ev.country; title = $ev.title
      forecast = $ev.forecast; previous = $ev.previous
      actual = $actualStr; actual_dir = $actualDir
    })
  }
  Write-Host "  Calendario ForexFactory: $($calList.Count) eventi" -ForegroundColor Gray
} catch {
  Write-Warning "ForexFactory non raggiungibile: $($_.Exception.Message)"
}

# 9. Salvataggio dashboard.json
if ($SkipCandles -and $livelliList.Count -eq 0) {
  $prevDash = Read-JsonFile (Join-Path $Root 'dashboard.json')
  if ($prevDash -and $prevDash.livelli) { $livelliList = $prevDash.livelli }
}
$dashObj = [ordered]@{
  aggiornato        = $nowIso
  sintesi           = $sintesi
  breadth           = $breadth
  chi_muove_nasdaq  = $chiMuoveNdx
  livelli           = $livelliList
  gaps              = $gapsTop
  gaps_total        = $gapCandidates.Count
  indici            = $indiciOut
  movers            = $moversOut
  news              = $fjNews
  trimestrali       = $trimSorted
  trimestrali_note  = 'calendario Yahoo/Nasdaq · aggiornato oggi'
  calendario        = $calList
}
$dashJson = $dashObj | ConvertTo-Json -Depth 7 -Compress
Write-Utf8 (Join-Path $Root 'dashboard.json') $dashJson

# 10. Sezioni AI: articoli.json ("News spiegate") e macro.json ("Macro del giorno")
$prevArti = Read-JsonFile (Join-Path $Root 'articoli.json')
$prevMacro = Read-JsonFile (Join-Path $Root 'macro.json')
$aiGenerated = $false

if (-not $SkipAI -and $geminiKey) {
  Write-Host "  Generazione analisi AI con $geminiModel..." -ForegroundColor Cyan
  $topMoversStr = ($moversOut | Where-Object { $_.kind -eq 'azione' } | Sort-Object { [Math]::Abs($_.pct) } -Descending | Select-Object -First 10 | ForEach-Object { "$($_.s) $(Fmt-ItNum $_.pct 2)% ($($_.last))" }) -join ', '
  $idxStr = ($indiciOut | ForEach-Object { "$($_.short)=$($_.last) ($($_.pct)%)" }) -join ', '
  $fjStr = ($fjNews | Select-Object -First 15 | ForEach-Object { "- $($_.t) $($_.h)" }) -join "`n"
  $calStr = ($calList | Select-Object -First 12 | ForEach-Object { "- $($_.day) $($_.time) [$($_.cc)/$($_.imp)] $($_.title) (attesa: $($_.forecast), prec: $($_.previous), actual: $($_.actual))" }) -join "`n"
  $todayItStr = ([System.TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::UtcNow, $ItTz)).ToString('ddd d MMM yyyy, HH:mm', $ItCulture)
  $todayIsoDate = ([System.TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::UtcNow, $ItTz)).ToString('yyyy-MM-dd')

  $prompt = @"
Sei un analista finanziario senior italiano per il sito "Radar Mercati".
Data e ora italiana attuale: $todayItStr.
Dati LIVE di mercato:
Indici e futures: $idxStr
Top movers Nasdaq 100: $topMoversStr
Ultime news FinancialJuice:
$fjStr
Prossimi eventi macro ForexFactory:
$calStr

Restituisci SOLO un JSON valido (senza markdown) con questa struttura esatta:
{
  "macro": {
    "etichetta": "stringa breve es. Mer 23 · Focus macro e tech",
    "titolo": "titolo principale conciso in italiano sulla giornata",
    "sintesi": "paragrafo chiaro di 4-5 frasi in italiano con i numeri reali di oggi",
    "bias": [
      { "asset": "XAUUSD", "prezzo": "prezzo live e range", "direzione": "rialzista/ribassista/neutrale · motivo breve", "supporti": ["livello1", "livello2"], "resistenze": ["livello1", "livello2"], "nota": "nota operativa breve" },
      { "asset": "NQ (Nasdaq 100)", "prezzo": "...", "direzione": "...", "supporti": ["..."], "resistenze": ["..."], "nota": "..." },
      { "asset": "ES (S&P 500)", "prezzo": "...", "direzione": "...", "supporti": ["..."], "resistenze": ["..."], "nota": "..." },
      { "asset": "DXY", "prezzo": "...", "direzione": "...", "supporti": ["..."], "resistenze": ["..."], "nota": "..." }
    ],
    "scenari": [
      {
        "titolo": "Evento o tema chiave della seduta",
        "quando": "orario IT",
        "contesto": "1 frase di contesto",
        "casi": [
          { "nome": "Scenario rialzista / caldo", "tipo": "caldo", "prob": "30%", "condizione": "...", "effetto": "..." },
          { "nome": "Scenario base / in linea", "tipo": "linea", "prob": "50%", "condizione": "...", "effetto": "..." },
          { "nome": "Scenario ribassista / freddo", "tipo": "freddo", "prob": "20%", "condizione": "...", "effetto": "..." }
        ]
      }
    ],
    "banche": [
      { "nome": "Fed", "tasso": "tasso attuale", "prossima": "data prossima riunione", "nota": "tono sintetico" },
      { "nome": "BCE", "tasso": "...", "prossima": "...", "nota": "..." },
      { "nome": "BoE", "tasso": "...", "prossima": "...", "nota": "..." },
      { "nome": "BoJ", "tasso": "...", "prossima": "...", "nota": "..." }
    ]
  },
  "articoli": [
    {
      "slug": "breve-slug-ascii",
      "breaking": true,
      "categoria": "azionario|materie|tassi|crypto|macro|review",
      "titolo": "Titolo giornalistico incisivo in italiano",
      "sottotitolo": "1 frase di sintesi con numeri",
      "testo": ["Paragrafo 1", "Paragrafo 2", "Paragrafo 3"],
      "perche": "Perché conta per chi fa trading oggi.",
      "livelli": ["NQ: ...", "ES: ..."],
      "asset": ["NQ", "ES"]
    }
  ]
}
Genera 6 articoli nelle categorie azionario, materie, tassi, crypto, macro e review basati esclusivamente sui dati e sulle news fornite sopra.
"@

  $bodyObj = @{
    contents = @(@{ parts = @(@{ text = $prompt }) })
    generationConfig = @{ responseMimeType = 'application/json'; temperature = 0.4 }
  }
  $apiUrl = "https://generativelanguage.googleapis.com/v1beta/models/${geminiModel}:generateContent?key=$([Uri]::EscapeDataString($geminiKey))"
  try {
    $aiResp = Invoke-RestMethod -Uri $apiUrl -Method Post -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes(($bodyObj | ConvertTo-Json -Depth 8 -Compress))) -TimeoutSec 45
    $rawTxt = $aiResp.candidates[0].content.parts[0].text
    $parsedAi = $rawTxt | ConvertFrom-Json

    if ($parsedAi.macro) {
      $macroOut = [ordered]@{
        data       = $todayIsoDate
        etichetta  = $parsedAi.macro.etichetta
        aggiornato = $nowIso
        titolo     = $parsedAi.macro.titolo
        sintesi    = $parsedAi.macro.sintesi
        bias       = $parsedAi.macro.bias
        scenari    = $parsedAi.macro.scenari
        news       = @($fjNews | Select-Object -First 15 | ForEach-Object { [ordered]@{ ora = $_.t; titolo = $_.h; fonte = 'FinancialJuice' } })
        banche     = $parsedAi.macro.banche
        fonti      = @(
          [ordered]@{ titolo = 'Yahoo Finance — quotazioni live'; url = 'https://finance.yahoo.com/' },
          [ordered]@{ titolo = 'FinancialJuice — feed news'; url = 'https://www.financialjuice.com/' },
          [ordered]@{ titolo = 'ForexFactory — calendario economico'; url = 'https://www.forexfactory.com/calendar' }
        )
      }
      Write-Utf8 (Join-Path $Root 'macro.json') ($macroOut | ConvertTo-Json -Depth 7 -Compress)
    }

    if ($parsedAi.articoli) {
      $newArticles = New-Object System.Collections.Generic.List[object]
      $seenIds = New-Object System.Collections.Generic.HashSet[string]
      foreach ($a in @($parsedAi.articoli)) {
        $id = "$todayIsoDate-$($a.slug)"
        [void]$seenIds.Add($id)
        $newArticles.Add([ordered]@{
          id          = $id
          t           = $nowIso
          breaking    = [bool]$a.breaking
          categoria   = $a.categoria
          titolo      = $a.titolo
          sottotitolo = $a.sottotitolo
          testo       = @($a.testo)
          perche      = $a.perche
          livelli     = @($a.livelli)
          asset       = @($a.asset)
          fonti       = @(
            [ordered]@{ titolo = 'FinancialJuice — feed live'; url = 'https://www.financialjuice.com/' },
            [ordered]@{ titolo = 'Yahoo Finance — dati di mercato'; url = 'https://finance.yahoo.com/' }
          )
        })
      }
      if ($prevArti -and $prevArti.articoli) {
        foreach ($oldA in $prevArti.articoli) {
          if (-not $seenIds.Contains($oldA.id) -and $newArticles.Count -lt 180) {
            [void]$seenIds.Add($oldA.id)
            $newArticles.Add($oldA)
          }
        }
      }
      $artiOut = [ordered]@{ aggiornato = $nowIso; articoli = $newArticles }
      Write-Utf8 (Join-Path $Root 'articoli.json') ($artiOut | ConvertTo-Json -Depth 7 -Compress)
    }
    $aiGenerated = $true
    Write-Host "  Analisi AI aggiornate con successo." -ForegroundColor Green
  } catch {
    Write-Warning "Chiamata Gemini API fallita ($($_.Exception.Message)). Uso fallback da feed live."
  }
}

# Fallback automatico senza chiave Gemini (aggiorna comunque Macro e News spiegate dai dati live!)
if (-not $aiGenerated) {
  $nq = $indiciOut | Where-Object { $_.short -eq 'NQ' } | Select-Object -First 1
  $es = $indiciOut | Where-Object { $_.short -eq 'ES' } | Select-Object -First 1
  $gc = $indiciOut | Where-Object { $_.short -eq 'GC' } | Select-Object -First 1
  $dxy = $indiciOut | Where-Object { $_.short -eq 'DXY' } | Select-Object -First 1
  $topUp = $moversOut | Where-Object { $_.kind -eq 'azione' } | Sort-Object -Property pct -Descending | Select-Object -First 1
  $topDn = $moversOut | Where-Object { $_.kind -eq 'azione' } | Sort-Object -Property pct | Select-Object -First 1
  $itNow = [System.TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::UtcNow, $ItTz)
  $todayIsoDate = $itNow.ToString('yyyy-MM-dd')
  $etLabel = $itNow.ToString('ddd d MMM', $ItCulture)

  $macroFb = [ordered]@{
    data       = $todayIsoDate
    etichetta  = "$etLabel · Riepilogo live dai mercati"
    aggiornato = $nowIso
    titolo     = "Nasdaq 100 $($nq.pct)% · S&P 500 $($es.pct)% · Oro $($gc.pct)%"
    sintesi    = "Aggiornamento automatico dai feed Yahoo Finance, FinancialJuice e ForexFactory (per l'analisi AI completa inserisci una chiave gratuita Gemini in config.json). Nasdaq future a $(Fmt-ItNum $nq.last) ($($nq.pct)%), S&P future a $(Fmt-ItNum $es.last) ($($es.pct)%), ampiezza Nasdaq 100: $ndxUp titoli in rialzo e $ndxDn in ribasso. Miglior titolo $($topUp.s) ($($topUp.pct)%), peggiore $($topDn.s) ($($topDn.pct)%)."
    bias       = @(
      [ordered]@{ asset = 'XAUUSD'; prezzo = "Future $(Fmt-ItNum $gc.last) ($($gc.pct)%)"; direzione = if ($gc.pct -ge 0) { 'rialzista · tenuta sui massimi intraday' } else { 'ribassista · pressione sui minimi intraday' }; supporti = @("$(Fmt-ItNum $gc.min)"); resistenze = @("$(Fmt-ItNum $gc.max)"); nota = 'Range intraday da Yahoo Finance.' },
      [ordered]@{ asset = 'NQ (Nasdaq 100)'; prezzo = "$(Fmt-ItNum $nq.last) ($($nq.pct)%)"; direzione = if ($nq.pct -ge 0) { 'rialzista · ampiezza positiva' } else { 'neutrale con debolezza · selettivo' }; supporti = @("$(Fmt-ItNum $nq.min)"); resistenze = @("$(Fmt-ItNum $nq.max)"); nota = "Leader: $($topUp.s) ($($topUp.pct)%)." },
      [ordered]@{ asset = 'ES (S&P 500)'; prezzo = "$(Fmt-ItNum $es.last) ($($es.pct)%)"; direzione = if ($es.pct -ge 0) { 'rialzista · flusso costruttivo' } else { 'neutrale · consolidamento' }; supporti = @("$(Fmt-ItNum $es.min)"); resistenze = @("$(Fmt-ItNum $es.max)"); nota = 'Livelli intraday da future CME.' },
      [ordered]@{ asset = 'DXY'; prezzo = "$(Fmt-ItNum $dxy.last) ($($dxy.pct)%)"; direzione = if ($dxy.pct -ge 0) { 'forte · supporto su dollaro' } else { 'debole · favorisce asset di rischio' }; supporti = @("$(Fmt-ItNum $dxy.min)"); resistenze = @("$(Fmt-ItNum $dxy.max)"); nota = 'Indice dollaro USA.' }
    )
    scenari    = @(
      [ordered]@{
        titolo = 'Movimento principale della seduta'
        quando = '15:30–22:00 IT'
        contesto = 'Monitoraggio dei livelli intraday e delle news in tempo reale.'
        casi = @(
          [ordered]@{ nome = 'Estensione rialzista'; tipo = 'caldo'; prob = '35%'; condizione = "Rottura sopra $(Fmt-ItNum $nq.max) su NQ"; effetto = 'Continua la pressione in acquisto sui semiconduttori e big tech.' },
          [ordered]@{ nome = 'Bilanciamento nel range'; tipo = 'linea'; prob = '40%'; condizione = "Prezzo compreso tra $(Fmt-ItNum $nq.min) e $(Fmt-ItNum $nq.max)"; effetto = 'Rotazione settoriale senza direzionalità marcata.' },
          [ordered]@{ nome = 'Ritracciamento sotto i minimi'; tipo = 'freddo'; prob = '25%'; condizione = "Perdita di $(Fmt-ItNum $nq.min) su NQ"; effetto = 'Test delle vettoriali PVSRA inferiori e aumento del VIX.' }
        )
      }
    )
    news       = @($fjNews | Select-Object -First 15 | ForEach-Object { [ordered]@{ ora = $_.t; titolo = $_.h; fonte = 'FinancialJuice' } })
    banche     = @(
      [ordered]@{ nome = 'Fed'; tasso = 'Monitoraggio FOMC'; prossima = 'Prossima riunione FOMC'; nota = 'Dati inflazione e lavoro USA.' },
      [ordered]@{ nome = 'BCE'; tasso = 'Area Euro'; prossima = 'Prossimo consiglio BCE'; nota = 'Inflazione e crescita europea.' },
      [ordered]@{ nome = 'BoE'; tasso = 'Regno Unito'; prossima = 'Prossimo MPC'; nota = 'Politica monetaria UK.' },
      [ordered]@{ nome = 'BoJ'; tasso = 'Giappone'; prossima = 'Prossima riunione BoJ'; nota = 'Controllo rendimenti e yen.' }
    )
    fonti      = @(
      [ordered]@{ titolo = 'Yahoo Finance — quotazioni live'; url = 'https://finance.yahoo.com/' },
      [ordered]@{ titolo = 'FinancialJuice — feed news'; url = 'https://www.financialjuice.com/' },
      [ordered]@{ titolo = 'ForexFactory — calendario economico'; url = 'https://www.forexfactory.com/calendar' }
    )
  }
  Write-Utf8 (Join-Path $Root 'macro.json') ($macroFb | ConvertTo-Json -Depth 7 -Compress)

  $fbArticles = New-Object System.Collections.Generic.List[object]
  $cats = @('macro', 'azionario', 'materie', 'tassi', 'crypto', 'review')
  $idxCat = 0
  foreach ($n in ($fjNews | Select-Object -First 6)) {
    $cat = $cats[$idxCat % $cats.Count]
    $idxCat++
    $fbArticles.Add([ordered]@{
      id          = "$todayIsoDate-fj-$idxCat"
      t           = $nowIso
      breaking    = ($idxCat -eq 1)
      categoria   = $cat
      titolo      = $n.h
      sottotitolo = "Aggiornamento live delle $($n.t) da FinancialJuice con focus su NQ ($(Fmt-ItNum $nq.last)) ed ES ($(Fmt-ItNum $es.last))."
      testo       = @(
        "Notizia rilevata alle $($n.t) (ora italiana): $($n.h).",
        "Al momento dell'aggiornamento il Nasdaq 100 future scambia a $(Fmt-ItNum $nq.last) ($($nq.pct)%), l'S&P 500 future a $(Fmt-ItNum $es.last) ($($es.pct)%) e l'oro future a $(Fmt-ItNum $gc.last) ($($gc.pct)%).",
        "Per approfondimenti generati dall'AI in italiano, aggiungi una chiave gratuita Gemini API nel file config.json."
      )
      perche      = "Impatto potenziale su volatilità intraday e flussi sugli indici USA."
      livelli     = @("NQ: $(Fmt-ItNum $nq.max) sopra, $(Fmt-ItNum $nq.min) sotto", "ES: $(Fmt-ItNum $es.max) sopra, $(Fmt-ItNum $es.min) sotto")
      asset       = @('NQ', 'ES')
      fonti       = @([ordered]@{ titolo = 'FinancialJuice'; url = if ($n.url) { $n.url } else { 'https://www.financialjuice.com/' } })
    })
  }
  if ($prevArti -and $prevArti.articoli) {
    $seen = New-Object System.Collections.Generic.HashSet[string]
    foreach ($na in $fbArticles) { [void]$seen.Add($na.id) }
    foreach ($oa in $prevArti.articoli) {
      if (-not $seen.Contains($oa.id) -and $fbArticles.Count -lt 180) {
        [void]$seen.Add($oa.id)
        $fbArticles.Add($oa)
      }
    }
  }
  Write-Utf8 (Join-Path $Root 'articoli.json') (([ordered]@{ aggiornato = $nowIso; articoli = $fbArticles }) | ConvertTo-Json -Depth 7 -Compress)
}

# 11. Bundle JS per compatibilità anche con apertura diretta file://
$artiRaw = [System.IO.File]::ReadAllText((Join-Path $Root 'articoli.json'), $Utf8NoBom)
$macroRaw = [System.IO.File]::ReadAllText((Join-Path $Root 'macro.json'), $Utf8NoBom)
$bundleTxt = "window.__RADAR_DASH__=$dashJson;`nwindow.__RADAR_HEAT__=$heatJson;`nwindow.__RADAR_ARTI__=$artiRaw;`nwindow.__RADAR_MACRO__=$macroRaw;"
Write-Utf8 (Join-Path $Root 'data_bundle.js') $bundleTxt

Write-Host "[Radar Mercati] Completato! Dati salvati in $Root" -ForegroundColor Green
