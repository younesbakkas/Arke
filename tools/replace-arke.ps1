param(
    [string]$Source = "",
    [string]$Target = ""
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot

function Fail([string]$message) {
    Write-Host ""
    Write-Host $message -ForegroundColor Red
    exit 1
}

function Normalize-ExePath([string]$path, [string]$label) {
    if ([string]::IsNullOrWhiteSpace($path)) {
        return $null
    }
    $path = $path.Trim()
    if ($path.StartsWith('"') -and $path.EndsWith('"') -and $path.Length -ge 2) {
        $path = $path.Substring(1, $path.Length - 2).Trim()
    }
    if ([string]::IsNullOrWhiteSpace($path)) {
        return $null
    }
    if (Test-Path -LiteralPath $path -PathType Container) {
        $path = Join-Path $path "arke.exe"
    }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        Fail "$label introuvable : $path"
    }
    $resolved = (Resolve-Path -LiteralPath $path).Path
    if ([System.IO.Path]::GetExtension($resolved).ToLowerInvariant() -ne ".exe") {
        Fail "$label doit etre un fichier .exe : $resolved"
    }
    return $resolved
}

function Ask-TargetPath {
    $runningPaths = @()
    $running = @(Get-Process -Name "arke" -ErrorAction SilentlyContinue)
    foreach ($p in $running) {
        try {
            if ($p.Path) { $runningPaths += $p.Path }
        } catch { }
    }
    $runningPaths = @($runningPaths | Select-Object -Unique)

    if ($runningPaths.Count -eq 1) {
        Write-Host ""
        Write-Host "Instance Arke active detectee :" -ForegroundColor Yellow
        Write-Host "  $($runningPaths[0])"
        $answer = Read-Host "Entree pour remplacer cet executable, ou collez/glissez un autre chemin"
        if ([string]::IsNullOrWhiteSpace($answer)) {
            return $runningPaths[0]
        }
        return Normalize-ExePath $answer "Executable a remplacer"
    }

    if ($runningPaths.Count -gt 1) {
        Write-Host ""
        Write-Host "Plusieurs executables Arke sont actifs :" -ForegroundColor Yellow
        for ($i = 0; $i -lt $runningPaths.Count; $i++) {
            Write-Host ("  [{0}] {1}" -f ($i + 1), $runningPaths[$i])
        }
        $answer = Read-Host "Numero a remplacer, ou collez/glissez un chemin (Entree pour annuler)"
        if ([string]::IsNullOrWhiteSpace($answer)) { return $null }
        $number = 0
        if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $runningPaths.Count) {
            return $runningPaths[$number - 1]
        }
        return Normalize-ExePath $answer "Executable a remplacer"
    }

    Write-Host ""
    Write-Host "Ou se trouve l'executable Arke a remplacer ?" -ForegroundColor Yellow
    $answer = Read-Host "Chemin de arke.exe (collez ou glissez le fichier ici)"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $null }
    return Normalize-ExePath $answer "Executable a remplacer"
}

$dist = Join-Path $root "dist"
if (-not (Test-Path -LiteralPath $dist -PathType Container)) {
    Fail "Dossier dist introuvable : $dist"
}

if ([string]::IsNullOrWhiteSpace($Source)) {
    $candidates = @(Get-ChildItem -LiteralPath $dist -Filter "arke.exe" -File -Recurse -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)
    if ($candidates.Count -eq 0) {
        $candidates = @(Get-ChildItem -LiteralPath $dist -Filter "arke*.exe" -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending)
    }
    if ($candidates.Count -eq 0) {
        Fail "Aucun executable Arke trouve dans $dist"
    }
    $Source = $candidates[0].FullName
}
$Source = Normalize-ExePath $Source "Executable source (dist)"
$sourceItem = Get-Item -LiteralPath $Source
Write-Host ""
Write-Host "Executable source depuis dist :" -ForegroundColor Cyan
Write-Host "  $Source"
Write-Host ("  {0:N0} octets, modifie le {1}" -f $sourceItem.Length, $sourceItem.LastWriteTime)

if ([string]::IsNullOrWhiteSpace($Target)) {
    $Target = Ask-TargetPath
} else {
    $Target = Normalize-ExePath $Target "Executable a remplacer"
}
if ([string]::IsNullOrWhiteSpace($Target)) {
    Write-Host "Annule."
    exit 0
}
if ($Target -ieq $Source) {
    Fail "L'executable source et l'executable a remplacer sont deja le meme fichier."
}

$running = @(Get-Process -Name "arke" -ErrorAction SilentlyContinue)
Write-Host ""
Write-Host "Executable a remplacer :" -ForegroundColor Yellow
Write-Host "  $Target"
if ($running.Count -gt 0) {
    Write-Host ("{0} processus Arke en cours seront fermes de force." -f $running.Count) -ForegroundColor Yellow
}
$confirm = Read-Host "Remplacer cet executable ? [O/n]"
if (-not [string]::IsNullOrWhiteSpace($confirm) -and $confirm -notmatch '^(o|oui|y|yes)$') {
    Write-Host "Annule."
    exit 0
}

$hadRunning = $running.Count -gt 0
if ($hadRunning) {
    Write-Host "Fermeture des processus Arke..."
    try {
        $running | Stop-Process -Force -ErrorAction Stop
    } catch {
        Fail "Impossible de fermer Arke : $($_.Exception.Message). Relancez ce script en administrateur."
    }
    $deadline = (Get-Date).AddSeconds(10)
    do {
        Start-Sleep -Milliseconds 300
        $still = @(Get-Process -Name "arke" -ErrorAction SilentlyContinue)
    } while ($still.Count -gt 0 -and (Get-Date) -lt $deadline)
    if ($still.Count -gt 0) {
        Fail "Des processus Arke sont encore actifs. Fermez-les puis relancez ce script."
    }
}

$backup = "$Target.bak"
try {
    if (Test-Path -LiteralPath $backup) {
        Remove-Item -LiteralPath $backup -Force -ErrorAction Stop
    }
    Copy-Item -LiteralPath $Target -Destination $backup -Force -ErrorAction Stop
    Write-Host "Sauvegarde de l'ancien executable : $backup"
} catch {
    Write-Host "Avertissement : sauvegarde impossible ($($_.Exception.Message))" -ForegroundColor Yellow
}

$copied = $false
$lastError = $null
for ($attempt = 1; $attempt -le 20; $attempt++) {
    try {
        Copy-Item -LiteralPath $Source -Destination $Target -Force -ErrorAction Stop
        $copied = $true
        break
    } catch {
        $lastError = $_
        Start-Sleep -Milliseconds 500
    }
}
if (-not $copied) {
    Fail "Impossible de remplacer l'executable : $($lastError.Exception.Message). Verifiez qu'Arke est bien ferme, ou relancez en administrateur."
}

$sourceHash = (Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash
$targetHash = (Get-FileHash -LiteralPath $Target -Algorithm SHA256).Hash
if ($sourceHash -ne $targetHash) {
    Fail "La copie ne correspond pas a l'executable de dist."
}

Write-Host ""
Write-Host "Executable remplace avec succes." -ForegroundColor Green
Write-Host "  $Target"

if ($hadRunning) {
    $restart = Read-Host "Relancer Arke ? [O/n]"
    if ([string]::IsNullOrWhiteSpace($restart) -or $restart -match '^(o|oui|y|yes)$') {
        Start-Process -FilePath $Target -WorkingDirectory (Split-Path -Parent $Target)
        Write-Host "Arke relance."
    }
}
exit 0
