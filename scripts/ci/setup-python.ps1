# Puts a private copy of CPython for this job on PATH without running any
# installer, for the self-hosted Windows runners.
#
# actions/setup-python runs python.org's all-users installer, and even
# `msiexec /a` needs the Windows Installer service; the runners are non-admin
# service accounts that may not use either (BUILDVM01 refuses the installer,
# SERVER2025-4 gets "Failed to connect to server" from msiexec). Instead this
# script downloads python.org's per-component MSIs, checks each one is signed
# by the Python Software Foundation, and unpacks them itself: it reads the MSI
# tables through msi.dll in-process (no service), saves the embedded cabinet,
# extracts it with the built-in expand.exe and moves each file to the folder
# the MSI names. Nothing is registered or left outside the job's temp folder.
# tcltk is included because the app and PyInstaller need tkinter.
param(
    [string]$Version = '3.12.10'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

public static class CiMsiReader
{
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiOpenDatabaseW(string path, IntPtr persist, out IntPtr handle);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiDatabaseOpenViewW(IntPtr database, string query, out IntPtr view);
    [DllImport("msi.dll")] static extern uint MsiViewExecute(IntPtr view, IntPtr record);
    [DllImport("msi.dll")] static extern uint MsiViewFetch(IntPtr view, out IntPtr record);
    [DllImport("msi.dll")] static extern uint MsiViewClose(IntPtr view);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiRecordGetStringW(IntPtr record, uint field, StringBuilder value, ref uint length);
    [DllImport("msi.dll")] static extern uint MsiRecordDataSize(IntPtr record, uint field);
    [DllImport("msi.dll")] static extern uint MsiRecordReadStream(IntPtr record, uint field, byte[] buffer, ref uint length);
    [DllImport("msi.dll")] static extern uint MsiCloseHandle(IntPtr handle);

    const uint ErrorMoreData = 234;
    const uint ErrorNoMoreItems = 259;

    static void Check(uint result, string what)
    {
        if (result != 0) throw new InvalidOperationException(what + " failed with Windows Installer error " + result);
    }

    static void Run(string path, string query, Action<IntPtr> onRow)
    {
        IntPtr database, view;
        // A null persist mode opens the database read-only, in this process.
        Check(MsiOpenDatabaseW(path, IntPtr.Zero, out database), "Opening " + path);
        try
        {
            Check(MsiDatabaseOpenViewW(database, query, out view), "Query " + query);
            try
            {
                Check(MsiViewExecute(view, IntPtr.Zero), "Query " + query);
                while (true)
                {
                    IntPtr record;
                    uint result = MsiViewFetch(view, out record);
                    if (result == ErrorNoMoreItems) break;
                    Check(result, "Query " + query);
                    try { onRow(record); } finally { MsiCloseHandle(record); }
                }
            }
            finally { MsiViewClose(view); MsiCloseHandle(view); }
        }
        finally { MsiCloseHandle(database); }
    }

    public static List<string[]> Query(string path, string query, int fields)
    {
        var rows = new List<string[]>();
        Run(path, query, record =>
        {
            var row = new string[fields];
            for (uint field = 1; field <= fields; field++)
            {
                uint length = 1024;
                var value = new StringBuilder((int)length);
                uint result = MsiRecordGetStringW(record, field, value, ref length);
                if (result == ErrorMoreData)
                {
                    length++;
                    value = new StringBuilder((int)length);
                    result = MsiRecordGetStringW(record, field, value, ref length);
                }
                Check(result, "Reading a field");
                row[field - 1] = value.ToString();
            }
            rows.Add(row);
        });
        return rows;
    }

    public static void SaveStream(string path, string stream, string target)
    {
        bool found = false;
        Run(path, "SELECT `Data` FROM `_Streams` WHERE `Name`='" + stream.Replace("'", "") + "'", record =>
        {
            found = true;
            uint size = MsiRecordDataSize(record, 1);
            using (var output = File.Create(target))
            {
                var buffer = new byte[1 << 20];
                uint done = 0;
                while (done < size)
                {
                    uint length = (uint)buffer.Length;
                    Check(MsiRecordReadStream(record, 1, buffer, ref length), "Reading stream " + stream);
                    if (length == 0) throw new InvalidOperationException("Stream " + stream + " ended early");
                    output.Write(buffer, 0, (int)length);
                    done += length;
                }
            }
        });
        if (!found) throw new InvalidOperationException("Stream " + stream + " is not in " + path);
    }
}
'@

function Get-MsiLongName([string]$value) {
    # DefaultDir and FileName are "short|long", and DefaultDir may be "target:source".
    $name = ($value -split ':')[0]
    return ($name -split '\|')[-1]
}

function Expand-PythonMsi([string]$Msi, [string]$Destination, [string]$WorkDirectory) {
    New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null

    $directories = @{}
    foreach ($row in [CiMsiReader]::Query($Msi, 'SELECT `Directory`, `Directory_Parent`, `DefaultDir` FROM `Directory`', 3)) {
        $directories[$row[0]] = $row
    }
    $resolved = @{}
    $resolve = {
        param($id)
        if ($resolved.ContainsKey($id)) { return $resolved[$id] }
        $row = $directories[$id]
        if (-not $row) { throw "Directory $id is not in $Msi." }
        if (-not $row[1] -or $row[1] -eq $id) {
            $path = ''
        } else {
            $parent = & $resolve $row[1]
            $name = Get-MsiLongName $row[2]
            $path = if ($name -eq '.') { $parent } elseif ($parent) { Join-Path $parent $name } else { $name }
        }
        $resolved[$id] = $path
        return $path
    }

    $components = @{}
    foreach ($row in [CiMsiReader]::Query($Msi, 'SELECT `Component`, `Directory_` FROM `Component`', 2)) {
        $components[$row[0]] = $row[1]
    }

    $cabinets = [CiMsiReader]::Query($Msi, 'SELECT `Cabinet` FROM `Media`', 1) | ForEach-Object { $_[0] } | Where-Object { $_ }
    $extracted = Join-Path $WorkDirectory 'files'
    New-Item -ItemType Directory -Force -Path $extracted | Out-Null
    foreach ($cabinet in $cabinets) {
        if (-not $cabinet.StartsWith('#')) { throw "$Msi uses an external cabinet ($cabinet), which this script does not fetch." }
        $cab = Join-Path $WorkDirectory ($cabinet.Substring(1))
        [CiMsiReader]::SaveStream($Msi, $cabinet.Substring(1), $cab)
        & "$env:SystemRoot\System32\expand.exe" $cab '-F:*' $extracted | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "expand.exe could not extract $cab (exit code $LASTEXITCODE)." }
    }

    $count = 0
    foreach ($row in [CiMsiReader]::Query($Msi, 'SELECT `File`, `Component_`, `FileName` FROM `File`', 3)) {
        $source = Join-Path $extracted $row[0]
        if (-not (Test-Path -LiteralPath $source)) { throw "File $($row[0]) of $Msi was not in its cabinet." }
        $folder = & $resolve $components[$row[1]]
        $targetFolder = if ($folder) { Join-Path $Destination $folder } else { $Destination }
        New-Item -ItemType Directory -Force -Path $targetFolder | Out-Null
        Move-Item -LiteralPath $source -Destination (Join-Path $targetFolder (Get-MsiLongName $row[2])) -Force
        $count++
    }
    if ($count -eq 0) { throw "$Msi contains no files." }
    Write-Host "Unpacked $count files from $(Split-Path -Leaf $Msi)"
}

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

    Expand-PythonMsi -Msi $msi -Destination $root -WorkDirectory (Join-Path $downloads $part)
}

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
