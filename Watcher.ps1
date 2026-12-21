param([switch]$Check, [string]$Catalog, [switch]$Preview, [string]$ResultPath, [string]$ConfigPath, [switch]$Cloud, [switch]$Scheduled, [switch]$TestNotification, [switch]$ManualReport)

$ErrorActionPreference = 'Stop'
$script:branches = [ordered]@{
    'Scene - District 5' = 'https://district5.scenecinemas.com/branches/scene-district-5.html'
    'Scene - Cairo Festival City' = 'https://cfc.scenecinemas.com/branches/scene-cairo-festival-city.html'
    'VOX - Mall of Egypt' = 'https://egy.voxcinemas.com/showtimes'
    'VOX - City Centre Almaza' = 'https://egy.voxcinemas.com/showtimes'
    'VOX - City Centre Alexandria' = 'https://egy.voxcinemas.com/showtimes'
}
$script:dataPath = if ($env:CINEMA_WATCHER_DATA) { $env:CINEMA_WATCHER_DATA } else { Join-Path $env:LOCALAPPDATA 'Cinema Watcher' }
$script:settingsPath = Join-Path $script:dataPath 'watch-settings.json'
$script:statusPath = Join-Path $script:dataPath 'watch-status.txt'
$script:sentPath = Join-Path $script:dataPath 'watch-sent.json'
$script:schedulePath = Join-Path $script:dataPath 'watch-schedule.txt'
$script:invariant = [Globalization.CultureInfo]::InvariantCulture
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Save-Text($Path, $Text) {
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $temp = "$Path.$PID.tmp"
    [IO.File]::WriteAllText($temp, $Text, [Text.Encoding]::UTF8)
    if ([IO.File]::Exists($Path)) {
        $backup = "$temp.bak"
        [IO.File]::Replace($temp, $Path, $backup)
        [IO.File]::Delete($backup)
    }
    else { [IO.File]::Move($temp, $Path) }
}

function Get-CairoNow {
    $zone = if ($env:OS -eq 'Windows_NT') { 'Egypt Standard Time' } else { 'Africa/Cairo' }
    [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId([DateTimeOffset]::Now, $zone).DateTime
}

function Format-CheckInterval([int]$MinutePart, [int]$SecondPart) {
    if (!$MinutePart) { return "$SecondPart sec" }
    if (!$SecondPart) { return "$MinutePart min" }
    "$MinutePart min $SecondPart sec"
}

function Get-CloudScheduleSlot($Watch, [datetime]$CairoNow, [DateTimeOffset]$UtcNow) {
    if ($Watch.CloudDailyTime) {
        $target = [datetime]::ParseExact($Watch.CloudDailyTime, 'HH:mm', $script:invariant).TimeOfDay
        $due = $CairoNow.Date + $target
        if ($CairoNow -lt $due) {
            $due = $due.AddDays(-1)
            if (($CairoNow - $due).TotalMinutes -ge 20) { return }
        }
        return 'daily-' + $due.ToString('yyyy-MM-dd', $script:invariant)
    }
    $interval = if ($null -eq $Watch.CloudIntervalMinutes) { 15 } else { [int]$Watch.CloudIntervalMinutes }
    if ($interval -lt 1 -or $interval -gt 1440) {
        throw 'Cloud check interval must be between 1 and 1440 whole minutes.'
    }
    'interval-' + [Math]::Floor($UtcNow.ToUnixTimeSeconds() / (60 * $interval)).ToString($script:invariant)
}

function Get-Html($Url, [switch]$Raw) {
    $temp = [IO.Path]::GetTempFileName()
    try {
        $curl = if ($env:OS -eq 'Windows_NT') { Join-Path $env:SystemRoot 'System32\curl.exe' } else { 'curl' }
        & $curl --silent --show-error --fail --location --proto '=https' --max-time 18 --output $temp $Url
        if ($LASTEXITCODE -ne 0) { throw "Cinema request failed (curl exit $LASTEXITCODE): $Url" }
        $page = [IO.File]::ReadAllText($temp, [Text.Encoding]::UTF8)
        if ($Raw) { $page } else { [Net.WebUtility]::HtmlDecode($page) }
    } finally { [IO.File]::Delete($temp) }
}

function Get-Text($Html) {
    (($Html -replace '<[^>]*>', '') -replace '\s+', ' ').Trim()
}

function Get-SceneProgram($Branch) {
    $slug = if ($Branch -eq 'Scene - District 5') { 'd5' } else { 'cfc' }
    $page = Get-Html "https://scenecinemas.com/english/$slug" -Raw
    $embedded = [regex]::Match($page, '(?m)^window\.SCENE_BRANCH_PROGRAM\s*=\s*(\{[^\r\n]+\});')
    if (!$embedded.Success) { throw 'Scene showtime data could not be read.' }
    $program = ConvertFrom-Json $embedded.Groups[1].Value
    if ($program.branch -ne $slug -or !$program.week) { throw 'Scene returned an unexpected cinema program.' }
    $program
}

function Read-Scene($Program, [uri]$Base, [ref]$BookingStatus) {
    if ($Program.online_orders -isnot [bool]) { throw 'Scene returned an invalid online booking status.' }
    if (!$Program.online_orders) {
        if ($BookingStatus) { $BookingStatus.Value = 'Scene has paused online bookings for this location. No alert sent.' }
        return
    }
    foreach ($film in $Program.films) {
        foreach ($day in $film.days.PSObject.Properties) {
            $date = [datetime]::ParseExact($day.Name, 'yyyy-MM-dd', $script:invariant)
            foreach ($group in $day.Value) {
                foreach ($label in $group.times) {
                    $eventId = $group.event_ids.PSObject.Properties[$label].Value
                    $seats = $group.seats.PSObject.Properties[$label].Value
                    if ($eventId -notmatch '\A[a-f0-9]+\z' -or $seats.sold -or $seats.left -eq 0) { continue }
                    $time = [datetime]::ParseExact(($label -replace '\s',''), 'h:mmtt', $script:invariant)
                    $starts = $date + $time.TimeOfDay
                    if ($time.Hour -lt 6) { $starts = $starts.AddDays(1) }
                    [pscustomobject]@{
                        Film = $film.title; Experience = $group.format; Starts = $starts
                        Url = [uri]::new($Base, "/showtime-$eventId").AbsoluteUri
                    }
                }
            }
        }
    }
}

function Read-Vox($Html, [datetime]$Day, [uri]$Base, $Cinema) {
    $dateKey = $Day.ToString('yyyyMMdd', $script:invariant)
    if ($Html -notmatch "name=`"d`"\s+value=`"$dateKey`"") { throw 'VOX returned listings for a different date.' }
    foreach ($movie in [regex]::Matches($Html, '(?s)<article\s+class="movie-compare"[^>]*>(.*?)</article>')) {
        $film = [regex]::Match($movie.Value, '(?s)<h2>(.*?)</h2>')
        if (!$film.Success) { continue }
        foreach ($branch in [regex]::Matches($movie.Value, '(?s)<h3[^>]*>(?<name>.*?)</h3>(?<shows>.*?)(?=<h3\b|</article>)')) {
            if ((Get-Text $branch.Groups['name'].Value) -ne $Cinema) { continue }
            foreach ($group in [regex]::Matches($branch.Groups['shows'].Value, '(?s)<strong>(?<format>.*?)</strong>\s*<ol>(?<links>.*?)</ol>')) {
                foreach ($link in [regex]::Matches($group.Groups['links'].Value, '<a\b(?<attributes>[^>]*\bhref="(?<url>[^"]+)"[^>]*)>\s*(?<time>\d{1,2}:\d{2}\s*[AP]M)\s*</a>', 'IgnoreCase')) {
                    New-Showtime (Get-Text $film.Groups[1].Value) (Get-Text $group.Groups['format'].Value) $Day $link $Base '/booking/\d+-\d+'
                }
            }
        }
    }
}

function New-Showtime($Film, $Experience, $Day, $Link, $Base, $BookingPath) {
    if ($Link.Groups['attributes'].Value -match '\b(?:disabled|sold[-_ ]?out|unavailable)\b') { return }
    $url = [uri]::new($Base, $Link.Groups['url'].Value)
    if ($url.Scheme -ne 'https' -or $url.Host -ne $Base.Host -or $url.AbsolutePath -notmatch "^$BookingPath$") { return }
    $time = [datetime]::ParseExact(($Link.Groups['time'].Value -replace '\s',''), 'h:mmtt', $script:invariant)
    $starts = $Day.Date + $time.TimeOfDay
    [pscustomobject]@{ Film = $Film; Experience = $Experience; Starts = $starts; Url = $url.AbsoluteUri }
}

function Get-Films($Branch) {
    $url = $script:branches[$Branch]
    if (!$url) { throw 'Choose a cinema.' }
    if ($Branch.StartsWith('VOX')) {
        $html = Get-Html $url
        if ($html -notmatch 'name="m"') { throw 'VOX movie choices could not be read.' }
        [regex]::Matches($html, '(?s)name="m"\s+value="[^"]+"[^>]*>\s*<span>(.*?)</span>') |
            ForEach-Object { (Get-Text $_.Groups[1].Value) -replace '^\(Arabic\)\s+', '' }
    } else {
        (Get-SceneProgram $Branch).films.title
    }
}

function Get-Listings($Watch, [ref]$BookingStatus) {
    $base = [uri]$script:branches[$Watch.Branch]
    if (!$Watch.Branch.StartsWith('VOX')) {
        Read-Scene (Get-SceneProgram $Watch.Branch) $base $BookingStatus
        return
    }

    $html = Get-Html $base.AbsoluteUri
    $calendar = [regex]::Match($html, '(?s)<nav\s+class="date-filter"[^>]*>.*?</nav>')
    $current = [regex]::Match($html, 'name="d"\s+value="(\d{8})"')
    $dayKeys = @([regex]::Matches($calendar.Value, '\?d=(\d{8})') | ForEach-Object { $_.Groups[1].Value })
    if ($current.Success) { $dayKeys += $current.Groups[1].Value }
    if (!$dayKeys.Count) { throw "VOX's showtime calendar could not be read." }
    $today = (Get-CairoNow).ToString('yyyyMMdd', $script:invariant)
    $wanted = $Watch.Date -replace '-', ''
    foreach ($key in ($dayKeys | Sort-Object -Unique)) {
        if ($key -lt $today -or ($wanted -and $key -ne $wanted)) { continue }
        $day = [datetime]::ParseExact($key, 'yyyyMMdd', $script:invariant)
        $page = if ($key -eq $current.Groups[1].Value) { $html } else { Get-Html ($base.AbsoluteUri + '?d=' + $key) }
        Read-Vox $page $day $base ($Watch.Branch -replace '^VOX - ', '')
    }
}

function Find-Matches($Watch, $Listings, $Now = (Get-CairoNow)) {
    $normalize = { param($Name) (($Name -replace '[^\p{L}\p{N}]+', ' ').Trim()) }
    $titleKey = { param($Title) ((($Title -replace '^\(Arabic\)\s+', '') -replace '\s+', ' ').Trim().Normalize()) }
    $film = & $titleKey $Watch.Film
    $experience = & $normalize $Watch.Experience
    if ($Watch.Branch -eq 'Scene - District 5' -and $experience -eq 'IMAX') { $experience = 'IMAX with Laser' }
    $Listings | Where-Object {
        $_.Starts -gt $Now -and [string]::Equals((& $titleKey $_.Film), $film, [StringComparison]::OrdinalIgnoreCase) -and
        (!$experience -or $experience -eq 'Any' -or (& $normalize $_.Experience) -eq $experience) -and
        (!$Watch.Date -or $_.Starts.ToString('yyyy-MM-dd') -eq $Watch.Date) -and
        (!$Watch.Time -or $_.Starts.ToString('HH:mm') -eq $Watch.Time)
    } | Sort-Object Starts, Url -Unique
}

function Send-Ntfy($Topic, $Message, $Headers) {
    if ($Topic -cnotmatch '\A[A-Za-z0-9_-]{1,64}\z') { throw 'Enter a valid ntfy topic.' }
    Invoke-WebRequest -UseBasicParsing -TimeoutSec 12 -MaximumRedirection 0 -Method Post -Uri ('https://ntfy.sh/' + $Topic) `
        -ContentType 'text/plain; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($Message)) -Headers $Headers | Out-Null
}

function Send-TestNotification($Topic) {
    Send-Ntfy $Topic 'This is a delivery test from Cinema Watcher. No ticket availability is being announced.' `
        @{Title='Cinema Watcher test'; Priority='default'; Tags='test_tube'}
    'ntfy accepted the test notification. Check your subscribed device for Cinema Watcher test.'
}

function Read-CloudWatchConfig($Content) {
    if (!$Content) { throw 'Set the CINEMA_WATCH_CONFIG Actions secret to enable cloud checks.' }
    try {
        $json = $Content.Trim().TrimStart([char]0xFEFF)
        if ($json.StartsWith('v1:', [StringComparison]::Ordinal)) {
            $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($json.Substring(3)))
        }
        $config = ConvertFrom-Json -InputObject $json
        if ($config -isnot [pscustomobject]) { throw 'Expected a single settings object.' }
        $config
    } catch {
        throw 'CINEMA_WATCH_CONFIG is invalid. Save the watch again from Cinema Watcher.'
    }
}

function Send-ManualReport($Watch, $Showtimes) {
    if (!$Showtimes.Count) {
        return "No bookable showtimes matched $($Watch.Film) at $($Watch.Branch). No alert sent."
    }
    $message = "$($Watch.Film) | $($Watch.Branch)"
    $headers = @{Title='Matching showtimes found'; Priority='high'; Tags='clapper,ticket'; Click=$Showtimes[0].Url}
    $lines = @($Showtimes | Select-Object -First 5 | ForEach-Object {
        '{0:yyyy-MM-dd HH:mm} Cairo | {1}' -f $_.Starts, $_.Experience
    })
    $message += "`n$($Showtimes.Count) bookable showtime(s) match your filters.`n"
    if ($Showtimes.Count -gt $lines.Count) { $message += "First $($lines.Count) showtimes:`n" }
    $message += $lines -join "`n"
    $message += "`nTap to book the first showtime."
    Send-Ntfy $Watch.Topic $message $headers
    "$($Showtimes.Count) matching showtime(s). Alert sent to ntfy."
}

function Invoke-Watch($ScheduledWatch) {
    $reportNow = $ManualReport -and !$Preview -and !$Scheduled
    $lock = $null
    $locked = $false
    try {
        if (!$reportNow) {
            $lockName = if ($env:OS -eq 'Windows_NT') { 'Local\CinemaWatcher-' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value } else { 'CinemaWatcher' }
            $lock = [Threading.Mutex]::new($false, $lockName)
            try { $locked = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
            if (!$locked) { return 'A check is already running.' }
        }
        if ($ScheduledWatch) {
            $watch = $ScheduledWatch
        } elseif ($Cloud) {
            $watch = Read-CloudWatchConfig $env:CINEMA_WATCH_CONFIG
        } else {
            $config = if ($ConfigPath) { $ConfigPath } else { $script:settingsPath }
            $watch = Get-Content -LiteralPath $config -Raw -Encoding UTF8 | ConvertFrom-Json
        }
        if (!$script:branches[$watch.Branch] -or !$watch.Film -or $watch.Topic -cnotmatch '\A[A-Za-z0-9_-]{1,64}\z') { throw 'Watch settings require a supported Branch, Film, and valid ntfy Topic.' }
        if ($watch.Date) { $null = [datetime]::ParseExact($watch.Date, 'yyyy-MM-dd', $script:invariant) }
        if ($watch.Time) { $null = [datetime]::ParseExact($watch.Time, 'HH:mm', $script:invariant) }
        $slotKey = $null
        if ($Cloud -and $Scheduled -and !$ScheduledWatch) {
            $utcNow = [DateTimeOffset]::UtcNow
            $cairoNow = [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId($utcNow, 'Africa/Cairo').DateTime
            $slot = Get-CloudScheduleSlot $watch $cairoNow $utcNow
            if (!$slot) { return 'The daily Cairo check time has not arrived.' }
            $slotKey = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
                [Text.Encoding]::UTF8.GetBytes("$slot|${env:CINEMA_WATCH_CONFIG}")))
            if ((Test-Path -LiteralPath $script:schedulePath) -and
                ((Get-Content -LiteralPath $script:schedulePath -Raw -Encoding UTF8).Trim() -eq $slotKey)) {
                return 'This cloud check interval has already been processed.'
            }
        }
        $bookingStatus = $null
        $found = @(Find-Matches $watch @(Get-Listings $watch ([ref]$bookingStatus)))
        if ($bookingStatus) {
            if ($slotKey -and !$Preview) { Save-Text $script:schedulePath $slotKey }
            return $bookingStatus
        }
        if ($reportNow) { return Send-ManualReport $watch $found }
        if (!$found.Count) {
            if ($slotKey -and !$Preview) { Save-Text $script:schedulePath $slotKey }
            return 'No matching bookable showtimes found.'
        }
        if ($Preview -and $Cloud) { return "$($found.Count) matching showtime(s). Preview did not send alerts." }
        if ($Preview) {
            return (($found | ForEach-Object { '{0:yyyy-MM-dd HH:mm} | {1} | {2}' -f $_.Starts, $_.Experience, $_.Url }) -join "`r`n")
        }
        $sent = @{}
        if (Test-Path -LiteralPath $script:sentPath) {
            $record = Get-Content -LiteralPath $script:sentPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($property in $record.PSObject.Properties) {
                if ([datetime]$property.Value -ge (Get-CairoNow).AddDays(-1)) { $sent[$property.Name] = $property.Value }
            }
        }
        $count = 0
        foreach ($show in $found) {
            $key = "$($watch.Topic)|$($show.Url)"
            if ($sent.ContainsKey($key)) { continue }
            if ($Cloud) {
                $key = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($key)))
                if ($sent.ContainsKey($key)) { continue }
            }
            $message = "{0} | {1} | {2} | {3:yyyy-MM-dd HH:mm} Cairo. Tap to book." -f $show.Film, $watch.Branch, $show.Experience, $show.Starts
            try {
                Send-Ntfy $watch.Topic $message @{Title='TICKETS ARE LIVE!'; Priority='high'; Tags='clapper,ticket'; Click=$show.Url}
            } catch {
                if ($Cloud) { throw 'ntfy did not accept the notification. The showtime can retry on the next check.' }
                throw
            }
            $sent[$key] = $show.Starts.ToString('s')
            Save-Text $script:sentPath (ConvertTo-Json -InputObject $sent -Compress)
            $count++
        }
        if ($slotKey) { Save-Text $script:schedulePath $slotKey }
        "$($found.Count) matching showtime(s). Sent $count new ntfy alert(s)."
    } finally {
        if ($locked) { $lock.ReleaseMutex() }
        if ($lock) { $lock.Dispose() }
    }
}

function Invoke-ScheduledChecks {
    # Cloudflare and Task Scheduler wake the worker once a minute. Carry the next
    # due time across runs so mixed intervals such as 1 min 30 sec stay aligned.
    if ($Cloud) {
        $content = $env:CINEMA_WATCH_CONFIG
        $watch = Read-CloudWatchConfig $content
        $minutePart = [int]$watch.CloudIntervalMinutes
    } else {
        $content = Get-Content -LiteralPath $script:settingsPath -Raw -Encoding UTF8
        $watch = ConvertFrom-Json -InputObject $content
        $minutePart = [int]$watch.Minutes
    }
    if (!$watch.Seconds -or $watch.CloudDailyTime) { return Invoke-Watch }
    $secondsPart = [int]$watch.Seconds
    if ($minutePart -lt 0 -or $minutePart -ge 1440 -or $secondsPart -lt 1 -or $secondsPart -gt 59) {
        throw 'Invalid check interval. Use 0 to 1439 minutes and 1 to 59 seconds.'
    }
    $intervalMs = 1000 * (60 * $minutePart + $secondsPart)
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { $id = [Convert]::ToBase64String($hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($content))) }
    finally { $hasher.Dispose() }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $end = $now + 60000
    $due = $now
    if (Test-Path -LiteralPath $script:schedulePath) {
        $previous = (Get-Content -LiteralPath $script:schedulePath -Raw -Encoding UTF8) -split ':'
        if ($previous[0] -ceq $id -and $previous[1] -match '^\d+$') { $due = [long]$previous[1] }
    }
    if (!$Cloud) {
        $scheduler = New-Object -ComObject Schedule.Service
        $scheduler.Connect()
    }
    $count = 0
    while ($due -lt $end) {
        $wait = $due - [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]$wait) }
        if (!$Cloud) {
            # A stopped or replaced task must not keep polling from an older process.
            if ((Get-Content -LiteralPath $script:settingsPath -Raw -Encoding UTF8) -cne $content) { break }
            if (!$scheduler.GetFolder('\').GetTask('Cinema Watcher').Enabled) { break }
        }
        $started = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        if ($started -ge $end) { break }
        $latest = Invoke-Watch $watch
        $count++
        $due = $started + $intervalMs
        Save-Text $script:schedulePath "${id}:$due"
        if ($Cloud) { Write-Host $latest }
    }
    if (!$count) { return 'Waiting for the next scheduled check.' }
    "$count check(s) completed. $latest"
}

if ($Check -or $Catalog -or $TestNotification) {
    $destination = if ($ResultPath) { $ResultPath } else { $script:statusPath }
    try {
        if ($Catalog) {
            $films = @(Get-Films $Catalog | Where-Object { $_ } | Sort-Object -Unique)
            if (!$films.Count) { throw 'No films were found. You can type a film title.' }
            Save-Text $destination (ConvertTo-Json -InputObject $films -Compress)
        } else {
            $result = if ($TestNotification) {
                $testSettings = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
                Send-TestNotification $testSettings.Topic
            } elseif (!$Preview -and !$ManualReport -and (($Cloud -and $Scheduled) -or (!$Cloud -and !$ConfigPath))) {
                Invoke-ScheduledChecks
            } else { Invoke-Watch }
            Save-Text $destination ("{0:yyyy-MM-dd HH:mm:ss} Cairo  {1}" -f (Get-CairoNow), $result)
            Write-Output $result
        }
        exit 0
    } catch {
        $message = "{0:yyyy-MM-dd HH:mm:ss} Cairo  Error: {1}" -f (Get-CairoNow), $_.Exception.Message
        Save-Text $destination $message
        [Console]::Error.WriteLine($message)
        exit 1
    }
}
