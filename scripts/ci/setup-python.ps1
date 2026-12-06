# Puts a private copy of CPython for this job on PATH without running the
# Python installer, for the self-hosted Windows runners.
#
# actions/setup-python runs python.org's installer for all users. The runners
# run as non-admin service accounts, so that install fails (BUILDVM01 at once,
# SERVER2025 after removing the machine's own Python registration). Instead
# this script downloads python.org's per-component MSIs, checks each one is
# signed by the Python Software Foundation, and unpacks them with an
# administrative install (msiexec /a), which only copies files: no admin
# rights, no registry entries, nothing left behind outside the job's temp
# folder. tcltk is included because the app and PyInstaller need tkinter.
param(
    [string]$Version = '3.12.10'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

if (-not $env:RUNNER_TEMP) { throw 'RUNNER_TEMP is not set; run this from a GitHub Actions job.' }

$root = Join-Path $env:RUNNER_TEMP "python-$Version"
$downloads = Join-Path $env:RUNNER_TEMP "python-$Version-msi"
New-Item -ItemType Directory -Force -Path $root, $downloads | Out-Null

foreach ($part in 'core', 'exe', 'lib', 'tcltk', 'dev') {
    $msi = Join-Path $downloads "$part.msi"
    $url = "https://www.python.org/ftp/python/$Version/amd64/$part.msi"
    $attempt = 0
    while ($true) {
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $msi
            break
        } catch {
            $attempt++
            if ($attempt -ge 4) { throw "Could not download $url : $_" }
            Start-Sleep -Seconds (5 * $attempt)
        }
    }

    $signature = Get-AuthenticodeSignature -LiteralPath $msi
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'Python Software Foundation') {
        throw "$part.msi is not validly signed by the Python Software Foundation (status $($signature.Status), signer $($signature.SignerCertificate.Subject))."
    }

    $log = Join-Path $downloads "$part.log"
    $arguments = @('/a', "`"$msi`"", '/qn', "TARGETDIR=`"$root`"", '/l*v', "`"$log`"")
    $process = Start-Process -FilePath msiexec.exe -ArgumentList $arguments -Wait -PassThru -NoNewWindow
    if ($process.ExitCode -ne 0) {
        if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 60 }
        throw "Unpacking $part.msi failed with exit code $($process.ExitCode)."
    }
    Write-Host "Unpacked $part.msi"
}

# An administrative install leaves a copy of each MSI in the target folder.
Get-ChildItem -LiteralPath $root -Filter '*.msi' -File | Remove-Item -Force

$dll = 'python' + (($Version -split '\.')[0..1] -join '') + '.dll'
$pyHome = Get-ChildItem -LiteralPath $root -Recurse -Filter $dll -File |
    Where-Object { Test-Path -LiteralPath (Join-Path $_.DirectoryName 'python.exe') } |
    Select-Object -First 1 -ExpandProperty DirectoryName
if (-not $pyHome) { throw "python.exe and $dll were not found together under $root." }
$python = Join-Path $pyHome 'python.exe'

$reported = & $python -c "import platform; print(platform.python_version())"
if ($LASTEXITCODE -ne 0 -or "$reported".Trim() -ne $Version) { throw "Unpacked Python reports '$reported', expected $Version." }

& $python -c "import tkinter; print('Tcl/Tk', tkinter.Tcl().eval('info patchlevel'))"
if ($LASTEXITCODE -ne 0) { throw 'tkinter does not load in the unpacked Python.' }

& $python -m ensurepip --upgrade --default-pip
if ($LASTEXITCODE -ne 0) { throw 'ensurepip failed.' }

# Written without a byte-order mark, which Windows PowerShell 5.1 would add.
$utf8 = New-Object System.Text.UTF8Encoding($false)
$scripts = Join-Path $pyHome 'Scripts'
[IO.File]::AppendAllText($env:GITHUB_PATH, "$pyHome`n$scripts`n", $utf8)
[IO.File]::AppendAllText($env:GITHUB_ENV, "pythonLocation=$pyHome`n", $utf8)
Write-Host "Python $Version ready at $pyHome"
