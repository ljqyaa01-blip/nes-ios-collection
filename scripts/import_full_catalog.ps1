param(
    [string]$CatalogPath = "",
    [string]$AssetRoot = "",
    [string]$ExcludedPath = ""
)

$ErrorActionPreference = "Stop"
$Root = (Resolve-Path (Join-Path $PSScriptRoot "..\")).Path
if ([string]::IsNullOrWhiteSpace($CatalogPath)) {
    $CatalogPath = Join-Path $Root "..\..\07_游戏库与清单表\02_NES全库源表\NES全库源表_1792款.xlsx"
}
if ([string]::IsNullOrWhiteSpace($AssetRoot)) {
    $AssetRoot = Join-Path $Root "..\..\07_游戏库与清单表\01_ROM素材库_桌面ROM库"
}
if ([string]::IsNullOrWhiteSpace($ExcludedPath)) {
    $ExcludedPath = Join-Path $Root "excluded_games.txt"
}

$CatalogPath = (Resolve-Path $CatalogPath).Path
$AssetRoot = (Resolve-Path $AssetRoot).Path
$romOut = Join-Path $Root "roms"
$frameOut = Join-Path $Root "app\frames"

Add-Type -AssemblyName System.IO.Compression.FileSystem

function Read-ZipText([System.IO.Compression.ZipArchive]$Zip, [string]$Name) {
    $entry = $Zip.GetEntry($Name)
    if ($null -eq $entry) { return $null }
    $reader = New-Object System.IO.StreamReader($entry.Open())
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function Get-ColumnName([string]$Reference) {
    return ([regex]::Match($Reference, "^[A-Z]+")).Value
}

function Get-CellText($Cell, $SharedStrings, $Ns) {
    $type = $Cell.GetAttribute("t")
    if ($type -eq "inlineStr") {
        return (($Cell.SelectNodes(".//a:t", $Ns) | ForEach-Object { $_.InnerText }) -join "")
    }
    $v = $Cell.SelectSingleNode("./a:v", $Ns)
    if ($null -eq $v) { return "" }
    $value = $v.InnerText
    if ($type -eq "s") { return $SharedStrings[[int]$value] }
    return $value
}

function Resolve-ImagePath([string]$Hint, [hashtable]$ImageIndex) {
    $name = [IO.Path]::GetFileName($Hint)
    if ([string]::IsNullOrWhiteSpace($name)) { throw "image path is empty" }
    $key = $name.ToLowerInvariant()
    $candidates = @()
    if ($ImageIndex.ContainsKey($key)) { $candidates = @($ImageIndex[$key]) }
    if ($name -ieq "cover.png" -and $candidates.Count -gt 1) {
        $parent = Split-Path (Split-Path $Hint -Parent) -Leaf
        $candidates = @($candidates | Where-Object { [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($_)) -ieq $parent })
    }
    if ($candidates.Count -eq 1) { return $candidates[0] }
    if ($candidates.Count -eq 0) { throw "image not found: $Hint" }
    throw "image path is not unique: $Hint ($($candidates.Count) matches)"
}

if (-not (Test-Path -LiteralPath $CatalogPath -PathType Leaf)) { throw "catalog not found: $CatalogPath" }
if (-not (Test-Path -LiteralPath $AssetRoot -PathType Container)) { throw "asset root not found: $AssetRoot" }

$excluded = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
if (Test-Path -LiteralPath $ExcludedPath -PathType Leaf) {
    foreach ($line in Get-Content -LiteralPath $ExcludedPath) {
        $id = $line.Trim()
        if ($id -and -not $id.StartsWith("#")) { [void]$excluded.Add($id.ToUpperInvariant()) }
    }
}

$romByName = @{}
$imageByName = @{}
foreach ($file in Get-ChildItem -LiteralPath $AssetRoot -Recurse -File) {
    if ($file.Extension -ieq ".nes") {
        $key = $file.Name.ToLowerInvariant()
        if ($romByName.ContainsKey($key)) { throw "duplicate ROM basename: $($file.Name)" }
        $romByName[$key] = $file.FullName
    } elseif ($file.Extension -ieq ".png") {
        $imageKey = $file.Name.ToLowerInvariant()
        if (-not $imageByName.ContainsKey($imageKey)) { $imageByName[$imageKey] = @() }
        $imageByName[$imageKey] += $file.FullName
    }
}

$zip = [IO.Compression.ZipFile]::OpenRead($CatalogPath)
try {
    $workbookText = Read-ZipText $zip "xl/workbook.xml"
    $workbook = [xml]$workbookText
    $ns = New-Object Xml.XmlNamespaceManager($workbook.NameTable)
    $ns.AddNamespace("a", "http://schemas.openxmlformats.org/spreadsheetml/2006/main")
    $ns.AddNamespace("r", "http://schemas.openxmlformats.org/officeDocument/2006/relationships")
    $rels = [xml](Read-ZipText $zip "xl/_rels/workbook.xml.rels")
    $relNs = New-Object Xml.XmlNamespaceManager($rels.NameTable)
    $relNs.AddNamespace("p", "http://schemas.openxmlformats.org/package/2006/relationships")
    $sheet = $workbook.SelectSingleNode('//a:sheet[@name="全库排序总表"]', $ns)
    if ($null -eq $sheet) { throw "worksheet 全库排序总表 not found" }
    $rid = $sheet.GetAttribute("id", "http://schemas.openxmlformats.org/officeDocument/2006/relationships")
    $rel = $rels.SelectSingleNode("//p:Relationship[@Id='$rid']", $relNs)
    $target = $rel.Target
    $sheetPath = if ($target.StartsWith("/")) { $target.TrimStart("/") } else { "xl/$target" }
    $shared = @()
    $sharedText = Read-ZipText $zip "xl/sharedStrings.xml"
    if ($sharedText) {
        $sharedDoc = [xml]$sharedText
        foreach ($item in $sharedDoc.SelectNodes("//a:si", $ns)) {
            $shared += (($item.SelectNodes(".//a:t", $ns) | ForEach-Object { $_.InnerText }) -join "")
        }
    }
    $sheetDoc = [xml](Read-ZipText $zip $sheetPath)
    $rows = @($sheetDoc.SelectNodes("//a:sheetData/a:row", $ns))
    $games = @()
    $seenIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $seenFiles = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $rows | Select-Object -Skip 1) {
        $cells = @{}
        foreach ($cell in $row.SelectNodes("./a:c", $ns)) {
            $cells[(Get-ColumnName $cell.GetAttribute("r"))] = Get-CellText $cell $shared $ns
        }
        $id = ([string]$cells["B"]).Trim().ToUpperInvariant()
        $title = ([string]$cells["D"]).Trim()
        $type = ([string]$cells["F"]).Trim()
        $romName = ([string]$cells["H"]).Trim().ToLowerInvariant()
        $imageHint = ([string]$cells["L"]).Trim()
        if ($id -notmatch '^G\d{4}$') { throw "invalid stable id: $id" }
        if (-not $seenIds.Add($id)) { throw "duplicate stable id: $id" }
        if (-not $romByName.ContainsKey($romName)) { throw "ROM not found: $romName" }
        if (-not $seenFiles.Add($romName)) { throw "duplicate ROM in catalog: $romName" }
        $imagePath = Resolve-ImagePath $imageHint $imageByName
        $games += [ordered]@{
            id = $id
            title = $(if ($title) { $title } else { $id })
            file = $romName
            type = $(if ($type) { $type } else { "未分类" })
            imagePath = $imagePath
        }
    }
    if ($games.Count -ne 1792) { throw "catalog row count is $($games.Count), expected 1792" }

    New-Item -ItemType Directory -Force -Path $romOut, $frameOut | Out-Null
    Get-ChildItem -LiteralPath $romOut -File -Filter "*.nes" -ErrorAction SilentlyContinue | Remove-Item -Force
    Get-ChildItem -LiteralPath $frameOut -File -Filter "g*.png" -ErrorAction SilentlyContinue | Remove-Item -Force

    $copied = 0
    $excludedCount = 0
    foreach ($game in $games) {
        if ($excluded.Contains($game.id)) { $excludedCount++; continue }
        Copy-Item -LiteralPath $romByName[$game.file] -Destination (Join-Path $romOut $game.file) -Force
        Copy-Item -LiteralPath $game.imagePath -Destination (Join-Path $frameOut ("{0}.png" -f $game.id.ToLowerInvariant())) -Force
        $copied++
    }
    $jsonGames = @($games | Where-Object { -not $excluded.Contains($_.id) } | ForEach-Object {
        [ordered]@{ id = $_.id; title = $_.title; file = $_.file; type = $_.type }
    })
    $json = [ordered]@{ games = $jsonGames } | ConvertTo-Json -Depth 5
    [IO.File]::WriteAllText((Join-Path $romOut "roms.json"), $json, [Text.UTF8Encoding]::new($false))
    $report = [ordered]@{
        generatedAt = (Get-Date).ToUniversalTime().ToString("o")
        catalogRows = $games.Count
        excludedGames = $excludedCount
        bundledGames = $copied
        bundledRoms = @(Get-ChildItem -LiteralPath $romOut -File -Filter "*.nes").Count
        bundledFrames = @(Get-ChildItem -LiteralPath $frameOut -File -Filter "g*.png").Count
    } | ConvertTo-Json -Depth 5
    [IO.File]::WriteAllText((Join-Path $Root "catalog_import_report.json"), $report, [Text.UTF8Encoding]::new($false))
    Write-Output $report
} finally {
    $zip.Dispose()
}
