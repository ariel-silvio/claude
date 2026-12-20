<#
.SYNOPSIS
  Organise photos and videos into date and event folders.

.DESCRIPTION
  DRY RUN BY DEFAULT: the script only reads your files and writes a plan.
  Nothing is copied, moved, renamed or deleted unless you add -Apply.
  Even with -Apply it only COPIES into -Destination; the originals stay where they are.

  Layout it builds:
    <Destination>\2026\2026-08-03 - 2026-08-10\   events (bursts of many photos close in time)
    <Destination>\2026\2026-08\                   everything else, by month
    <Destination>\_Screenshots\2026\
    <Destination>\_WhatsApp\2026\
  File names become  2026-08-03_141205_IMG_1234.HEIC  (date taken + original name).
  Exact duplicates are listed, not copied.

  Reports go to Documents\PhotoOrganiser:
    plan-<year>.csv     one line per file: source, destination, date, where the date came from, action
    events-<year>.csv   the events found; type a name in the Name column and the next run uses it
    summary-<year>.txt  the totals

.EXAMPLE
  Dry run for 2026:
  powershell -ExecutionPolicy Bypass -File .\Organise-Photos.ps1 -Source "\\MYCLOUD\Share\Phone backup" -Destination "\\MYCLOUD\Share\Photos" -Year 2026

.EXAMPLE
  Same, but really copy:
  powershell -ExecutionPolicy Bypass -File .\Organise-Photos.ps1 -Source "\\MYCLOUD\Share\Phone backup" -Destination "\\MYCLOUD\Share\Photos" -Year 2026 -Apply
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string[]]$Source,
    [Parameter(Mandatory = $true)][string]$Destination,
    [int]$Year = 0,                    # 0 = every year
    [double]$EventGapHours = 12,       # a gap longer than this starts a new event
    [int]$MinEventSize = 15,           # smaller groups go to the month folder instead
    [string]$ReportFolder = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PhotoOrganiser'),
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
$shell   = New-Object -ComObject Shell.Application
$nsCache = @{}
$inv     = [Globalization.CultureInfo]::InvariantCulture

$photoExt = @('.jpg', '.jpeg', '.heic', '.heif', '.png', '.gif', '.webp', '.dng', '.tif', '.tiff')
$videoExt = @('.mp4', '.mov', '.m4v', '.3gp', '.avi', '.mkv')
$tag      = if ($Year -gt 0) { "$Year" } else { 'all' }
$destFull = [IO.Path]::GetFullPath($Destination).TrimEnd('\') + '\'

New-Item -ItemType Directory -Force -Path $ReportFolder | Out-Null

# ---------------------------------------------------------------- helpers

function Get-ExifDate([string]$path) {
    # Reads DateTimeOriginal straight from a JPEG header: the exact time the camera recorded.
    $fs = $null; $img = $null
    try {
        $fs  = [IO.File]::OpenRead($path)
        $img = [Drawing.Image]::FromStream($fs, $false, $false)
        foreach ($id in 36867, 36868, 306) {
            if ($img.PropertyIdList -contains $id) {
                $s = [Text.Encoding]::ASCII.GetString($img.GetPropertyItem($id).Value).Trim([char]0, ' ')
                $d = [datetime]::MinValue
                if ([datetime]::TryParseExact($s, 'yyyy:MM:dd HH:mm:ss', $inv, 'None', [ref]$d) -and $d.Year -gt 1990) { return $d }
            }
        }
    } catch { }
    finally { if ($img) { $img.Dispose() }; if ($fs) { $fs.Dispose() } }
    return $null
}

function Get-ShellItem([IO.FileInfo]$f) {
    $dir = $f.DirectoryName
    if (-not $nsCache.ContainsKey($dir)) { $nsCache[$dir] = $shell.Namespace($dir) }
    if ($nsCache[$dir]) { return $nsCache[$dir].ParseName($f.Name) }
    return $null
}

function Get-ShellProp($item, [string]$name) {
    if (-not $item) { return $null }
    try { return $item.ExtendedProperty($name) } catch { return $null }
}

function Get-NameDate([string]$name) {
    # IMG_20260103_142205, PXL_20260103_142205123, Screenshot_20260103-142205, IMG-20260103-WA0001 ...
    $d = [datetime]::MinValue
    if ($name -match '(20\d{2})[-_.]?(\d{2})[-_.]?(\d{2})[-_ T.]?(\d{2})[-_.]?(\d{2})[-_.]?(\d{2})') {
        $s = '{0}{1}{2}{3}{4}{5}' -f $Matches[1], $Matches[2], $Matches[3], $Matches[4], $Matches[5], $Matches[6]
        if ([datetime]::TryParseExact($s, 'yyyyMMddHHmmss', $inv, 'None', [ref]$d)) { return $d }
    }
    if ($name -match '(20\d{2})[-_.]?(\d{2})[-_.]?(\d{2})') {
        $s = '{0}{1}{2}' -f $Matches[1], $Matches[2], $Matches[3]
        if ([datetime]::TryParseExact($s, 'yyyyMMdd', $inv, 'None', [ref]$d)) { return $d.AddHours(12) }
    }
    return $null
}

function Format-Size([double]$bytes) {
    if ($bytes -ge 1GB) { return '{0:N1} GB' -f ($bytes / 1GB) }
    return '{0:N0} MB' -f ($bytes / 1MB)
}

# ---------------------------------------------------------------- 1. find files

Write-Host "Scanning $($Source -join ', ') ..."
$minWrite = if ($Year -gt 0) { (Get-Date -Year $Year -Month 1 -Day 1).Date.AddDays(-2) } else { [datetime]::MinValue }
$files = foreach ($src in $Source) {
    Get-ChildItem -LiteralPath $src -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
        $ext = $_.Extension.ToLower()
        ($photoExt -contains $ext -or $videoExt -contains $ext) -and
        -not ($_.FullName + '\').StartsWith($destFull, [StringComparison]::OrdinalIgnoreCase) -and
        # A photo taken in $Year can't have been saved before $Year, so this cheap test skips older files.
        ($_.LastWriteTime -ge $minWrite -or $_.Name -match "$Year")
    }
}
$files = @($files)
Write-Host "$($files.Count) candidate files. Reading dates..."

# ---------------------------------------------------------------- 2. read dates and details

# Windows returns HEIC "date taken" in UTC. Check that against JPEGs (where the exact date is known) before trusting it.
$utcVotes = 0; $localVotes = 0
$rows = New-Object System.Collections.Generic.List[object]
$i = 0
foreach ($f in $files) {
    $i++
    if ($i % 25 -eq 0) { Write-Progress -Activity 'Reading dates' -Status "$i of $($files.Count)" -PercentComplete (100 * $i / $files.Count) }

    $ext  = $f.Extension.ToLower()
    $item = Get-ShellItem $f
    $date = $null; $src = $null; $rawPhoto = $null

    if ($ext -in '.jpg', '.jpeg') {
        $date = Get-ExifDate $f.FullName
        if ($date) {
            $src = 'EXIF'
            if (($utcVotes + $localVotes) -lt 40) {
                $raw = Get-ShellProp $item 'System.Photo.DateTaken'
                if ($raw -is [datetime]) {
                    if ([math]::Abs(($raw.ToLocalTime() - $date).TotalMinutes) -lt 2) { $utcVotes++ }
                    elseif ([math]::Abs(($raw - $date).TotalMinutes) -lt 2) { $localVotes++ }
                }
            }
        }
    }
    if (-not $date) {
        $raw = Get-ShellProp $item 'System.Photo.DateTaken'
        if ($raw -is [datetime] -and $raw.Year -gt 1990) { $rawPhoto = $raw; $src = 'Windows' }
        else {
            $raw = Get-ShellProp $item 'System.Media.DateEncoded'    # videos: stored in UTC
            if ($raw -is [datetime] -and $raw.Year -gt 1990) { $date = $raw.ToLocalTime(); $src = 'Windows' }
        }
    }
    if (-not $date -and -not $rawPhoto) {
        $date = Get-NameDate $f.BaseName
        if ($date) { $src = 'FileName' } else { $date = $f.LastWriteTime; $src = 'FileDate' }
    }

    $model = Get-ShellProp $item 'System.Photo.CameraModel'
    $rows.Add([pscustomobject]@{
        File = $f; Ext = $ext; Date = $date; RawPhoto = $rawPhoto; DateSource = $src
        Camera = "$model".Trim(); Category = ''; Notes = ''; Action = 'Copy'; Event = ''; Destination = ''
    })
}
Write-Progress -Activity 'Reading dates' -Completed

$shellIsUtc = $utcVotes -ge $localVotes
foreach ($r in $rows) {
    if ($r.RawPhoto) { $r.Date = if ($shellIsUtc) { $r.RawPhoto.ToLocalTime() } else { $r.RawPhoto } }
}

if ($Year -gt 0) { $rows = @($rows | Where-Object { $_.Date.Year -eq $Year }) } else { $rows = @($rows) }
Write-Host "$($rows.Count) files taken in $tag."

# ---------------------------------------------------------------- 3. categories

$photoNames = @{}
foreach ($r in $rows) { if ($photoExt -contains $r.Ext) { $photoNames[(Join-Path $r.File.DirectoryName $r.File.BaseName).ToLower()] = $true } }

foreach ($r in $rows) {
    $n = $r.File.Name
    if ($n -match '(?i)screenshot|screen shot|captura|bildschirmfoto|schermata' -or ($r.Ext -eq '.png' -and -not $r.Camera)) {
        $r.Category = 'Screenshot'
    } elseif ($n -match '(?i)-WA\d{4}|whatsapp') {
        $r.Category = 'WhatsApp'
    } elseif ($videoExt -contains $r.Ext) {
        if ($photoNames.ContainsKey((Join-Path $r.File.DirectoryName $r.File.BaseName).ToLower())) {
            $r.Category = 'Photo'; $r.Notes = 'Live Photo video'
        } else { $r.Category = 'Video' }
    } else {
        $r.Category = 'Photo'
    }
    if ($n -match '^IMG_E\d+') { $r.Notes = 'Edited copy (original kept too)' }
}

# ---------------------------------------------------------------- 4. exact duplicates (same size first, then same content)

Write-Host 'Looking for duplicates...'
$dupCount = 0; $dupBytes = 0
foreach ($g in ($rows | Group-Object { $_.File.Length } | Where-Object Count -gt 1)) {
    foreach ($h in ($g.Group | Group-Object { (Get-FileHash -LiteralPath $_.File.FullName -Algorithm SHA256).Hash } | Where-Object Count -gt 1)) {
        $keep = $h.Group | Sort-Object { $_.File.Name.Length }, { $_.File.FullName } | Select-Object -First 1
        foreach ($r in $h.Group) {
            if (-not [object]::ReferenceEquals($r, $keep)) {
                $r.Action = 'Skip'; $r.Notes = "Duplicate of $($keep.File.FullName)"
                $dupCount++; $dupBytes += $r.File.Length
            }
        }
    }
}

# ---------------------------------------------------------------- 5. events

$eventsFile = Join-Path $ReportFolder "events-$tag.csv"
$names = @{}
if (Test-Path $eventsFile) { Import-Csv $eventsFile | Where-Object { $_.Name } | ForEach-Object { $names[$_.Folder] = $_.Name.Trim() } }

$main = @($rows | Where-Object { $_.Category -in 'Photo', 'Video' -and $_.Action -eq 'Copy' } | Sort-Object Date)
$groups = New-Object System.Collections.Generic.List[object]
$cur = $null
foreach ($r in $main) {
    if (-not $cur -or ($r.Date - $cur[$cur.Count - 1].Date).TotalHours -gt $EventGapHours) {
        $cur = New-Object System.Collections.Generic.List[object]; $groups.Add($cur)
    }
    $cur.Add($r)
}

$events = foreach ($g in $groups) {
    if ($g.Count -lt $MinEventSize) { continue }
    $start = $g[0].Date; $end = $g[$g.Count - 1].Date
    $folder = if ($start.Date -eq $end.Date) { $start.ToString('yyyy-MM-dd') } else { '{0} - {1}' -f $start.ToString('yyyy-MM-dd'), $end.ToString('yyyy-MM-dd') }
    $full = if ($names[$folder]) { "$folder $($names[$folder])" } else { $folder }
    foreach ($r in $g) { $r.Event = $full }
    [pscustomobject]@{ Folder = $folder; Name = $names[$folder]; Start = $start.ToString('yyyy-MM-dd HH:mm'); End = $end.ToString('yyyy-MM-dd HH:mm'); Files = $g.Count }
}
$events = @($events)

# ---------------------------------------------------------------- 6. destinations

$used = @{}
foreach ($r in ($rows | Sort-Object Date)) {
    if ($r.Action -ne 'Copy') { continue }
    $y = $r.Date.ToString('yyyy')
    $dir = switch ($r.Category) {
        'Screenshot' { Join-Path $Destination "_Screenshots\$y" }
        'WhatsApp'   { Join-Path $Destination "_WhatsApp\$y" }
        default      { if ($r.Event) { Join-Path $Destination "$y\$($r.Event)" } else { Join-Path $Destination "$y\$($r.Date.ToString('yyyy-MM'))" } }
    }
    $base = '{0}_{1}' -f $r.Date.ToString('yyyy-MM-dd_HHmmss'), $r.File.BaseName
    $dest = Join-Path $dir ($base + $r.File.Extension)
    $k = 2
    while ($used.ContainsKey($dest.ToLower())) { $dest = Join-Path $dir ('{0}_{1}{2}' -f $base, $k, $r.File.Extension); $k++ }
    $used[$dest.ToLower()] = $true
    $r.Destination = $dest
}

# ---------------------------------------------------------------- 7. reports

$planFile = Join-Path $ReportFolder "plan-$tag.csv"
$rows | Sort-Object Date | ForEach-Object {
    [pscustomobject]@{
        Taken = $_.Date.ToString('yyyy-MM-dd HH:mm:ss'); DateFrom = $_.DateSource; Category = $_.Category
        Action = $_.Action; Source = $_.File.FullName; Destination = $_.Destination
        SizeMB = [math]::Round($_.File.Length / 1MB, 1); Camera = $_.Camera; Notes = $_.Notes
    }
} | Export-Csv -LiteralPath $planFile -NoTypeInformation -Encoding UTF8
$events | Export-Csv -LiteralPath $eventsFile -NoTypeInformation -Encoding UTF8

$copy = @($rows | Where-Object Action -eq 'Copy')
$copyBytes = 0; foreach ($r in $copy) { $copyBytes += $r.File.Length }
$sb = New-Object Text.StringBuilder
[void]$sb.AppendLine("Photo organiser - $(if ($Apply) { 'COPY RUN' } else { 'DRY RUN (nothing changed)' }) - year: $tag")
[void]$sb.AppendLine("Source:      $($Source -join '; ')")
[void]$sb.AppendLine("Destination: $Destination")
[void]$sb.AppendLine('')
[void]$sb.AppendLine("Files found:        $($rows.Count)")
foreach ($c in ($rows | Group-Object Category | Sort-Object Count -Descending)) { [void]$sb.AppendLine(('  {0,-12} {1,6}' -f $c.Name, $c.Count)) }
[void]$sb.AppendLine("Exact duplicates:   $dupCount ($(Format-Size $dupBytes)) - not copied")
[void]$sb.AppendLine("To copy:            $($copy.Count) files, $(Format-Size $copyBytes)")
[void]$sb.AppendLine('')
[void]$sb.AppendLine('Where the dates came from (FileDate is the least reliable):')
foreach ($c in ($rows | Group-Object DateSource | Sort-Object Count -Descending)) { [void]$sb.AppendLine(('  {0,-12} {1,6}' -f $c.Name, $c.Count)) }
[void]$sb.AppendLine("  (HEIC time check against JPEGs: utc=$utcVotes local=$localVotes)")
[void]$sb.AppendLine('')
[void]$sb.AppendLine('Per month:')
foreach ($m in ($rows | Group-Object { $_.Date.ToString('yyyy-MM') } | Sort-Object Name)) { [void]$sb.AppendLine(('  {0}  {1,6}' -f $m.Name, $m.Count)) }
[void]$sb.AppendLine('')
[void]$sb.AppendLine("Events ($($events.Count), at least $MinEventSize files with no gap over $EventGapHours h):")
foreach ($e in $events) { [void]$sb.AppendLine(('  {0,-25} {1,5} files  {2}' -f $e.Folder, $e.Files, $e.Name)) }
[void]$sb.AppendLine('')
[void]$sb.AppendLine("Plan:   $planFile")
[void]$sb.AppendLine("Events: $eventsFile  <- type names in the Name column, then run again")
$summary = $sb.ToString()
$summaryFile = Join-Path $ReportFolder "summary-$tag.txt"
Set-Content -LiteralPath $summaryFile -Value $summary -Encoding UTF8
Write-Host ''
Write-Host $summary

# ---------------------------------------------------------------- 8. copy (only with -Apply)

if (-not $Apply) {
    Write-Host 'Dry run only. Nothing was copied. Check the plan, then run again with -Apply.' -ForegroundColor Yellow
    return
}

$done = 0; $skipped = 0; $failed = 0; $i = 0
foreach ($r in $copy) {
    $i++
    if ($i % 10 -eq 0) { Write-Progress -Activity 'Copying' -Status "$i of $($copy.Count)" -PercentComplete (100 * $i / $copy.Count) }
    try {
        if (Test-Path -LiteralPath $r.Destination) {
            if ((Get-Item -LiteralPath $r.Destination).Length -eq $r.File.Length) { $skipped++; continue }
            throw "A different file already exists at $($r.Destination)"
        }
        New-Item -ItemType Directory -Force -Path (Split-Path $r.Destination) | Out-Null
        Copy-Item -LiteralPath $r.File.FullName -Destination $r.Destination
        $done++
    } catch {
        $failed++
        Write-Warning "$($r.File.FullName): $($_.Exception.Message)"
    }
}
Write-Progress -Activity 'Copying' -Completed
Write-Host "Copied $done, already there $skipped, failed $failed. Originals were not touched." -ForegroundColor Green
