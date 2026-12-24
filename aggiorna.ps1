param(
  [switch]$SkipCandles,
  [switch]$SkipAI,
  [string]$RootDir = '',
  [string[]]$SimulateFailureSource = @()
)

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = if ($RootDir) { $RootDir } else { $ScriptDir }
. (Join-Path $ScriptDir 'lib\market-math.ps1')

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$Inv = [System.Globalization.CultureInfo]::InvariantCulture
$ItCulture = [System.Globalization.CultureInfo]::GetCultureInfo('it-IT')

Add-Type -TypeDefinition @"
using System;
using System.Net;
public class TimeoutWebClient : WebClient {
  public int TimeoutMs { get; set; }
  public TimeoutWebClient(int timeoutMs = 12000) { this.TimeoutMs = timeoutMs; }
  protected override WebRequest GetWebRequest(Uri address) {
    WebRequest req = base.GetWebRequest(address);
    if (req != null) { req.Timeout = this.TimeoutMs; }
    return req;
  }
}
"@ -ErrorAction SilentlyContinue | Out-Null

function Write-AtomicUtf8([string]$Path, [string]$Text) {
  $dir = Split-Path -Parent $Path
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $tmp = "$Path.tmp.$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
  [System.IO.File]::WriteAllText($tmp, $Text, $Utf8NoBom)
  if (Test-Path $Path) {
    [System.IO.File]::Delete($Path)
  }
  [System.IO.File]::Move($tmp, $Path)
}

function Get-NormalizedJsonFingerprint([string]$JsonText) {
  if (-not $JsonText) { return '' }
  $s = $JsonText -replace '"aggiornato"\s*:\s*"[^"]*"', '"aggiornato":""'
  $s = $s -replace '"last_success_iso"\s*:\s*"[^"]*"', '"last_success_iso":""'
  $s = $s -replace '"last_attempt_iso"\s*:\s*"[^"]*"', '"last_attempt_iso":""'
  return $s
}

function Write-JsonIfChanged([string]$Path, [string]$NewJson) {
  if (Test-Path $Path) {
    try {
      $oldJson = [System.IO.File]::ReadAllText($Path, $Utf8NoBom)
      if ((Get-NormalizedJsonFingerprint $oldJson) -eq (Get-NormalizedJsonFingerprint $NewJson)) {
        return $false
      }
    } catch {}
  }
  Write-AtomicUtf8 $Path $NewJson
  return $true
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
  return Convert-UnixToIt $unixSec
}

function Fmt-ItNum([double]$v, [int]$dec = 2) {
  return $v.ToString("N$dec", $ItCulture)
}

function Translate-EnToIt([string]$text) {
  if (-not $text) { return $text }
  try {
    $prot = Protect-FinancialAcronyms $text
    $u = "https://translate.googleapis.com/translate_a/single?client=gtx&sl=en&tl=it&dt=t&q=$([Uri]::EscapeDataString($prot.masked))"
    $wc = New-Object TimeoutWebClient(10000)
    $wc.Encoding = [System.Text.Encoding]::UTF8
    $wc.Headers.Add('User-Agent', 'Mozilla/5.0')
    $raw = $wc.DownloadString($u)
    $wc.Dispose()
    $parsed = $raw | ConvertFrom-Json
    $joined = (($parsed[0] | ForEach-Object { $_[0] }) -join '')
    return (Restore-AndApplyGlossaryIt -Translated $joined -Tokens $prot.tokens)
  } catch {
    return (Restore-AndApplyGlossaryIt -Translated $text -Tokens @{})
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

function Test-SimulatedFailure([string]$SourceName) {
  return ($SimulateFailureSource -contains $SourceName)
}

function Invoke-RadarGemini {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]
    [string]$Prompt,
    [string]$Model = "gemini-3.8-flash",
    [string]$FallbackModel = "gemini-3.5-flash-lite",
    [string]$ApiKey = $env:GEMINI_API_KEY,
    [int]$TimeoutSec = 40
  )

  if ([string]::IsNullOrWhiteSpace($ApiKey)) {
    Write-Host "::warning::Gemini fallback attivo: variabile GEMINI_API_KEY mancante"
    return $null
  }

  $primary = if (-not [string]::IsNullOrWhiteSpace($env:GEMINI_MODEL)) {
    $env:GEMINI_MODEL.Trim()
  } elseif (-not [string]::IsNullOrWhiteSpace($Model)) {
    $Model.Trim()
  } else {
    "gemini-3.8-flash"
  }

  $candidates = @($primary, $FallbackModel.Trim()) |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
    Select-Object -Unique

  $payload = @{
    contents = @(
      @{
        parts = @(
          @{ text = $Prompt }
        )
      }
    )
    generationConfig = @{
      responseMimeType = "application/json"
      temperature      = 0.35
    }
  } | ConvertTo-Json -Depth 6 -Compress

  $payloadBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)

  foreach ($m in $candidates) {
    $uri = "https://generativelanguage.googleapis.com/v1beta/models/${m}:generateContent"
    try {
      $res = Invoke-RestMethod `
        -Method Post `
        -Uri $uri `
        -Headers @{ "x-goog-api-key" = $ApiKey } `
        -ContentType "application/json; charset=utf-8" `
        -Body $payloadBytes `
        -TimeoutSec $TimeoutSec

      if (-not $res.candidates -or $res.candidates.Count -eq 0 -or -not $res.candidates[0].content.parts) {
        $reason = if ($res.promptFeedback.blockReason) { $res.promptFeedback.blockReason } else { "risposta vuota" }
        Write-Host "::warning::Gemini ($m) senza testo utile: $reason"
        continue
      }

      # Filtra eventuali blocchi thought generati da modelli con thinking: true
      $parts = $res.candidates[0].content.parts
      $text = ($parts |
        Where-Object { $_.thought -ne $true -and -not [string]::IsNullOrEmpty($_.text) } |
        ForEach-Object { $_.text }) -join ""

      $text = $text.Trim() -replace '^```(?:json)?\s*', '' -replace '\s*```$', ''
      if ([string]::IsNullOrWhiteSpace($text)) {
        Write-Host "::warning::Gemini ($m) ha restituito solo blocchi thought o testo vuoto"
        continue
      }

      $parsed = $text | ConvertFrom-Json -ErrorAction Stop
      return [PSCustomObject]@{
        Data  = $parsed
        Model = $m
      }
    }
    catch {
      $status = 0
      if ($_.Exception.Response) {
        try { $status = [int]$_.Exception.Response.StatusCode } catch {}
      }
      $detail = if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
        $_.ErrorDetails.Message
      } else {
        $_.Exception.Message
      }
      Write-Host "::warning::Gemini ($m) errore HTTP ${status}: $detail"

      # Errore di autenticazione/permessi: inutile ritentare sul modello di fallback
      if ($status -eq 401 -or $status -eq 403) {
        break
      }
    }
  }

  Write-Host "::warning::Gemini fallback attivo: nessun modello ha restituito JSON valido"
  return $null
}

Write-Host "[Radar Mercati] Avvio aggiornamento $(Get-Date -Format 'dd/MM/yyyy HH:mm:ss')..." -ForegroundColor Cyan

# Stato precedente per resilienza e stale tracking
$nowIso = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
$prevStatus = Read-JsonFile (Join-Path $Root 'status.json')
$prevDash = Read-JsonFile (Join-Path $Root 'dashboard.json')
$prevHeat = Read-JsonFile (Join-Path $Root 'heatmap.json')
$prevArti = Read-JsonFile (Join-Path $Root 'articoli.json')
$prevMacro = Read-JsonFile (Join-Path $Root 'macro.json')

$sourceStatus = [ordered]@{}
foreach ($srcKey in @('yahoo_quotes', 'yahoo_charts', 'qqq_weights', 'financialjuice', 'forexfactory', 'gemini_ai')) {
  $oldS = if ($prevStatus -and $prevStatus.sources -and $prevStatus.sources.$srcKey) { $prevStatus.sources.$srcKey } else { $null }
  $sourceStatus[$srcKey] = [ordered]@{
    status           = if ($oldS -and $oldS.status) { $oldS.status } else { 'stale' }
    last_success_iso = if ($oldS -and $oldS.last_success_iso) { $oldS.last_success_iso } else { $null }
    last_attempt_iso = $nowIso
    error_summary    = $null
  }
}

function Mark-SourceOk([string]$k) {
  $sourceStatus[$k].status = 'ok'
  $sourceStatus[$k].last_success_iso = $nowIso
  $sourceStatus[$k].last_attempt_iso = $nowIso
  $sourceStatus[$k].error_summary = $null
}

function Mark-SourceFailure([string]$k, [string]$err, [bool]$hasPrevious) {
  $sourceStatus[$k].status = if ($hasPrevious) { 'stale' } else { 'error' }
  $sourceStatus[$k].last_attempt_iso = $nowIso
  $sourceStatus[$k].error_summary = $err
  Write-Host "::warning::Sorgente $k in stato $($sourceStatus[$k].status): $err"
}

$script:AnyDataChanged = $false

# 1. Configurazione e universo simboli (chiave Gemini SOLO da $env:GEMINI_API_KEY)
$cfg = Read-JsonFile (Join-Path $Root 'config.json')
$geminiKey = if ($env:GEMINI_API_KEY) { $env:GEMINI_API_KEY.Trim() } else { '' }
$geminiModel = if ($env:GEMINI_MODEL -and $env:GEMINI_MODEL.Trim()) {
  $env:GEMINI_MODEL.Trim()
} elseif ($cfg -and $cfg.gemini_model) {
  $cfg.gemini_model
} else {
  'gemini-3.8-flash'
}
$geminiFallbackModel = if ($cfg -and $cfg.gemini_fallback_model) { $cfg.gemini_fallback_model } else { 'gemini-3.5-flash-lite' }
$brinksK = @{ 'NQ=F' = 0.035; 'ES=F' = 0.035 }
if ($cfg -and $cfg.brinks_adr_k) {
  if ($cfg.brinks_adr_k.'NQ=F') { $brinksK['NQ=F'] = [double]$cfg.brinks_adr_k.'NQ=F' }
  if ($cfg.brinks_adr_k.'ES=F') { $brinksK['ES=F'] = [double]$cfg.brinks_adr_k.'ES=F' }
}

$universo = @(Read-JsonFile (Join-Path $Root 'universo.json'))
if (-not $universo -or $universo.Count -eq 0) {
  $universo = @(Read-JsonFile (Join-Path $ScriptDir 'universo.json'))
}
if (-not $universo -or $universo.Count -eq 0) {
  throw "universo.json non trovato o vuoto."
}

# 2. Yahoo Finance Session + Crumb
$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
$headers = @{ 'User-Agent' = $ua }
$sess = New-Object Microsoft.PowerShell.Commands.WebRequestSession
$crumb = ''
if (-not (Test-SimulatedFailure 'yahoo_quotes')) {
  try { Invoke-WebRequest -Uri 'https://fc.yahoo.com' -WebSession $sess -Headers $headers -UseBasicParsing -TimeoutSec 10 -ErrorAction SilentlyContinue | Out-Null } catch {}
  try {
    $crumb = (Invoke-WebRequest -Uri 'https://query1.finance.yahoo.com/v1/test/getcrumb' -WebSession $sess -Headers $headers -UseBasicParsing -TimeoutSec 10).Content.Trim()
  } catch {
    Write-Warning "Impossibile ottenere crumb Yahoo Finance: $($_.Exception.Message)"
  }
}

# 3. Quote batch Yahoo Finance (514 titoli + 8 indici/futures incluso ^TNX US10Y)
$indexMeta = @(
  @{ sym = 'NQ=F'; short = 'NQ'; name = 'Nasdaq 100 future' },
  @{ sym = 'ES=F'; short = 'ES'; name = 'S&P 500 future' },
  @{ sym = 'GC=F'; short = 'GC'; name = 'Oro future' },
  @{ sym = '^NDX'; short = 'NDX'; name = 'Nasdaq 100' },
  @{ sym = '^GSPC'; short = 'SPX'; name = 'S&P 500' },
  @{ sym = '^VIX'; short = 'VIX'; name = 'VIX volatilità' },
  @{ sym = '^TNX'; short = 'US10Y'; name = 'Treasury 10Y USA' },
  @{ sym = 'DX-Y.NYB'; short = 'DXY'; name = 'Dollaro DXY' }
)

$allYahooSyms = New-Object System.Collections.Generic.List[string]
foreach ($im in $indexMeta) { $allYahooSyms.Add($im.sym) }
foreach ($u in $universo) {
  $ys = To-YahooSym $u.s
  if (-not $allYahooSyms.Contains($ys)) { $allYahooSyms.Add($ys) }
}

$quotes = @{}
try {
  if (Test-SimulatedFailure 'yahoo_quotes') { throw 'Simulato timeout/errore yahoo_quotes' }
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
  if ($quotes.Count -lt 50) { throw "Numero quote insufficiente ($($quotes.Count))" }
  Mark-SourceOk 'yahoo_quotes'
  Write-Host "  Quote scaricate: $($quotes.Count) simboli" -ForegroundColor Gray
} catch {
  $errMsg = $_.Exception.Message
  Write-Warning "yahoo_quotes fallito: $errMsg"
  Mark-SourceFailure 'yahoo_quotes' $errMsg ($null -ne $prevHeat -and $prevHeat.items.Count -gt 0)
}

# 4. Costruzione heatmap.json (solo se yahoo_quotes ha restituito dati validi; altrimenti conserva snapshot precedente)
$prevHeatMap = @{}
if ($prevHeat -and $prevHeat.items) {
  foreach ($pi in $prevHeat.items) { $prevHeatMap[$pi.s] = $pi }
}

$heatItems = New-Object System.Collections.Generic.List[object]
if ($sourceStatus['yahoo_quotes'].status -eq 'ok') {
  foreach ($u in $universo) {
    $ys = To-YahooSym $u.s
    $q = $quotes[$ys]
    $old = $prevHeatMap[$u.s]
    $last = if ($q -and $null -ne $q.regularMarketPrice) { [Math]::Round([double]$q.regularMarketPrice, 2) } elseif ($old) { [double]$old.l } else { 0 }
    $pct = if ($q -and $null -ne $q.regularMarketChangePercent) { [Math]::Round([double]$q.regularMarketChangePercent, 2) } elseif ($old) { [double]$old.p } else { 0 }
    $cap = if ($q -and $q.marketCap -gt 0) { [long]$q.marketCap } elseif ($old -and $old.c -gt 0) { [long]$old.c } else { 10000000000 }
    if ($last -le 0) { continue }
    $obj = [ordered]@{
      s = $u.s; n = $u.n; i = $u.i; g = $u.g; d = $u.d
      l = $last; p = $pct; c = $cap
    }
    if ($u.t) { $obj['t'] = $u.t }
    $heatItems.Add(([PSCustomObject]$obj))
  }
  if ($heatItems.Count -ge 400) {
    $heatmapObj = [ordered]@{
      aggiornato = $nowIso
      fonte      = "Yahoo Finance, azioni dall'ultimo bilancio trimestrale"
      items      = $heatItems
    }
    $heatJson = $heatmapObj | ConvertTo-Json -Depth 5 -Compress
    if (Write-JsonIfChanged (Join-Path $Root 'heatmap.json') $heatJson) { $script:AnyDataChanged = $true }
  }
} elseif ($prevHeat -and $prevHeat.items) {
  foreach ($pi in $prevHeat.items) { $heatItems.Add($pi) }
  $heatJson = ($prevHeat | ConvertTo-Json -Depth 5 -Compress)
}
if (-not $heatJson -and (Test-Path (Join-Path $Root 'heatmap.json'))) {
  $heatJson = [System.IO.File]::ReadAllText((Join-Path $Root 'heatmap.json'), $Utf8NoBom)
}

# 4b. Pesi reali Nasdaq-100 da QQQ (cache 24h in ndx_weights.json)
$weightsPath = Join-Path $Root 'ndx_weights.json'
$cachedWeights = Read-JsonFile $weightsPath
$realWeights = @{}
$needWeightRefresh = $true
if ($cachedWeights -and $cachedWeights.updated_iso -and $cachedWeights.weights) {
  try {
    $ageHours = ([DateTime]::UtcNow - [DateTime]::Parse($cachedWeights.updated_iso).ToUniversalTime()).TotalHours
    if ($ageHours -lt 24) { $needWeightRefresh = $false }
  } catch {}
}

if ($needWeightRefresh) {
  try {
    if (Test-SimulatedFailure 'qqq_weights') { throw 'Simulato errore qqq_weights' }
    $rawW = [ordered]@{}
    try {
      $ndxHtml = (Invoke-WebRequest -Uri 'https://stockanalysis.com/list/nasdaq-100-stocks/' -Headers $headers -UseBasicParsing -TimeoutSec 12).Content
      $msFull = [regex]::Matches($ndxHtml, '<tr[^>]*>.*?<a href="/stocks/[^"]+">([A-Z0-9.\-]+)</a>.*?<td[^>]*>[^<]+</td>.*?<td[^>]*>([0-9]+\.[0-9]+)%</td>', [System.Text.RegularExpressions.RegexOptions]::Singleline)
      foreach ($m in $msFull) {
        $tk = $m.Groups[1].Value.ToUpperInvariant()
        $wt = [double]::Parse($m.Groups[2].Value, $Inv)
        if ($wt -gt 0 -and -not $rawW.Contains($tk)) { $rawW[$tk] = $wt }
      }
    } catch {}

    if ($rawW.Count -lt 30) {
      $saHtml = (Invoke-WebRequest -Uri 'https://stockanalysis.com/etf/qqq/holdings/' -Headers $headers -UseBasicParsing -TimeoutSec 12).Content
      $ms = [regex]::Matches($saHtml, '<a href="/stocks/[^"]+">([A-Z0-9.\-]+)</a>.*?<td[^>]*>([0-9]+\.[0-9]+)%</td>', [System.Text.RegularExpressions.RegexOptions]::Singleline)
      foreach ($m in $ms) {
        $tk = $m.Groups[1].Value.ToUpperInvariant()
        $wt = [double]::Parse($m.Groups[2].Value, $Inv)
        if ($wt -gt 0 -and -not $rawW.Contains($tk)) { $rawW[$tk] = $wt }
      }
    }

    if ($rawW.Count -ge 15) {
      $uSymSet = New-Object 'System.Collections.Generic.HashSet[string]'
      foreach ($uItem in $universo) {
        if ($uItem.i -eq 'N' -or $uItem.i -eq 'SN') { [void]$uSymSet.Add($uItem.s.ToUpperInvariant()) }
      }
      $shareAliases = @{ 'GOOG' = 'GOOGL'; 'FOX' = 'FOXA'; 'NWS' = 'NWSA' }
      $tmpW = Merge-ShareClassWeights -RawWeights $rawW -UniverseItems $universo
      foreach ($k in $tmpW.Keys) {
        $wt = [double]$tmpW[$k]
        if ($wt -gt 0.05 -and (-not $uSymSet.Contains($k)) -and (-not ($shareAliases.ContainsKey($k) -and $uSymSet.Contains($shareAliases[$k])))) {
          Write-Host "::warning::Ticker QQQ/NDX con peso $wt% assente dall'universo N/SN: $k"
        }
        $realWeights[$k] = $wt
      }
      $wObj = [ordered]@{ updated_iso = $nowIso; source = 'qqq'; count = $realWeights.Count; weights = $tmpW }
      Write-AtomicUtf8 $weightsPath ($wObj | ConvertTo-Json -Depth 4 -Compress)
      Mark-SourceOk 'qqq_weights'
      Write-Host "  Pesi QQQ/NDX aggiornati: $($realWeights.Count) titoli (accorpate dual-class)" -ForegroundColor Gray
    } else {
      throw "Estratti solo $($rawW.Count) pesi QQQ/NDX"
    }
  } catch {
    Write-Warning "qqq_weights fallback: $($_.Exception.Message)"
    if ($cachedWeights -and $cachedWeights.weights) {
      foreach ($prop in $cachedWeights.weights.PSObject.Properties) { $realWeights[$prop.Name] = [double]$prop.Value }
      Mark-SourceFailure 'qqq_weights' $_.Exception.Message $true
    } else {
      Mark-SourceFailure 'qqq_weights' $_.Exception.Message $false
    }
  }
} else {
  foreach ($prop in $cachedWeights.weights.PSObject.Properties) { $realWeights[$prop.Name] = [double]$prop.Value }
  Mark-SourceOk 'qqq_weights'
}

# 5. Candele intraday (5m 5d), 1m (NQ=F, ES=F, GC=F) e giornaliere (1d 1y) in parallelo
$chartSyms = New-Object System.Collections.Generic.List[string]
foreach ($im in $indexMeta) { $chartSyms.Add($im.sym) }
foreach ($u in $universo) {
  if ($u.i -eq 'N' -or $u.i -eq 'SN') {
    if (-not $chartSyms.Contains($u.s)) { $chartSyms.Add($u.s) }
  }
}

$pvsraSignals = @{}
$livelliList = New-Object System.Collections.Generic.List[object]

function Fetch-YahooChartsParallel([string[]]$Symbols, [string]$Interval, [string]$Range) {
  $pool = [RunspaceFactory]::CreateRunspacePool(1, 12)
  $pool.Open()
  $jobs = New-Object System.Collections.Generic.List[object]
  $sb = {
    param($sym, $ySym, $interval, $range, $ua)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $wc = New-Object TimeoutWebClient(15000)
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
    $vol = if ($null -ne $v -and -not [double]::IsNaN([double]$v) -and [double]$v -ge 0) { [long]$v } else { 0L }
    $bars.Add(@($off, [Math]::Round([double]$o, 2), [Math]::Round([double]$h, 2), [Math]::Round([double]$l, 2), [Math]::Round([double]$c, 2), $vol))
  }
  if ($bars.Count -eq 0) { return $null }
  return [ordered]@{ t0 = $t0; b = $bars }
}

if (-not $SkipCandles) {
  try {
    if (Test-SimulatedFailure 'yahoo_charts') { throw 'Simulato errore yahoo_charts' }
    Write-Host "  Scaricamento candele intraday 5m ($($chartSyms.Count) simboli)..." -ForegroundColor Gray
    $raw5m = Fetch-YahooChartsParallel $chartSyms.ToArray() '5m' '5d'
    if ($raw5m.Count -lt 10) { throw "Troppe poche serie 5m ($($raw5m.Count))" }

    $pvMap = [ordered]@{}
    foreach ($s in $chartSyms) {
      if ($raw5m.ContainsKey($s)) {
        $cb = Compress-Bars $raw5m[$s] $false
        if ($cb) {
          $pvMap[$s] = $cb
          $bList = $cb.b
          if ($bList.Count -ge 12) {
            $idx = $bList.Count - 2
            $cur = $bList[$idx]
            $curVol = [double]$cur[5]
            if ($curVol -gt 0) {
              $validVols = New-Object System.Collections.Generic.List[double]
              for ($k = $idx - 1; $k -ge 0 -and $validVols.Count -lt 10; $k--) {
                $vv = [double]$bList[$k][5]
                if ($vv -gt 0) { $validVols.Add($vv) }
              }
              if ($validVols.Count -ge 5) {
                $vAvg = ($validVols | Measure-Object -Average).Average
                if ($vAvg -gt 0) {
                  $rat = $curVol / $vAvg
                  if ($rat -ge 1.5) {
                    $pvsraSignals[$s] = @{
                      pv = if ($rat -ge 2.0) { 200 } else { 150 }
                      dir = if ([double]$cur[4] -ge [double]$cur[1]) { 'up' } else { 'dn' }
                      ratio = [Math]::Round($rat, 2)
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    $pvObj = [ordered]@{ aggiornato = $nowIso; feed_source = 'Yahoo Finance'; s = $pvMap }
    $pvJson = $pvObj | ConvertTo-Json -Depth 5 -Compress
    if (Write-JsonIfChanged (Join-Path $Root 'pv.json') $pvJson) {
      $script:AnyDataChanged = $true
      Write-AtomicUtf8 (Join-Path $Root 'pv_bundle.js') "window.__RADAR_PV__=$pvJson;"
    }

    Write-Host "  Scaricamento candele 1m (NQ=F, ES=F, GC=F)..." -ForegroundColor Gray
    $raw1m = Fetch-YahooChartsParallel @('NQ=F', 'ES=F', 'GC=F') '1m' '1d'
    $pv1mMap = [ordered]@{}
    foreach ($s in @('NQ=F', 'ES=F', 'GC=F')) {
      if ($raw1m.ContainsKey($s)) {
        $cb = Compress-Bars $raw1m[$s] $false
        if ($cb) { $pv1mMap[$s] = $cb }
      }
    }
    if ($pv1mMap.Count -gt 0) {
      $pv1mObj = [ordered]@{ aggiornato = $nowIso; feed_source = 'Yahoo Finance'; s = $pv1mMap }
      $pv1mJson = $pv1mObj | ConvertTo-Json -Depth 5 -Compress
      if (Write-JsonIfChanged (Join-Path $Root 'pv1m.json') $pv1mJson) {
        $script:AnyDataChanged = $true
        Write-AtomicUtf8 (Join-Path $Root 'pv1m_bundle.js') "window.__RADAR_PV1M__=$pv1mJson;"
      }
    }

    Write-Host "  Scaricamento candele giornaliere 1G ($($chartSyms.Count) simboli)..." -ForegroundColor Gray
    $raw1d = Fetch-YahooChartsParallel $chartSyms.ToArray() '1d' '1y'
    $pvdMap = [ordered]@{}
    foreach ($s in $chartSyms) {
      if ($raw1d.ContainsKey($s)) {
        $cb = Compress-Bars $raw1d[$s] $true
        if ($cb) { $pvdMap[$s] = $cb }
      }
    }
    if ($pvdMap.Count -ge 10) {
      $pvdObj = [ordered]@{ aggiornato = $nowIso; feed_source = 'Yahoo Finance'; s = $pvdMap }
      $pvdJson = $pvdObj | ConvertTo-Json -Depth 5 -Compress
      if (Write-JsonIfChanged (Join-Path $Root 'pvd.json') $pvdJson) {
        $script:AnyDataChanged = $true
        Write-AtomicUtf8 (Join-Path $Root 'pvd_bundle.js') "window.__RADAR_PVD__=$pvdJson;"
      }
    }

    # Livelli chiave NQ=F e ES=F (America/New_York canonico + ADR14 + Brinks k*ADR14 + Vettoriali 200%)
    foreach ($spec in @(@{ sym = 'NQ=F'; title = 'NQ · Nasdaq 100 future' }, @{ sym = 'ES=F'; title = 'ES · S&P 500 future' })) {
      $sym = $spec.sym
      if (-not $pvMap.Contains($sym)) { continue }
      $bars = Build-NormalizedBars $pvMap[$sym]
      $adr14 = 0.0
      if ($pvdMap.Contains($sym) -and $pvdMap[$sym].b.Count -ge 15) {
        $db = $pvdMap[$sym].b
        $startIdx = [Math]::Max(0, $db.Count - 15)
        $ranges = New-Object System.Collections.Generic.List[double]
        for ($k = $startIdx; $k -lt $db.Count - 1; $k++) { $ranges.Add([double]$db[$k][2] - [double]$db[$k][3]) }
        $adr14 = ($ranges | Measure-Object -Average).Average
      }
      $lp = 0.0
      if ($quotes.ContainsKey($sym) -and $null -ne $quotes[$sym].regularMarketPrice) {
        $lp = [double]$quotes[$sym].regularMarketPrice
      }
      $kVal = if ($brinksK.ContainsKey($sym)) { [double]$brinksK[$sym] } else { 0.035 }
      $lvRes = Get-KeyLevelsAndBrinks -Bars $bars -Sym $sym -Title $spec.title -LastPrice $lp -Adr14 $adr14 -BrinksAdrK $kVal -TickSize 0.25
      if ($lvRes) { $livelliList.Add($lvRes) }
    }
    Mark-SourceOk 'yahoo_charts'
  } catch {
    Write-Warning "yahoo_charts fallito: $($_.Exception.Message)"
    Mark-SourceFailure 'yahoo_charts' $_.Exception.Message (Test-Path (Join-Path $Root 'pv.json'))
    if ($prevDash -and $prevDash.livelli) { $livelliList = $prevDash.livelli }
  }
} else {
  if (Test-Path (Join-Path $Root 'pv.json')) { Mark-SourceOk 'yahoo_charts' }
  if ($prevDash -and $prevDash.livelli) { $livelliList = $prevDash.livelli }
}

# 6. Sintesi, breadth, chi_muove_nasdaq, gaps, indici, movers, trimestrali
if ($sourceStatus['yahoo_quotes'].status -eq 'ok') {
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

  $ndxLevel = if ($quotes.ContainsKey('^NDX') -and $quotes['^NDX'].regularMarketPrice) { [double]$quotes['^NDX'].regularMarketPrice } else { 27500.0 }
  $chiMuoveNdx = Get-NasdaqContributions -NdxItems $ndxItems -NdxLevel $ndxLevel -RealWeights $realWeights

  $gapCandidates = New-Object System.Collections.Generic.List[object]
  foreach ($it in $heatItems) {
    $q = $quotes[(To-YahooSym $it.s)]
    if (-not $q) { continue }
    $prev = $q.regularMarketPreviousClose; $open = $q.regularMarketOpen; $last = $q.regularMarketPrice
    $dayLow = if ($null -ne $q.regularMarketDayLow) { [double]$q.regularMarketDayLow } else { 0.0 }
    $dayHigh = if ($null -ne $q.regularMarketDayHigh) { [double]$q.regularMarketDayHigh } else { 0.0 }
    if ($null -eq $prev -or $null -eq $open -or $null -eq $last -or $prev -le 0) { continue }
    $gapPct = (($open - $prev) / $prev) * 100.0
    if ([Math]::Abs($gapPct) -lt 0.3) { continue }
    $gf = Get-GapFill -Prev ([double]$prev) -Open ([double]$open) -DayLow $dayLow -DayHigh $dayHigh -Last ([double]$last)
    $gapCandidates.Add([ordered]@{
      s = $it.s; open = [Math]::Round([double]$open, 2); prev = [Math]::Round([double]$prev, 2)
      last = [Math]::Round([double]$last, 2); gap = [Math]::Round($gapPct, 2); fill = $gf.fill; closed = $gf.closed
    })
  }
  $gapsTop = @($gapCandidates | Sort-Object { [Math]::Abs($_.gap) } -Descending | Select-Object -First 20)
  $gapsTotal = $gapCandidates.Count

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

  $nowUnixVol = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $moversOut = New-Object System.Collections.Generic.List[object]
  foreach ($it in $ndxItems) {
    $q = $quotes[(To-YahooSym $it.s)]
    $volx = 0.0
    if ($q -and $q.regularMarketVolume -gt 0 -and $q.averageDailyVolume10Day -gt 0) {
      $volx = Get-SessionRvol -CurrentVol ([double]$q.regularMarketVolume) -AvgDailyVol ([double]$q.averageDailyVolume10Day) -UnixSec $nowUnixVol
    }
    $sig = $pvsraSignals[$it.s]
    $moversOut.Add(([PSCustomObject][ordered]@{
      s = $it.s; n = $it.n; kind = 'azione'
      sec = $it.g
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
} elseif ($prevDash) {
  $sintesi = $prevDash.sintesi
  $breadth = $prevDash.breadth
  $chiMuoveNdx = $prevDash.chi_muove_nasdaq
  $gapsTop = $prevDash.gaps
  $gapsTotal = $prevDash.gaps_total
  $indiciOut = $prevDash.indici
  $moversOut = $prevDash.movers
  $trimSorted = $prevDash.trimestrali
}

# 7. News FinancialJuice RSS (isolato con preservazione snapshot precedente)
$fjNews = New-Object System.Collections.Generic.List[object]
$fjRawItems = New-Object System.Collections.Generic.List[object]
try {
  if (Test-SimulatedFailure 'financialjuice') { throw 'Simulato errore financialjuice' }
  $fjRaw = (Invoke-WebRequest -Uri 'https://www.financialjuice.com/feed.ashx?xy=rss' -Headers $headers -UseBasicParsing -TimeoutSec 12).Content
  [xml]$fjXml = $fjRaw
  $itemsXml = @($fjXml.rss.channel.item | Select-Object -First 30)
  if ($itemsXml.Count -eq 0) { throw 'Feed FinancialJuice vuoto' }
  foreach ($item in $itemsXml) {
    $titleClean = ($item.title -replace '^\s*FinancialJuice:\s*', '').Trim()
    if (Test-IsNoiseHeadline $titleClean) { continue }
    $tStr = '--:--'; $tsItem = $null; $pubIso = $nowIso
    try {
      $dto = [DateTimeOffset]::Parse($item.pubDate)
      $tsItem = $dto.ToUnixTimeSeconds()
      $pubIso = $dto.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
      $itDt = Convert-UnixToIt $tsItem
      $tStr = $itDt.ToString('HH:mm')
    } catch {}
    $fjRawItems.Add([ordered]@{ t = $tStr; ts = $tsItem; pub_iso = $pubIso; raw_h = $titleClean; it_h = $titleClean; url = $item.link })
    $fjNews.Add([ordered]@{ t = $tStr; ts = $tsItem; h = $titleClean; url = $item.link })
  }
  if ($fjNews.Count -gt 0) {
    $trTitles = Translate-LinesEnToIt @($fjNews | ForEach-Object { $_.h })
    for ($k = 0; $k -lt $fjNews.Count -and $k -lt $trTitles.Count; $k++) {
      if ($trTitles[$k]) {
        $fjNews[$k].h = $trTitles[$k]
        $fjRawItems[$k].it_h = $trTitles[$k]
      }
    }
  }
  Mark-SourceOk 'financialjuice'
  Write-Host "  News FinancialJuice (tradotte IT): $($fjNews.Count)" -ForegroundColor Gray
} catch {
  Write-Warning "FinancialJuice RSS fallito: $($_.Exception.Message)"
  $hasPrevFj = ($null -ne $prevDash -and $prevDash.news -and $prevDash.news.Count -gt 0)
  Mark-SourceFailure 'financialjuice' $_.Exception.Message $hasPrevFj
  if ($hasPrevFj) {
    foreach ($pn in $prevDash.news) { $fjNews.Add($pn) }
  }
}

# 8. Calendario ForexFactory JSON (isolato con arricchimento actual da FinancialJuice)
$calList = New-Object System.Collections.Generic.List[object]
try {
  if (Test-SimulatedFailure 'forexfactory') { throw 'Simulato errore forexfactory' }
  $ffItems = Invoke-RestMethod -Uri 'https://nfs.faireconomy.media/ff_calendar_thisweek.json' -Headers $headers -TimeoutSec 12
  if (-not $ffItems -or @($ffItems).Count -eq 0) { throw 'Calendario ForexFactory vuoto' }
  $nowSecCal = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $todayItDate = (Convert-UnixToIt $nowSecCal).Date
  foreach ($ev in @($ffItems)) {
    if ($ev.impact -notin @('High', 'Medium')) { continue }
    $dto = [DateTimeOffset]::Parse($ev.date)
    $evUnix = $dto.ToUnixTimeSeconds()
    $itDt = Convert-UnixToIt $evUnix
    if ($itDt.Date -lt $todayItDate) { continue }
    $dayLabel = $itDt.ToString('dddd d MMMM', $ItCulture)
    $actualStr = ''; $actualDir = ''
    if ($ev.actual) {
      $actualStr = $ev.actual
    } elseif ($evUnix -le $nowSecCal -and $fjRawItems.Count -gt 0) {
      # Arricchimento actual dai flash FinancialJuice entro ±5 minuti
      $kwTokens = @(([string]$ev.title -replace '[^A-Za-z0-9\s]', ' ' -split '\s+') | Where-Object { $_.Length -ge 3 -and $_ -notin @('USA','USD','EUR','GBP','JPY','m/m','y/y','q/q','Rate','Index') })
      foreach ($fjItem in $fjRawItems) {
        if ($null -eq $fjItem.ts -or [Math]::Abs([long]$fjItem.ts - $evUnix) -gt 300) { continue }
        $rawH = [string]$fjItem.raw_h
        $mAct = [regex]::Match($rawH, '(?i)\bActual\s*[:\s]\s*([^\s,;()]+)')
        if (-not $mAct.Success) { continue }
        $hits = 0
        foreach ($tk in $kwTokens) { if ($rawH -match [regex]::Escape($tk)) { $hits++ } }
        if ($hits -ge 1 -or ($kwTokens.Count -eq 0)) {
          $actualStr = $mAct.Groups[1].Value.Trim()
          break
        }
      }
    }
    if ($actualStr) {
      try {
        $aVal = [double]($actualStr -replace '[^0-9\.-]', '')
        $fVal = if ($ev.forecast) { [double]($ev.forecast -replace '[^0-9\.-]', '') } else { $null }
        if ($null -ne $fVal) { $actualDir = if ($aVal -ge $fVal) { 'up' } else { 'dn' } }
      } catch {}
    }
    $calList.Add([ordered]@{
      day = $dayLabel; time = $itDt.ToString('HH:mm'); ts_utc = $evUnix
      tz_it = Get-ItTzAbbr $itDt
      imp = if ($ev.impact -eq 'High') { 'alto' } else { 'medio' }
      cc = $ev.country; title = $ev.title
      forecast = $ev.forecast; previous = $ev.previous
      actual = $actualStr; actual_dir = $actualDir
    })
  }
  Mark-SourceOk 'forexfactory'
  Write-Host "  Calendario ForexFactory: $($calList.Count) eventi" -ForegroundColor Gray
} catch {
  Write-Warning "ForexFactory fallito: $($_.Exception.Message)"
  $hasPrevCal = ($null -ne $prevDash -and $prevDash.calendario -and $prevDash.calendario.Count -gt 0)
  Mark-SourceFailure 'forexfactory' $_.Exception.Message $hasPrevCal
  if ($hasPrevCal) {
    foreach ($pc in $prevDash.calendario) { $calList.Add($pc) }
  }
}

# 9. Salvataggio atomico dashboard.json
$dashUpdatedIso = if ($sourceStatus['yahoo_quotes'].status -eq 'ok') { $nowIso } elseif ($prevDash -and $prevDash.aggiornato) { $prevDash.aggiornato } else { $nowIso }
$dashObj = [ordered]@{
  aggiornato        = $dashUpdatedIso
  sintesi           = $sintesi
  breadth           = $breadth
  chi_muove_nasdaq  = $chiMuoveNdx
  livelli           = $livelliList
  gaps              = $gapsTop
  gaps_total        = $gapsTotal
  indici            = $indiciOut
  movers            = $moversOut
  news              = $fjNews
  trimestrali       = $trimSorted
  trimestrali_note  = 'calendario Yahoo/Nasdaq · aggiornato oggi'
  calendario        = $calList
}
$dashJson = $dashObj | ConvertTo-Json -Depth 7 -Compress
if (Write-JsonIfChanged (Join-Path $Root 'dashboard.json') $dashJson) { $script:AnyDataChanged = $true }
elseif (Test-Path (Join-Path $Root 'dashboard.json')) { $dashJson = [System.IO.File]::ReadAllText((Join-Path $Root 'dashboard.json'), $Utf8NoBom) }

# 10. Sezioni AI strutturate: articoli.json e macro.json (con throttle 60 min per Gemini API su run frequenti)
$aiGenerated = $false
$aiDue = $true
if ($prevMacro -and $prevMacro.aggiornato) {
  try {
    $aiAgeMin = ([DateTime]::UtcNow - [DateTime]::Parse($prevMacro.aggiornato).ToUniversalTime()).TotalMinutes
    if ($aiAgeMin -lt 60) { $aiDue = $false }
  } catch {}
}
if (-not $SkipAI -and $geminiKey -and -not $aiDue) {
  $aiGenerated = $true
  Mark-SourceOk 'gemini_ai'
}
if (-not $SkipAI -and $geminiKey -and $aiDue) {
  try {
    if (Test-SimulatedFailure 'gemini_ai') { throw 'Simulato errore gemini_ai' }
    Write-Host "  Generazione analisi AI strutturata con $geminiModel..." -ForegroundColor Cyan
    $nowUnixMac = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $macroWin = Get-MacroEventWindows -CalList $calList -NowUnixSec $nowUnixMac
    $groupedNewsForAi = Group-SimultaneousNews $fjRawItems
    $topMoversStr = ($moversOut | Where-Object { $_.kind -eq 'azione' } | Sort-Object { [Math]::Abs($_.pct) } -Descending | Select-Object -First 10 | ForEach-Object { "$($_.s) $(Fmt-ItSignedPct $_.pct) ($($_.last))" }) -join ', '
    $idxStr = ($indiciOut | ForEach-Object { "$($_.short)=$($_.last) ($(Fmt-ItSignedPct $_.pct))" }) -join ', '
    $fjStr = ($groupedNewsForAi | Select-Object -First 12 | ForEach-Object { $tsAid = if ($null -ne $_.ts) { [long]$_.ts } else { 0L }; $nid = Get-FjArticleId $_.url $tsAid 0; "- [$nid | $($_.pub_iso)] $($_.it_h)" }) -join "`n"
    $calUpStr = if ($macroWin.key_risks.Count -gt 0) { ($macroWin.key_risks | Select-Object -First 8) -join "`n" } else { 'Nessun evento imminente' }
    $calRelStr = if ($macroWin.released_today.Count -gt 0) { ($macroWin.released_today | Select-Object -First 6) -join "`n" } else { 'Nessun dato già rilasciato oggi' }
    $itNow = Convert-UnixToIt $nowUnixMac
    $todayItStr = $itNow.ToString('ddd d MMM yyyy, HH:mm', $ItCulture)
    $todayIsoDate = $itNow.ToString('yyyy-MM-dd')

    $prompt = @"
Sei un analista finanziario senior italiano per il sito "Radar Mercati".
Data e ora italiana attuale: $todayItStr.
Nota fonti: i prezzi derivano da dati Yahoo Finance (ritardati), mai definirli "tempo reale" o "quotazioni live".
Indici e futures: $idxStr
Top movers Nasdaq 100: $topMoversStr
Notizie ordinate (con id e pubDate ISO):
$fjStr
Eventi macro FUTURI (ts_utc > now, prossime 48h):
$calUpStr
Eventi macro GIÀ RILASCIATI oggi:
$calRelStr

Restituisci SOLO JSON valido (senza markdown) con questo schema rigido:
{
  "macro": {
    "etichetta": "stringa breve es. Gio 24 dic · Analisi macro",
    "regime": "Risk-on|Risk-off|Laterale|In attesa di catalyst",
    "titolo": "titolo conciso con segno + esplicito sulle variazioni positive",
    "drivers": ["driver 1 max 15 parole", "driver 2", "driver 3"],
    "key_risks": ["solo eventi FUTURI dalle prossime 24-48h"],
    "assets_impacted": ["NQ", "ES", "US10Y", "DXY", "GC"],
    "sintesi": "2 frasi sintetiche con numeri reali e segno + per i rialzi",
    "bias": [
      { "asset": "GC (Oro future)", "prezzo": "...", "direzione": "usa 'neutro · in equilibrio' se |pct|<0.25%", "supporti": ["..."], "resistenze": ["..."], "nota": "..." },
      { "asset": "NQ (Nasdaq 100)", "prezzo": "...", "direzione": "...", "supporti": ["..."], "resistenze": ["..."], "nota": "..." },
      { "asset": "ES (S&P 500)", "prezzo": "...", "direzione": "...", "supporti": ["..."], "resistenze": ["..."], "nota": "..." },
      { "asset": "DXY", "prezzo": "...", "direzione": "...", "supporti": ["..."], "resistenze": ["..."], "nota": "..." }
    ],
    "scenari": [
      {
        "titolo": "...", "quando": "09:30–16:00 ET", "contesto": "...",
        "casi": [
          { "nome": "Scenario rialzista", "tipo": "caldo", "condizione": "trigger di prezzo specifico", "effetto": "..." },
          { "nome": "Scenario base", "tipo": "linea", "condizione": "...", "effetto": "..." },
          { "nome": "Scenario ribassista", "tipo": "freddo", "condizione": "...", "effetto": "..." }
        ]
      }
    ]
  },
  "articoli": [
    {
      "id": "fj-<id_numerico> oppure review-YYYY-MM-DD",
      "t": "ISO timestamp pubDate originale della notizia",
      "breaking": false,
      "categoria": "azionario|materie|tassi|crypto|macro|review",
      "titolo": "Titolo incisivo in italiano (no VIA al posto di EIA)",
      "tldr": "1 frase distinta dal titolo che spiega il succo",
      "impatto_mercato": "1-2 righe operative specifiche (actual vs forecast o driver settoriali, vietato boilerplate generico)",
      "asset_coinvolti": ["solo asset pertinenti es. CL/RB/XLE per petrolio o BTC/ETH per crypto"],
      "testo": ["Dettaglio 1", "Dettaglio 2"],
      "livelli": ["solo se pertinente a indici/futures"]
    }
  ]
}
Regole tassative:
1) Assegna 'In attesa di catalyst' SOLO se c'è un evento ad alto impatto futuro entro 6 ore; altrimenti Risk-on/Risk-off/Laterale.
2) NON inventare probabilità numeriche (%) sugli scenari e NON includere array 'banche' o copia di 15 'news'.
3) Classifica ogni notizia nella categoria reale (EIA/greggio -> 'materie' con asset CL/RB/XLE; mai in crypto o tassi). Se una categoria non ha notizie reali oggi, non forzarne di finte.
"@

    $aiResult = Invoke-RadarGemini -Prompt $prompt -Model $geminiModel -FallbackModel $geminiFallbackModel -ApiKey $geminiKey -TimeoutSec 40
    if (-not $aiResult -or -not $aiResult.Data) {
      throw "Nessun modello Gemini ha restituito JSON valido ($geminiModel / $geminiFallbackModel)"
    }
    $parsedAi = $aiResult.Data
    Write-Host "  Analisi AI ricevuta dal modello $($aiResult.Model)." -ForegroundColor Cyan

    if ($parsedAi.macro) {
      $aiRegime = if ($macroWin.has_catalyst_soon) { 'In attesa di catalyst' } elseif ($parsedAi.macro.regime -eq 'In attesa di catalyst' -and -not $macroWin.has_catalyst_soon) { 'Laterale' } else { $parsedAi.macro.regime }
      $aiKeyRisks = if ($macroWin.key_risks.Count -gt 0) { @($macroWin.key_risks | Select-Object -First 4) } else { @($parsedAi.macro.key_risks | Where-Object { $_ } | Select-Object -First 4) }
      $macroOut = [ordered]@{
        data              = $todayIsoDate
        etichetta         = $parsedAi.macro.etichetta
        aggiornato        = $nowIso
        generated_by      = 'gemini'
        gemini_model_used = $aiResult.Model
        regime            = $aiRegime
        titolo            = $parsedAi.macro.titolo
        drivers           = @($parsedAi.macro.drivers | Select-Object -First 3)
        key_risks         = $aiKeyRisks
        released_today    = @($macroWin.released_today)
        assets_impacted   = @($parsedAi.macro.assets_impacted)
        sintesi           = $parsedAi.macro.sintesi
        bias              = $parsedAi.macro.bias
        scenari           = $parsedAi.macro.scenari
        fonti             = @(
          [ordered]@{ titolo = 'Yahoo Finance — dati Yahoo Finance (ritardati)'; url = 'https://finance.yahoo.com/' },
          [ordered]@{ titolo = 'FinancialJuice — feed news'; url = 'https://www.financialjuice.com/' },
          [ordered]@{ titolo = 'ForexFactory — calendario economico'; url = 'https://www.forexfactory.com/calendar' }
        )
      }
      $macroOutJson = $macroOut | ConvertTo-Json -Depth 7 -Compress
      if (Write-JsonIfChanged (Join-Path $Root 'macro.json') $macroOutJson) { $script:AnyDataChanged = $true }
    }

    if ($parsedAi.articoli) {
      $newArticles = New-Object System.Collections.Generic.List[object]
      $seenIds = New-Object System.Collections.Generic.HashSet[string]
      $seenTitles = New-Object System.Collections.Generic.HashSet[string]
      foreach ($a in @($parsedAi.articoli)) {
        $id = if ($a.id) { [string]$a.id } elseif ($a.slug) { "ai-$todayIsoDate-$($a.slug)" } else { "ai-$todayIsoDate-$($newArticles.Count + 1)" }
        $normTitle = ([string]$a.titolo).Trim().ToLowerInvariant()
        if ($seenIds.Contains($id) -or ($normTitle -and $seenTitles.Contains($normTitle))) { continue }
        [void]$seenIds.Add($id)
        if ($normTitle) { [void]$seenTitles.Add($normTitle) }
        $newArticles.Add([ordered]@{
          id              = $id
          t               = if ($a.t) { $a.t } else { $nowIso }
          generated_by    = 'gemini'
          breaking        = [bool]$a.breaking
          categoria       = $a.categoria
          titolo          = $a.titolo
          tldr            = $a.tldr
          impatto_mercato = $a.impatto_mercato
          asset_coinvolti = @($a.asset_coinvolti)
          testo           = @($a.testo)
          livelli         = @($a.livelli)
          fonti           = @(
            [ordered]@{ titolo = 'FinancialJuice — feed RSS'; url = 'https://www.financialjuice.com/' },
            [ordered]@{ titolo = 'Yahoo Finance — dati di mercato (ritardati)'; url = 'https://finance.yahoo.com/' }
          )
        })
      }
      if ($prevArti -and $prevArti.articoli) {
        foreach ($oldA in $prevArti.articoli) {
          $oldNorm = ([string]$oldA.titolo).Trim().ToLowerInvariant()
          if ($oldA.id -match '^\d{4}-\d{2}-\d{2}-fj-\d+$') { continue }
          if (-not $seenIds.Contains($oldA.id) -and (-not $seenTitles.Contains($oldNorm)) -and $newArticles.Count -lt 180) {
            [void]$seenIds.Add($oldA.id)
            if ($oldNorm) { [void]$seenTitles.Add($oldNorm) }
            $newArticles.Add($oldA)
          }
        }
      }
      $artiOutJson = ([ordered]@{
        aggiornato        = $nowIso
        generated_by      = 'gemini'
        gemini_model_used = $aiResult.Model
        articoli          = $newArticles
      }) | ConvertTo-Json -Depth 7 -Compress
      if (Write-JsonIfChanged (Join-Path $Root 'articoli.json') $artiOutJson) { $script:AnyDataChanged = $true }
    }
    $aiGenerated = $true
    Mark-SourceOk 'gemini_ai'
    Write-Host "  Analisi AI strutturata aggiornata." -ForegroundColor Green
  } catch {
    Write-Warning "Gemini API fallito: $($_.Exception.Message)"
    Mark-SourceFailure 'gemini_ai' $_.Exception.Message ($null -ne $prevMacro -and $null -ne $prevArti)
  }
}

# Fallback strutturato dai dati Yahoo Finance (ritardati) se Gemini non è attivo o ha fallito
if (-not $aiGenerated -and $sourceStatus['yahoo_quotes'].status -eq 'ok') {
  $nq = $indiciOut | Where-Object { $_.short -eq 'NQ' } | Select-Object -First 1
  $es = $indiciOut | Where-Object { $_.short -eq 'ES' } | Select-Object -First 1
  $gc = $indiciOut | Where-Object { $_.short -eq 'GC' } | Select-Object -First 1
  $tnx = $indiciOut | Where-Object { $_.short -eq 'US10Y' } | Select-Object -First 1
  $dxy = $indiciOut | Where-Object { $_.short -eq 'DXY' } | Select-Object -First 1
  $topUp = $moversOut | Where-Object { $_.kind -eq 'azione' } | Sort-Object -Property pct -Descending | Select-Object -First 1
  $topDn = $moversOut | Where-Object { $_.kind -eq 'azione' } | Sort-Object -Property pct | Select-Object -First 1
  $nowUnixFb = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $itNow = Convert-UnixToIt $nowUnixFb
  $todayIsoDate = $itNow.ToString('yyyy-MM-dd')
  $etLabel = $itNow.ToString('ddd d MMM', $ItCulture)
  $macroWin = Get-MacroEventWindows -CalList $calList -NowUnixSec $nowUnixFb

  $regime = if ($macroWin.has_catalyst_soon) { 'In attesa di catalyst' }
    elseif ($nq.pct -ge 0.4 -and $es.pct -ge 0.25) { 'Risk-on' }
    elseif ($nq.pct -le -0.4 -and $es.pct -le -0.25) { 'Risk-off' }
    else { 'Laterale' }

  $drivers = @(
    "Nasdaq 100 $(Fmt-ItSignedPct $nq.pct) ($(Fmt-ItNum $nq.last)) e S&P 500 $(Fmt-ItSignedPct $es.pct) ($(Fmt-ItNum $es.last))",
    "Ampiezza Nasdaq 100: $ndxUp in rialzo / $ndxDn in ribasso · Leader $($topUp.s) ($(Fmt-ItSignedPct $topUp.pct)), fanalino $($topDn.s) ($(Fmt-ItSignedPct $topDn.pct))",
    "Treasury 10Y $(Fmt-ItNum $tnx.last 2)% ($(Fmt-ItSignedPct $tnx.pct)) · Dollaro DXY $(Fmt-ItNum $dxy.last 2) · Oro $(Fmt-ItNum $gc.last 2)"
  )
  $keyRisks = if ($macroWin.key_risks.Count -gt 0) { @($macroWin.key_risks | Select-Object -First 4) } else { @('Nessun evento ad alto/medio impatto previsto nelle prossime 48h') }

  $gcDir = Get-NeutralOrDirectionalBias $gc.pct 'rialzista · tenuta sui massimi intraday' 'ribassista · pressione sui minimi intraday'
  $nqDir = Get-NeutralOrDirectionalBias $nq.pct 'rialzista · ampiezza positiva' 'ribassista · pressione sui tecnologici'
  $esDir = Get-NeutralOrDirectionalBias $es.pct 'rialzista · flusso costruttivo' 'ribassista · alleggerimento sul paniere'
  $dxyDir = Get-NeutralOrDirectionalBias $dxy.pct 'rialzista · dollaro in rafforzamento' 'ribassista · dollaro debole'

  $macroFb = [ordered]@{
    data              = $todayIsoDate
    etichetta         = "$etLabel · Riepilogo strutturato"
    aggiornato        = $nowIso
    generated_by      = 'fallback'
    gemini_model_used = $null
    regime            = $regime
    titolo            = "Regime $regime · NQ $(Fmt-ItSignedPct $nq.pct) · ES $(Fmt-ItSignedPct $es.pct) · US10Y $(Fmt-ItNum $tnx.last 2)%"
    drivers           = $drivers
    key_risks         = $keyRisks
    released_today    = @($macroWin.released_today)
    assets_impacted   = @('NQ', 'ES', 'US10Y', 'DXY', 'GC')
    sintesi           = "Nasdaq future a $(Fmt-ItNum $nq.last) ($(Fmt-ItSignedPct $nq.pct)), S&P future a $(Fmt-ItNum $es.last) ($(Fmt-ItSignedPct $es.pct)), Treasury 10Y al $(Fmt-ItNum $tnx.last 2)%."
    bias              = @(
      [ordered]@{ asset = 'GC (Oro future)'; prezzo = "$(Fmt-ItNum $gc.last) ($(Fmt-ItSignedPct $gc.pct))"; direzione = $gcDir; supporti = @("$(Fmt-ItNum $gc.min)"); resistenze = @("$(Fmt-ItNum $gc.max)"); nota = 'Range intraday · dati Yahoo Finance (ritardati).' },
      [ordered]@{ asset = 'NQ (Nasdaq 100)'; prezzo = "$(Fmt-ItNum $nq.last) ($(Fmt-ItSignedPct $nq.pct))"; direzione = $nqDir; supporti = @("$(Fmt-ItNum $nq.min)"); resistenze = @("$(Fmt-ItNum $nq.max)"); nota = "Leader: $($topUp.s) ($(Fmt-ItSignedPct $topUp.pct)) · dati Yahoo Finance (ritardati)." },
      [ordered]@{ asset = 'ES (S&P 500)'; prezzo = "$(Fmt-ItNum $es.last) ($(Fmt-ItSignedPct $es.pct))"; direzione = $esDir; supporti = @("$(Fmt-ItNum $es.min)"); resistenze = @("$(Fmt-ItNum $es.max)"); nota = 'Livelli intraday · dati Yahoo Finance (ritardati).' },
      [ordered]@{ asset = 'DXY'; prezzo = "$(Fmt-ItNum $dxy.last 2) ($(Fmt-ItSignedPct $dxy.pct))"; direzione = $dxyDir; supporti = @("$(Fmt-ItNum $dxy.min 2)"); resistenze = @("$(Fmt-ItNum $dxy.max 2)"); nota = 'Indice dollaro USA · dati Yahoo Finance (ritardati).' }
    )
    scenari           = @(
      [ordered]@{
        titolo = 'Livelli chiave della seduta NY'
        quando = '09:30–16:00 ET'
        contesto = 'Trigger di prezzo basati sul range intraday da dati Yahoo Finance (ritardati).'
        casi = @(
          [ordered]@{ nome = 'Estensione rialzista'; tipo = 'caldo'; condizione = "Tenuta sopra $(Fmt-ItNum $nq.max) su NQ"; effetto = 'Continuità rialzista sui principali titoli guida del Nasdaq 100.' },
          [ordered]@{ nome = 'Equilibrio nel range'; tipo = 'linea'; condizione = "Prezzo compreso tra $(Fmt-ItNum $nq.min) e $(Fmt-ItNum $nq.max)"; effetto = 'Alternanza tra i settori senza spinta direzionale.' },
          [ordered]@{ nome = 'Pressione ribassista'; tipo = 'freddo'; condizione = "Rottura sotto $(Fmt-ItNum $nq.min) su NQ"; effetto = 'Test delle aree inferiori con possibile salita della volatilità.' }
        )
      }
    )
    fonti             = @(
      [ordered]@{ titolo = 'Yahoo Finance — dati Yahoo Finance (ritardati)'; url = 'https://finance.yahoo.com/' },
      [ordered]@{ titolo = 'FinancialJuice — feed news'; url = 'https://www.financialjuice.com/' },
      [ordered]@{ titolo = 'ForexFactory — calendario economico'; url = 'https://www.forexfactory.com/calendar' }
    )
  }
  $macroFbJson = $macroFb | ConvertTo-Json -Depth 7 -Compress
  if (Write-JsonIfChanged (Join-Path $Root 'macro.json') $macroFbJson) { $script:AnyDataChanged = $true }

  $srcForArticles = if ($fjRawItems.Count -gt 0) {
    Group-SimultaneousNews $fjRawItems
  } else {
    @($fjNews | Where-Object { -not (Test-IsNoiseHeadline $_.h) } | ForEach-Object { [ordered]@{ t = $_.t; ts = $_.ts; pub_iso = $nowIso; raw_h = $_.h; it_h = $_.h; url = $_.url; sub_it = @($_.h) } })
  }

  if ($srcForArticles.Count -gt 0) {
    $fbArticles = New-Object System.Collections.Generic.List[object]
    $seenIds = New-Object System.Collections.Generic.HashSet[string]
    $seenTitles = New-Object System.Collections.Generic.HashSet[string]
    $idxFallback = 0

    foreach ($n in ($srcForArticles | Select-Object -First 10)) {
      $idxFallback++
      $tsArg = if ($null -ne $n.ts) { [long]$n.ts } else { 0L }
      $artId = Get-FjArticleId $n.url $tsArg $idxFallback
      $headIt = if ($n.it_h) { $n.it_h } else { $n.raw_h }
      $normT = $headIt.Trim().ToLowerInvariant()
      if ($seenIds.Contains($artId) -or $seenTitles.Contains($normT)) { continue }
      [void]$seenIds.Add($artId)
      [void]$seenTitles.Add($normT)

      $cls = Get-ArticleClassification -RawHeadline $n.raw_h -ItHeadline $headIt
      $subLines = @($n.sub_it | Where-Object { $_ } | Select-Object -Unique)
      $tldrTxt = if ($subLines.Count -gt 1) {
        "Pacchetto di $($subLines.Count) aggiornamenti simultanei alle $($n.t): " + ($subLines -join ' · ')
      } elseif ($cls.categoria -eq 'materie') {
        "Segnalazione su energia e materie prime alle $($n.t); attenzione ai riflessi su petrolio ($($cls.asset_coinvolti -join ', ')) e inflazione."
      } elseif ($cls.categoria -eq 'tassi') {
        "Aggiornamento su rendimenti e politica monetaria alle $($n.t); riferimento diretto su Treasury ($($tnx.last)%) e cambio DXY."
      } elseif ($cls.categoria -eq 'crypto') {
        "Novità sul comparto asset digitali rilevata alle $($n.t) con focus sui flussi ($($cls.asset_coinvolti -join ', '))."
      } else {
        "Sviluppo rilevante delle $($n.t) su $($cls.categoria): monitoraggio dell'impatto su $($cls.asset_coinvolti -join ', ')."
      }

      $impTxt = switch ($cls.categoria) {
        'materie'   { "Driver diretto per greggio e distillati (CL/RB) ed energia S&P (XLE), con effetti secondari sulle aspettative d'inflazione." }
        'tassi'     { "Sensibilità su curva Treasury (US10Y $(Fmt-ItNum $tnx.last 2)%, $(Fmt-ItSignedPct $tnx.pct)) e dollaro DXY ($(Fmt-ItSignedPct $dxy.pct))." }
        'crypto'    { "Impatto confinato a Bitcoin/Ethereum e titoli esposti agli asset digitali." }
        'azionario' { "Movimenti concentrati sui singoli titoli citati e sul comparto Nasdaq 100 ($(Fmt-ItSignedPct $nq.pct))." }
        default     { "Contesto di seduta: NQ $(Fmt-ItSignedPct $nq.pct), ES $(Fmt-ItSignedPct $es.pct), DXY $(Fmt-ItSignedPct $dxy.pct)." }
      }

      $lvList = if ($cls.include_idx_levels) {
        @("NQ: max intraday $(Fmt-ItNum $nq.max) · min $(Fmt-ItNum $nq.min)", "ES: max intraday $(Fmt-ItNum $es.max) · min $(Fmt-ItNum $es.min)")
      } else { @() }

      $fbArticles.Add([ordered]@{
        id              = $artId
        t               = if ($n.pub_iso) { $n.pub_iso } else { $nowIso }
        generated_by    = 'fallback'
        breaking        = ($fbArticles.Count -eq 0)
        categoria       = $cls.categoria
        titolo          = $headIt
        tldr            = $tldrTxt
        impatto_mercato = $impTxt
        asset_coinvolti = @($cls.asset_coinvolti)
        testo           = @(
          "Segnalazione FinancialJuice delle $($n.t) (ora italiana).",
          $(if ($subLines.Count -gt 1) { $subLines -join ' | ' } else { "Riferimenti di contesto (dati Yahoo Finance ritardati): $($cls.asset_coinvolti -join ', ')." })
        )
        livelli         = $lvList
        fonti           = @([ordered]@{ titolo = 'FinancialJuice'; url = if ($n.url) { $n.url } else { 'https://www.financialjuice.com/' } })
      })
    }

    if ($prevArti -and $prevArti.articoli) {
      foreach ($oa in $prevArti.articoli) {
        if ($oa.id -match '^\d{4}-\d{2}-\d{2}-fj-\d+$') { continue }
        $oldNormT = ([string]$oa.titolo).Trim().ToLowerInvariant()
        if (-not $seenIds.Contains($oa.id) -and (-not $seenTitles.Contains($oldNormT)) -and $fbArticles.Count -lt 180) {
          [void]$seenIds.Add($oa.id)
          if ($oldNormT) { [void]$seenTitles.Add($oldNormT) }
          $fbArticles.Add($oa)
        }
      }
    }
    $artiFbJson = ([ordered]@{
      aggiornato        = $nowIso
      generated_by      = 'fallback'
      gemini_model_used = $null
      articoli          = $fbArticles
    }) | ConvertTo-Json -Depth 7 -Compress
    if (Write-JsonIfChanged (Join-Path $Root 'articoli.json') $artiFbJson) { $script:AnyDataChanged = $true }
  }
}

# 11. Calcolo stato globale e scrittura atomica status.json
$globalState = 'ok'
foreach ($k in @('yahoo_quotes', 'yahoo_charts', 'financialjuice', 'forexfactory')) {
  $st = $sourceStatus[$k].status
  if ($st -eq 'error') { $globalState = 'error'; break }
  if ($st -eq 'stale' -and $globalState -eq 'ok') { $globalState = 'stale' }
}
$statusObj = [ordered]@{
  global_status = $globalState
  aggiornato    = $nowIso
  sources       = $sourceStatus
}
$statusJson = $statusObj | ConvertTo-Json -Depth 5 -Compress
$statusChanged = Write-JsonIfChanged (Join-Path $Root 'status.json') $statusJson
if ($script:AnyDataChanged -or $statusChanged -or -not (Test-Path (Join-Path $Root 'status.json'))) {
  Write-AtomicUtf8 (Join-Path $Root 'status.json') $statusJson
  # 12. Bundle JS per compatibilità anche con apertura diretta file://
  $artiRaw = if (Test-Path (Join-Path $Root 'articoli.json')) { [System.IO.File]::ReadAllText((Join-Path $Root 'articoli.json'), $Utf8NoBom) } else { '{"articoli":[]}' }
  $macroRaw = if (Test-Path (Join-Path $Root 'macro.json')) { [System.IO.File]::ReadAllText((Join-Path $Root 'macro.json'), $Utf8NoBom) } else { '{}' }
  $bundleTxt = "window.__RADAR_STATUS__=$statusJson;`nwindow.__RADAR_DASH__=$dashJson;`nwindow.__RADAR_HEAT__=$heatJson;`nwindow.__RADAR_ARTI__=$artiRaw;`nwindow.__RADAR_MACRO__=$macroRaw;"
  Write-AtomicUtf8 (Join-Path $Root 'data_bundle.js') $bundleTxt
} else {
  Write-Host "Nessuna variazione reale nei dati: file JSON non riscritti." -ForegroundColor Gray
}

Write-Host "[Radar Mercati] Completato (stato globale: $globalState). Dati salvati in $Root" -ForegroundColor Green
if ($sourceStatus['yahoo_quotes'].status -ne 'ok') {
  Write-Host "::error::Fetch primario yahoo_quotes fallito completamente."
  exit 1
}
