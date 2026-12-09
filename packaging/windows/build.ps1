Param(
    [string]$Version = ""
)

$ErrorActionPreference = "Stop"

$RootDir = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
Push-Location $RootDir

try {
    if (-not $Version) {
        $Version = python -c "import sys; sys.path.insert(0, 'src'); import camdeck; print(camdeck.__version__)"
    }
    $Version = $Version.Trim()
    Write-Host "Building CamDeck $Version for Windows..."

    python -m PyInstaller --clean --noconfirm packaging\windows\camdeck.spec

    $DistDir = Join-Path $RootDir "dist"
    $PortableDir = Join-Path $DistDir "CamDeck"
    $ZipPath = Join-Path $DistDir "CamDeck-$Version-windows-x64-portable.zip"
    if (Test-Path $ZipPath) { Remove-Item $ZipPath -Force }
    Compress-Archive -Path $PortableDir -DestinationPath $ZipPath -CompressionLevel Optimal
    Write-Host "Packaged portable ZIP: $ZipPath"

    $Iscc = Get-Command iscc -ErrorAction SilentlyContinue
    if (-not $Iscc) {
        $Candidate = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
        if (Test-Path $Candidate) { $Iscc = Get-Item $Candidate }
    }

    if ($Iscc) {
        Write-Host "Building Inno Setup installer..."
        & $Iscc "/DAppVersion=$Version" "packaging\windows\installer.iss"
    } else {
        Write-Warning "Inno Setup (iscc) not found; skipping .exe installer creation."
    }
}
finally {
    Pop-Location
}
