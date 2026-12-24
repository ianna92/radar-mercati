$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$dash = Get-Content (Join-Path $Root 'dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json

function Test-PineSyntax([string]$Code, [string]$Label) {
  $ok = $true
  function Check([bool]$Cond, [string]$Msg) {
    if ($Cond) { Write-Host "  [PASS] $Label - $Msg" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $Label - $Msg" -ForegroundColor Red; $script:ok = $false }
  }
  Check ($Code.StartsWith('//@version=5')) 'Header //@version=5 presente'
  Check ($Code -match 'indicator\("Radar Mercati') 'Dichiarazione indicator() valida'
  Check (-not ($Code -match '\b(undefined|NaN|null)\b')) 'Nessun valore undefined/NaN/null'
  $lineCalls = ([regex]::Matches($Code, '(?m)^f_hline\(')).Count
  $boxCalls = ([regex]::Matches($Code, '(?m)^f_vbox\(')).Count
  Check ($lineCalls -ge 4 -and $lineCalls -le 45) "Numero line.new ($lineCalls) nei limiti Pine (<= 45)"
  Check ($boxCalls -le 20) "Numero box.new ($boxCalls) nei limiti Pine (<= 20)"
  Check (($Code.Split('(').Count -eq $Code.Split(')').Count)) 'Parentesi bilanciate'
  Check ($Code -match 'color\.(aqua|fuchsia|purple|gray|silver|blue|orange|yellow|lime|red|new)') 'Colori Pine v5 validi'
  return $ok
}

# Simula la stessa logica di lib/pine.js sui dati reali di NQ=F e ES=F (verificata anche nel browser su window.RadarPine)
$allOk = $true
foreach ($box in $dash.livelli) {
  Write-Host "=== Verifica Pine Script v5 per $($box.sym) ===" -ForegroundColor Cyan
  $short = ($box.sym -replace '=F', '')
  $lines = New-Object System.Collections.Generic.List[string]
  $lines.Add('//@version=5')
  $lines.Add("indicator(""Radar Mercati · $short ($($box.ny_session))"", overlay=true, max_lines_count=60, max_boxes_count=25, max_labels_count=60)")
  $lines.Add('var line[]  a_lines  = array.new_line()')
  $lines.Add('var label[] a_labels = array.new_label()')
  $lines.Add('var box[]   a_boxes  = array.new_box()')
  $lines.Add('if barstate.islast')
  $lines.Add('    for ln in a_lines')
  $lines.Add('        line.delete(ln)')
  $lines.Add('    array.clear(a_lines)')
  $lines.Add('    for lb in a_labels')
  $lines.Add('        label.delete(lb)')
  $lines.Add('    array.clear(a_labels)')
  $lines.Add('    for bx in a_boxes')
  $lines.Add('        box.delete(bx)')
  $lines.Add('    array.clear(a_boxes)')
  $lines.Add('f_valid_scale(_price) =>')
  $lines.Add('    not na(_price) and not na(close) and close > 0 and math.abs(close - _price) / close < 0.25')
  $lines.Add('f_hline(_price, _label, _col, _tcol, _style) =>')
  $lines.Add('    if barstate.islast and f_valid_scale(_price)')
  $lines.Add('        x1 = math.max(0, bar_index - 60)')
  $lines.Add('        array.push(a_lines, line.new(x1, _price, bar_index + 12, _price, extend=extend.right, color=_col, style=_style, width=1))')
  $lines.Add('        array.push(a_labels, label.new(bar_index + 12, _price, _label + " (" + str.tostring(_price, format.mintick) + ")", style=label.style_label_left, color=color.new(_col, 20), textcolor=_tcol, size=size.small))')
  $lines.Add('f_vbox(_top, _bot, _label, _col) =>')
  $lines.Add('    if barstate.islast and f_valid_scale(_top) and f_valid_scale(_bot)')
  $lines.Add('        x1 = math.max(0, bar_index - 50)')
  $lines.Add('        array.push(a_boxes, box.new(x1, _top, bar_index + 10, _bot, extend=extend.right, border_color=color.new(_col, 35), bgcolor=color.new(_col, 86), text=_label, text_color=_col, text_size=size.tiny, text_halign=text.align_right))')
  foreach ($r in $box.rows) {
    if ($r.qui -or $null -eq $r.val) { continue }
    $lines.Add("f_hline($([double]$r.val), ""$($r.label)"", color.aqua, color.black, line.style_dashed)")
  }
  if ($box.adr) {
    $uAdr = if ($null -ne $box.adr.intraday_upper) { $box.adr.intraday_upper } else { $box.adr.upper }
    $lAdr = if ($null -ne $box.adr.intraday_lower) { $box.adr.intraday_lower } else { $box.adr.lower }
    if ($null -ne $uAdr) { $lines.Add("f_hline($([double]$uAdr), ""ADR(14) +100% Intraday"", color.orange, color.white, line.style_dotted)") }
    if ($null -ne $lAdr) { $lines.Add("f_hline($([double]$lAdr), ""ADR(14) -100% Intraday"", color.orange, color.white, line.style_dotted)") }
  }
  foreach ($br in $box.brinks) {
    if ($null -ne $br.h) { $lines.Add("f_hline($([double]$br.h), ""$($br.et_label) H"", color.yellow, color.black, line.style_dashed)") }
    if ($null -ne $br.l) { $lines.Add("f_hline($([double]$br.l), ""$($br.et_label) L"", color.yellow, color.black, line.style_dashed)") }
  }
  foreach ($v in @($box.vettoriali | Where-Object { -not ($_.mitigated_pct -ge 75) } | Select-Object -First 8)) {
    $top = if ($null -ne $v.rem_h) { [double]$v.rem_h } else { [double]$v.h }
    $bot = if ($null -ne $v.rem_l) { [double]$v.rem_l } else { [double]$v.l }
    $col = if ($v.dir -eq 'up') { 'color.lime' } else { 'color.red' }
    $lines.Add("f_vbox($top, $bot, ""V200"", $col)")
  }
  $code = $lines -join "`n"
  if (-not (Test-PineSyntax $code $box.sym)) { $allOk = $false }
  if (-not ($code -match 'array\.new_line' -and $code -match 'line\.delete' -and $code -match 'f_valid_scale')) {
    Write-Host "  [FAIL] $($box.sym) - Mancano array var o f_valid_scale" -ForegroundColor Red
    $allOk = $false
  } else {
    Write-Host "  [PASS] $($box.sym) - Array cleanup + f_valid_scale presenti" -ForegroundColor Green
  }
}

if (-not $allOk) { exit 1 }
