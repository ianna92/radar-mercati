param(
  [int]$Port = 8787,
  [switch]$NoOpen
)

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Prefix = "http://127.0.0.1:$Port/"

# Controlla se il server è già attivo
try {
  $tc = New-Object System.Net.Sockets.TcpClient('127.0.0.1', $Port)
  $tc.Close()
  if (-not $NoOpen) { Start-Process $Prefix }
  exit 0
} catch {}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($Prefix)
$listener.Start()

Write-Host "[Radar Mercati] Server locale attivo su $Prefix (chiudi questa finestra per fermarlo)" -ForegroundColor Green
if (-not $NoOpen) { Start-Process $Prefix }

$mime = @{
  '.html' = 'text/html; charset=utf-8'
  '.js'   = 'application/javascript; charset=utf-8'
  '.json' = 'application/json; charset=utf-8'
  '.css'  = 'text/css; charset=utf-8'
  '.svg'  = 'image/svg+xml'
  '.png'  = 'image/png'
  '.ico'  = 'image/x-icon'
}

try {
  $journalDir = Join-Path $env:USERPROFILE 'Desktop\Journal Personale'
  while ($listener.IsListening) {
    $ctx = $listener.GetContext()
    $reqPath = $ctx.Request.Url.AbsolutePath.TrimStart('/')
    if (-not $reqPath) { $reqPath = 'index.html' }
    if ($reqPath -eq 'journal' -or $reqPath -eq 'journal/') {
      $fullPath = Join-Path $journalDir 'index.html'
    } elseif ($reqPath.StartsWith('journal/')) {
      $sub = ($reqPath.Substring(8)) -replace '\.\.', '' -replace '/', '\'
      $fullPath = Join-Path $journalDir $sub
    } else {
      $safeRel = $reqPath -replace '\.\.', '' -replace '/', '\'
      $fullPath = Join-Path $Root $safeRel
    }
    $res = $ctx.Response
    $res.Headers.Add('Cache-Control', 'no-store')
    if ((Test-Path $fullPath) -and -not (Get-Item $fullPath).PSIsContainer) {
      $ext = [System.IO.Path]::GetExtension($fullPath).ToLowerInvariant()
      $res.ContentType = if ($mime.ContainsKey($ext)) { $mime[$ext] } else { 'application/octet-stream' }
      $bytes = [System.IO.File]::ReadAllBytes($fullPath)
      $res.ContentLength64 = $bytes.Length
      $res.OutputStream.Write($bytes, 0, $bytes.Length)
    } else {
      $res.StatusCode = 404
    }
    $res.Close()
  }
} finally {
  $listener.Stop()
}
