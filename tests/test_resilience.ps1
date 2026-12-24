$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$Tmp = Join-Path $env:TEMP "radar_resilience_test_$([Guid]::NewGuid().ToString('N').Substring(0,6))"
New-Item -ItemType Directory -Force -Path $Tmp | Out-Null

try {
  foreach ($f in @('universo.json', 'dashboard.json', 'heatmap.json', 'articoli.json', 'macro.json', 'pv.json', 'status.json', 'config.json')) {
    $src = Join-Path $Root $f
    if (Test-Path $src) { Copy-Item $src (Join-Path $Tmp $f) -Force }
  }

  $beforeDash = Get-Content (Join-Path $Tmp 'dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json
  $beforeHeat = Get-Content (Join-Path $Tmp 'heatmap.json') -Raw -Encoding UTF8 | ConvertFrom-Json

  Write-Host "=== Test Resilienza: simulazione failure yahoo_quotes (primario -> exit 1 + stale preservato) ===" -ForegroundColor Cyan
  & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'aggiorna.ps1') -RootDir $Tmp -SkipCandles -SkipAI -SimulateFailureSource @('yahoo_quotes', 'financialjuice', 'forexfactory')
  $exitCodePrimary = $LASTEXITCODE

  $afterDash = Get-Content (Join-Path $Tmp 'dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json
  $afterHeat = Get-Content (Join-Path $Tmp 'heatmap.json') -Raw -Encoding UTF8 | ConvertFrom-Json
  $afterStatus = Get-Content (Join-Path $Tmp 'status.json') -Raw -Encoding UTF8 | ConvertFrom-Json

  $ok = $true
  if ($exitCodePrimary -eq 0) { Write-Host "[FAIL] Exit code atteso != 0 su failure primario yahoo_quotes, ottenuto 0" -ForegroundColor Red; $ok = $false }
  else { Write-Host "[PASS] Exit code != 0 ($exitCodePrimary) su failure primario yahoo_quotes" -ForegroundColor Green }

  if ($afterStatus.global_status -ne 'stale') { Write-Host "[FAIL] global_status atteso 'stale', trovato '$($afterStatus.global_status)'" -ForegroundColor Red; $ok = $false }
  else { Write-Host "[PASS] global_status = stale" -ForegroundColor Green }

  foreach ($s in @('yahoo_quotes', 'financialjuice', 'forexfactory')) {
    if ($afterStatus.sources.$s.status -ne 'stale') { Write-Host "[FAIL] sources.$s.status atteso 'stale'" -ForegroundColor Red; $ok = $false }
    else { Write-Host "[PASS] sources.$s.status = stale (errore: $($afterStatus.sources.$s.error_summary))" -ForegroundColor Green }
  }

  if ($afterHeat.items.Count -ne $beforeHeat.items.Count) { Write-Host "[FAIL] heatmap.json alterato ($($afterHeat.items.Count) vs $($beforeHeat.items.Count))" -ForegroundColor Red; $ok = $false }
  else { Write-Host "[PASS] heatmap.json preservato intatto ($($afterHeat.items.Count) titoli)" -ForegroundColor Green }

  if ($afterDash.news.Count -ne $beforeDash.news.Count -or $afterDash.calendario.Count -ne $beforeDash.calendario.Count) {
    Write-Host "[FAIL] dashboard.json news/calendario non preservati" -ForegroundColor Red; $ok = $false
  } else {
    Write-Host "[PASS] dashboard.json preservato intatto (news=$($afterDash.news.Count), calendario=$($afterDash.calendario.Count))" -ForegroundColor Green
  }

  Write-Host "`n=== Test Invoke-RadarGemini senza GEMINI_API_KEY ===" -ForegroundColor Cyan
  $aggText = Get-Content (Join-Path $Root 'aggiorna.ps1') -Raw -Encoding UTF8
  $mFn = [regex]::Match($aggText, '(?s)function Invoke-RadarGemini \{.*?\n\}')
  if ($mFn.Success) {
    $prevKey = $env:GEMINI_API_KEY
    $env:GEMINI_API_KEY = ''
    try {
      $testFile = Join-Path $Tmp 'test_gemini.ps1'
      Set-Content -Path $testFile -Value "$($mFn.Value)`n`$res = Invoke-RadarGemini -Prompt 'test' -ApiKey ''`nif (`$null -eq `$res) { Write-Host 'IS_NULL=True' }" -Encoding UTF8
      $outLines = & powershell -NoProfile -ExecutionPolicy Bypass -File $testFile 6>&1
      $hasWarn = ($outLines | Where-Object { $_ -like '*::warning::*' }).Count -gt 0
      $isNull = ($outLines | Where-Object { $_ -like '*IS_NULL=True*' }).Count -gt 0
      if ($hasWarn -and $isNull) { Write-Host "[PASS] Invoke-RadarGemini senza chiave logga ::warning:: e restituisce `$null" -ForegroundColor Green }
      else { Write-Host "[FAIL] Invoke-RadarGemini test: hasWarn=$hasWarn, isNull=$isNull" -ForegroundColor Red; $ok = $false }
    } finally {
      $env:GEMINI_API_KEY = $prevKey
    }
  } else {
    Write-Host "[FAIL] Funzione Invoke-RadarGemini non trovata in aggiorna.ps1" -ForegroundColor Red; $ok = $false
  }

  if (-not $ok) { exit 1 }
} finally {
  Remove-Item $Tmp -Recurse -Force -ErrorAction SilentlyContinue
}
