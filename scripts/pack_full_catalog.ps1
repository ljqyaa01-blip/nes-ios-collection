$ErrorActionPreference = "Stop"
$Root = (Resolve-Path (Join-Path $PSScriptRoot "..\")).Path
$PartLimit = 40MB
$files = @()
$files += Get-ChildItem -LiteralPath (Join-Path $Root "roms") -File
$files += Get-ChildItem -LiteralPath (Join-Path $Root "app\frames") -File -Filter "g*.png"
$parts = [Collections.Generic.List[object]]::new()
$current = [Collections.Generic.List[object]]::new()
$currentBytes = 0L

foreach ($file in $files | Sort-Object FullName) {
    if ($current.Count -gt 0 -and ($currentBytes + $file.Length) -gt $PartLimit) {
        $parts.Add(@($current.ToArray()))
        $current.Clear()
        $currentBytes = 0
    }
    $current.Add($file)
    $currentBytes += $file.Length
}
if ($current.Count -gt 0) { $parts.Add(@($current.ToArray())) }

Get-ChildItem -LiteralPath $Root -File -Filter "roms_part_*.zip" -ErrorAction SilentlyContinue | Remove-Item -Force
for ($i = 0; $i -lt $parts.Count; $i++) {
    $archivePath = Join-Path $Root ("roms_part_{0:D2}.zip" -f ($i + 1))
    $archive = [IO.Compression.ZipFile]::Open($archivePath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($file in $parts[$i]) {
            $relative = $file.FullName.Substring($Root.Length).TrimStart("\", "/").Replace("\", "/")
            [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $archive,
                $file.FullName,
                $relative,
                [IO.Compression.CompressionLevel]::Optimal
            ) | Out-Null
        }
    } finally {
        $archive.Dispose()
    }
    Write-Output ("{0}: {1:N1} MB" -f [IO.Path]::GetFileName($archivePath), ((Get-Item $archivePath).Length / 1MB))
}
