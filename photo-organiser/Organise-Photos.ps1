<#
.SYNOPSIS
  Organise photos and videos into place, event and date folders.

.DESCRIPTION
  DRY RUN BY DEFAULT: the script only reads your files and writes a plan.
  Nothing is copied, moved, renamed or deleted unless you add -Apply.
  Even with -Apply it only COPIES into -Destination; the originals stay where they are.

  Layout it builds:
    <Destination>\2026\2026-08-03 - 2026-08-10 Palma, Spain\   trips: photos taken away from home
    <Destination>\2026\2026-05-12\                              big days at home (many photos close in time)
    <Destination>\2026\2026-05\                                 everything else, by month
    <Destination>\_Screenshots\2026\
    <Destination>\_WhatsApp\2026\
  File names become  2026-08-03_141205_IMG_1234.HEIC  (date taken + original name).
  Exact duplicates are listed, not copied.

  Home is the place where most photos were taken (or give -HomeLocation "lat,lon").
  Place names: only with -LookupPlaces. That sends a few coordinates per trip (never home)
  to OpenStreetMap's free lookup service. Without it, trips are called "Trip" and the
  events file has a map link for each one so you can name them yourself.

  Reports go to Documents\PhotoOrganiser:
    plan-<year>.csv     one line per file: source, destination, date, where the date came from, action
    events-<year>.csv   trips and events; type a name in the Name column and the next run uses it
    summary-<year>.txt  the totals

.EXAMPLE
  Dry run for 2026, with place names:
  powershell -ExecutionPolicy Bypass -File .\Organise-Photos.ps1 -Source "\\MYCLOUD\Share\Phone backup" -Destination "\\MYCLOUD\Share\Photos" -Year 2026 -LookupPlaces

.EXAMPLE
  Same, but really copy:
  powershell -ExecutionPolicy Bypass -File .\Organise-Photos.ps1 -Source "\\MYCLOUD\Share\Phone backup" -Destination "\\MYCLOUD\Share\Photos" -Year 2026 -LookupPlaces -Apply
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string[]]$Source,
    [Parameter(Mandatory = $true)][string]$Destination,
    [int]$Year = 0,                    # 0 = every year
    [string]$HomeLocation = '',        # "lat,lon"; empty = where most photos were taken
    [double]$HomeRadiusKm = 30,        # closer than this counts as home
    [double]$EventGapHours = 12,       # at home, a gap longer than this starts a new event
    [double]$TripGapHours = 96,        # away, a gap longer than this starts a new trip (photos at home also end it)
    [int]$MinEventSize = 15,           # smaller home groups go to the month folder
    [int]$MinTripSize = 5,             # smaller trips go to the month folder
    [switch]$LookupPlaces,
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

function Get-Rational([byte[]]$v, [int]$i) {
    $num = [BitConverter]::ToUInt32($v, $i * 8); $den = [BitConverter]::ToUInt32($v, $i * 8 + 4)
    if ($den -eq 0) { return 0.0 }
    return [double]$num / $den
}

function Get-JpegInfo([string]$path) {
    # Reads the JPEG header: DateTimeOriginal (exact time the camera recorded) and GPS.
    $out = @{ Date = $null; Lat = $null; Lon = $null }
    $fs = $null; $img = $null
    try {
        $fs  = [IO.File]::OpenRead($path)
        $img = [Drawing.Image]::FromStream($fs, $false, $false)
        $ids = $img.PropertyIdList
        foreach ($id in 36867, 36868, 306) {
            if ($ids -contains $id) {
                $s = [Text.Encoding]::ASCII.GetString($img.GetPropertyItem($id).Value).Trim([char]0, ' ')
                $d = [datetime]::MinValue
                if ([datetime]::TryParseExact($s, 'yyyy:MM:dd HH:mm:ss', $inv, 'None', [ref]$d) -and $d.Year -gt 1990) { $out.Date = $d; break }
            }
        }
        if (($ids -contains 2) -and ($ids -contains 4)) {
            $la = $img.GetPropertyItem(2).Value; $lo = $img.GetPropertyItem(4).Value
            $lat = (Get-Rational $la 0) + (Get-Rational $la 1) / 60 + (Get-Rational $la 2) / 3600
            $lon = (Get-Rational $lo 0) + (Get-Rational $lo 1) / 60 + (Get-Rational $lo 2) / 3600
            if (($ids -contains 1) -and [char]$img.GetPropertyItem(1).Value[0] -eq 'S') { $lat = -$lat }
            if (($ids -contains 3) -and [char]$img.GetPropertyItem(3).Value[0] -eq 'W') { $lon = -$lon }
            if ($lat -ne 0 -or $lon -ne 0) { $out.Lat = $lat; $out.Lon = $lon }
        }
    } catch { }
    finally { if ($img) { $img.Dispose() }; if ($fs) { $fs.Dispose() } }
    return $out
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

function Get-ShellGps($item) {
    # HEIC and other formats: let Windows read the GPS.
    $lat = Get-ShellProp $item 'System.GPS.LatitudeDecimal'
    $lon = Get-ShellProp $item 'System.GPS.LongitudeDecimal'
    if ($lat -is [double] -and $lon -is [double]) { return @($lat, $lon) }
    $la = Get-ShellProp $item 'System.GPS.Latitude'; $lo = Get-ShellProp $item 'System.GPS.Longitude'
    if ($la -and $lo -and @($la).Count -ge 3 -and @($lo).Count -ge 3) {
        $lat = $la[0] + $la[1] / 60 + $la[2] / 3600; $lon = $lo[0] + $lo[1] / 60 + $lo[2] / 3600
        if ("$(Get-ShellProp $item 'System.GPS.LatitudeRef')" -like 'S*') { $lat = -$lat }
        if ("$(Get-ShellProp $item 'System.GPS.LongitudeRef')" -like 'W*') { $lon = -$lon }
        return @($lat, $lon)
    }
    return $null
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

function Get-DistanceKm([double]$lat1, [double]$lon1, [double]$lat2, [double]$lon2) {
    $r = [math]::PI / 180
    $a = [math]::Pow([math]::Sin(($lat2 - $lat1) * $r / 2), 2) +
         [math]::Cos($lat1 * $r) * [math]::Cos($lat2 * $r) * [math]::Pow([math]::Sin(($lon2 - $lon1) * $r / 2), 2)
    return 12742 * [math]::Asin([math]::Min(1.0, [math]::Sqrt($a)))
}

function Get-Cell([double]$lat, [double]$lon) { return '{0},{1}' -f [math]::Round($lat, 1).ToString($inv), [math]::Round($lon, 1).ToString($inv) }

$placeCacheFile = Join-Path $ReportFolder 'places-cache.csv'
$placeCache = @{}
if (Test-Path $placeCacheFile) { Import-Csv $placeCacheFile | ForEach-Object { $placeCache[$_.Cell] = $_ } }

function Get-PlaceName([string]$cell) {
    # One lookup per ~10 km square, cached, at most one per second (the service's rule).
    if ($placeCache.ContainsKey($cell)) { return $placeCache[$cell] }
    $p = [pscustomobject]@{ Cell = $cell; City = ''; Country = '' }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $ll  = $cell.Split(',')
        $url = "https://nominatim.openstreetmap.org/reverse?format=jsonv2&zoom=10&accept-language=en&lat=$($ll[0])&lon=$($ll[1])"
        Start-Sleep -Milliseconds 1100
        $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -UserAgent 'PhotoOrganiserScript/1.0' -TimeoutSec 20
        $j = [Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray()) | ConvertFrom-Json
        $a = $j.address
        $p.City    = @($a.city, $a.town, $a.village, $a.municipality, $a.county, $a.state) | Where-Object { $_ } | Select-Object -First 1
        $p.Country = "$($a.country)"
    } catch { Write-Warning "Place lookup failed for $cell : $($_.Exception.Message)" }
    $placeCache[$cell] = $p
    return $p
}

function Format-Size([double]$bytes) {
    if ($bytes -ge 1GB) { return '{0:N1} GB' -f ($bytes / 1GB) }
    return '{0:N0} MB' -f ($bytes / 1MB)
}

function Get-SafeName([string]$s) { return ($s -replace '[\\/:*?"<>|]', '-').Trim(' ', '.') }

# ---------------------------------------------------------------- 1. find files

Write-Host "Scanning $($Source -join ', ') ..."
$minWrite = if ($Year -gt 0) { (Get-Date -Year $Year -Month 1 -Day 1).Date.AddDays(-2) } else { [datetime]::MinValue }
$files = foreach ($src in $Source) {
    Get-ChildItem -LiteralPath $src -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
        $ext = $_.Extension.ToLower()
        ($photoExt -contains $ext -or $videoExt -contains $ext) -and
        -not ($_.FullName + '\').StartsWith($destFull, [StringComparison]::OrdinalIgnoreCase) -and
        # A photo taken in $Year can't have been saved before $Year, so this cheap test skips older files.
        ($_.LastWriteTime -ge $minWrite -or ($Year -gt 0 -and $_.Name -match "$Year"))
    }
}
$files = @($files)
Write-Host "$($files.Count) candidate files. Reading dates and locations..."

# ---------------------------------------------------------------- 2. read dates, GPS and details

# Windows returns HEIC "date taken" in UTC. Check that against JPEGs (where the exact date is known) before trusting it.
$utcVotes = 0; $localVotes = 0
$rows = New-Object System.Collections.Generic.List[object]
$i = 0
foreach ($f in $files) {
    $i++
    if ($i % 25 -eq 0) { Write-Progress -Activity 'Reading dates and locations' -Status "$i of $($files.Count)" -PercentComplete (100 * $i / $files.Count) }

    $ext  = $f.Extension.ToLower()
    $item = Get-ShellItem $f
    $date = $null; $src = $null; $rawPhoto = $null; $lat = $null; $lon = $null

    if ($ext -in '.jpg', '.jpeg') {
        $info = Get-JpegInfo $f.FullName
        $lat = $info.Lat; $lon = $info.Lon
        if ($info.Date) {
            $date = $info.Date; $src = 'EXIF'
            if (($utcVotes + $localVotes) -lt 40) {
                $raw = Get-ShellProp $item 'System.Photo.DateTaken'
                if ($raw -is [datetime]) {
                    if ([math]::Abs(($raw.ToLocalTime() - $date).TotalMinutes) -lt 2) { $utcVotes++ }
                    elseif ([math]::Abs(($raw - $date).TotalMinutes) -lt 2) { $localVotes++ }
                }
            }
        }
    } elseif ($photoExt -contains $ext) {
        $g = Get-ShellGps $item
        if ($g) { $lat = $g[0]; $lon = $g[1] }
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
        File = $f; Ext = $ext; Date = $date; RawPhoto = $rawPhoto; DateSource = $src; Lat = $lat; Lon = $lon
        Camera = "$model".Trim(); Category = ''; Notes = ''; Action = 'Copy'; Away = $null; Event = ''; Destination = ''
    })
}
Write-Progress -Activity 'Reading dates and locations' -Completed

$shellIsUtc = $utcVotes -ge $localVotes
foreach ($r in $rows) {
    if ($r.RawPhoto) { $r.Date = if ($shellIsUtc) { $r.RawPhoto.ToLocalTime() } else { $r.RawPhoto } }
}

if ($Year -gt 0) { $rows = @($rows | Where-Object { $_.Date.Year -eq $Year }) } else { $rows = @($rows) }
Write-Host "$($rows.Count) files taken in $tag."

# ---------------------------------------------------------------- 3. categories

$photoNames = @{}
foreach ($r in $rows) { if ($photoExt -contains $r.Ext) { $photoNames[(Join-Path $r.File.DirectoryName $r.File.BaseName).ToLower()] = $r } }

foreach ($r in $rows) {
    $n = $r.File.Name
    if ($n -match '(?i)screenshot|screen shot|captura|bildschirmfoto|schermata' -or ($r.Ext -eq '.png' -and -not $r.Camera)) {
        $r.Category = 'Screenshot'
    } elseif ($n -match '(?i)-WA\d{4}|whatsapp') {
        $r.Category = 'WhatsApp'
    } elseif ($videoExt -contains $r.Ext) {
        $twin = $photoNames[(Join-Path $r.File.DirectoryName $r.File.BaseName).ToLower()]
        if ($twin) {
            $r.Category = 'Photo'; $r.Notes = 'Live Photo video'
            if ($null -eq $r.Lat) { $r.Lat = $twin.Lat; $r.Lon = $twin.Lon }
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

# ---------------------------------------------------------------- 5. home

$main = @($rows | Where-Object { $_.Category -in 'Photo', 'Video' -and $_.Action -eq 'Copy' } | Sort-Object Date)
$withGps = @($main | Where-Object { $null -ne $_.Lat })
$homeLat = $null; $homeLon = $null; $homeFrom = ''
if ($HomeLocation) {
    $hl = $HomeLocation.Split(','); $homeLat = [double]::Parse($hl[0].Trim(), $inv); $homeLon = [double]::Parse($hl[1].Trim(), $inv); $homeFrom = 'given'
} elseif ($withGps.Count -gt 0) {
    $top = $withGps | Group-Object { Get-Cell $_.Lat $_.Lon } | Sort-Object Count -Descending | Select-Object -First 1
    $homeLat = ($top.Group | Measure-Object Lat -Average).Average
    $homeLon = ($top.Group | Measure-Object Lon -Average).Average
    $homeFrom = "most photos ($($top.Count))"
}
if ($null -ne $homeLat) {
    foreach ($r in $withGps) { $r.Away = (Get-DistanceKm $r.Lat $r.Lon $homeLat $homeLon) -gt $HomeRadiusKm }
}

# ---------------------------------------------------------------- 6. trips and events

$eventsFile = Join-Path $ReportFolder "events-$tag.csv"
$names = @{}
if (Test-Path $eventsFile) { Import-Csv $eventsFile | Where-Object { $_.Name } | ForEach-Object { $names[$_.Folder] = $_.Name.Trim() } }

# Walk through time. A photo without GPS belongs to wherever the previous one was.
$groups = New-Object System.Collections.Generic.List[object]
$cur = $null; $curAway = $false; $prev = $null
foreach ($r in $main) {
    $away = if ($null -ne $r.Away) { $r.Away } else { $curAway }
    $gap  = if ($prev) { ($r.Date - $prev.Date).TotalHours } else { 0 }
    $limit = if ($away -and $curAway) { $TripGapHours } else { $EventGapHours }
    if (-not $cur -or $away -ne $curAway -or $gap -gt $limit) {
        $cur = [pscustomobject]@{ Away = $away; Items = [System.Collections.Generic.List[object]]::new() }
        $groups.Add($cur); $curAway = $away
    }
    $cur.Items.Add($r); $prev = $r
}

if ($LookupPlaces) { Write-Host 'Looking up place names for trips...' }
$events = foreach ($g in $groups) {
    $items = $g.Items
    if ($g.Away) { if ($items.Count -lt $MinTripSize) { continue } }
    elseif ($items.Count -lt $MinEventSize) { continue }

    $start = $items[0].Date; $end = $items[$items.Count - 1].Date
    $folder = if ($start.Date -eq $end.Date) { $start.ToString('yyyy-MM-dd') } else { '{0} - {1}' -f $start.ToString('yyyy-MM-dd'), $end.ToString('yyyy-MM-dd') }

    $place = ''; $map = ''
    $gps = @($items | Where-Object { $null -ne $_.Lat })
    if ($g.Away -and $gps.Count -gt 0) {
        $cells = @($gps | Group-Object { Get-Cell $_.Lat $_.Lon } | Sort-Object Count -Descending)
        $c0 = $cells[0].Group[0]
        $map = 'https://www.openstreetmap.org/?mlat={0}&mlon={1}#map=11/{0}/{1}' -f $c0.Lat.ToString('0.####', $inv), $c0.Lon.ToString('0.####', $inv)
        if ($LookupPlaces) {
            $found = foreach ($c in ($cells | Select-Object -First 3)) { Get-PlaceName $c.Name }
            $cities = @($found | Where-Object City | ForEach-Object City | Select-Object -Unique | Select-Object -First 2)
            $countries = @($found | Where-Object Country | ForEach-Object Country | Select-Object -Unique)
            $place = ($cities -join ', ')
            if ($countries.Count -gt 0) { $place = if ($place) { "$place, $($countries -join ' - ')" } else { $countries -join ' - ' } }
        }
        if (-not $place) { $place = 'Trip' }
    } elseif ($g.Away) { $place = 'Trip' }

    $label = if ($names[$folder]) { $names[$folder] } else { $place }
    $full  = Get-SafeName ("$folder $label").Trim()
    foreach ($r in $items) { $r.Event = $full }
    [pscustomobject]@{
        Folder = $folder; Name = $names[$folder]; Kind = $(if ($g.Away) { 'Trip' } else { 'Home event' }); Place = $place
        Start = $start.ToString('yyyy-MM-dd HH:mm'); End = $end.ToString('yyyy-MM-dd HH:mm'); Files = $items.Count; Map = $map
    }
}
$events = @($events)
if ($placeCache.Count -gt 0) { $placeCache.Values | Export-Csv -LiteralPath $placeCacheFile -NoTypeInformation -Encoding UTF8 }

# ---------------------------------------------------------------- 7. destinations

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

# ---------------------------------------------------------------- 8. reports

$planFile = Join-Path $ReportFolder "plan-$tag.csv"
$rows | Sort-Object Date | ForEach-Object {
    [pscustomobject]@{
        Taken = $_.Date.ToString('yyyy-MM-dd HH:mm:ss'); DateFrom = $_.DateSource; Category = $_.Category
        Action = $_.Action; Source = $_.File.FullName; Destination = $_.Destination
        SizeMB = [math]::Round($_.File.Length / 1MB, 1); HasGPS = ($null -ne $_.Lat); Camera = $_.Camera; Notes = $_.Notes
    }
} | Export-Csv -LiteralPath $planFile -NoTypeInformation -Encoding UTF8
$events | Export-Csv -LiteralPath $eventsFile -NoTypeInformation -Encoding UTF8

$copy = @($rows | Where-Object Action -eq 'Copy')
$copyBytes = 0; foreach ($r in $copy) { $copyBytes += $r.File.Length }
$photosOnly = @($main | Where-Object { $photoExt -contains $_.Ext })
$photosGps  = @($photosOnly | Where-Object { $null -ne $_.Lat })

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
[void]$sb.AppendLine("Photos with a location: $($photosGps.Count) of $($photosOnly.Count)")
foreach ($c in ($photosOnly | Group-Object { $_.Ext } | Sort-Object Count -Descending)) {
    $n = @($c.Group | Where-Object { $null -ne $_.Lat }).Count
    [void]$sb.AppendLine(('  {0,-6} {1,6} of {2,6}' -f $c.Name, $n, $c.Count))
}
if ($null -ne $homeLat) {
    [void]$sb.AppendLine(('Home ({0}, within {1} km): https://www.openstreetmap.org/?mlat={2}&mlon={3}#map=11/{2}/{3}' -f $homeFrom, $HomeRadiusKm, $homeLat.ToString('0.###', $inv), $homeLon.ToString('0.###', $inv)))
} else {
    [void]$sb.AppendLine('Home: unknown (no locations found), so no trips. Everything is grouped by date.')
}
[void]$sb.AppendLine('')
[void]$sb.AppendLine('Per month:')
foreach ($m in ($rows | Group-Object { $_.Date.ToString('yyyy-MM') } | Sort-Object Name)) { [void]$sb.AppendLine(('  {0}  {1,6}' -f $m.Name, $m.Count)) }
[void]$sb.AppendLine('')
$trips = @($events | Where-Object Kind -eq 'Trip'); $homeEv = @($events | Where-Object Kind -ne 'Trip')
[void]$sb.AppendLine("Trips ($($trips.Count); away from home, at least $MinTripSize files):")
foreach ($e in $trips) { [void]$sb.AppendLine(('  {0,-25} {1,5} files  {2}' -f $e.Folder, $e.Files, $(if ($e.Name) { $e.Name } else { $e.Place }))) }
[void]$sb.AppendLine("Home events ($($homeEv.Count); at least $MinEventSize files, no gap over $EventGapHours h):")
foreach ($e in $homeEv) { [void]$sb.AppendLine(('  {0,-25} {1,5} files  {2}' -f $e.Folder, $e.Files, $e.Name)) }
$loose = @($main | Where-Object { -not $_.Event }).Count
[void]$sb.AppendLine("Everything else ($loose files) goes into month folders.")
[void]$sb.AppendLine('')
[void]$sb.AppendLine("Plan:   $planFile")
[void]$sb.AppendLine("Events: $eventsFile  <- type names in the Name column, then run again")
$summary = $sb.ToString()
$summaryFile = Join-Path $ReportFolder "summary-$tag.txt"
Set-Content -LiteralPath $summaryFile -Value $summary -Encoding UTF8
Write-Host ''
Write-Host $summary

# ---------------------------------------------------------------- 9. copy (only with -Apply)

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
