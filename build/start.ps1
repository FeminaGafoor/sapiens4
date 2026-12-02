param([switch]$Open, [int]$Port = 4174, [string]$DataDir = (Join-Path $PSScriptRoot '../.sapiens4'), [switch]$SkipBuild)
$ErrorActionPreference = 'Stop'
Push-Location (Join-Path $PSScriptRoot '..')
try {
    if (-not $SkipBuild) {
        & runghc build/Blindly4.hs
        if ($LASTEXITCODE -ne 0) { throw 'Blindly4 build failed' }
        & runghc build/Build.hs
        if ($LASTEXITCODE -ne 0) { throw 'Haskell application build failed' }
    }
    $arguments = @('--port', $Port, '--data-dir', $DataDir)
    if ($Open) { $arguments += '--open' }
    & ./.build/bin/sapiens4.exe @arguments
    exit $LASTEXITCODE
} finally { Pop-Location }
