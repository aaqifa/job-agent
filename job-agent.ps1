# Job Agent - polls job boards, filters for your profile, pushes new matches to your phone via ntfy.
# Run manually:   powershell -ExecutionPolicy Bypass -File job-agent.ps1
# Options:        -DryRun   (no push notifications, prints matches)
#                 -Test     (sends one test notification and exits)
param([switch]$DryRun, [switch]$Test)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root       = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigPath = Join-Path $Root 'config.json'
$SeenPath   = Join-Path $Root 'data/seen.txt'
$JobsPath   = Join-Path $Root 'data/jobs.json'
$HtmlPath   = Join-Path $Root 'jobs.html'
$LogPath    = Join-Path $Root 'data/log.txt'
New-Item -ItemType Directory -Force (Join-Path $Root 'data') | Out-Null

$Utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-Log($msg) {
    $line = "{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $msg
    Write-Host $line
    [IO.File]::AppendAllText($LogPath, $line + "`r`n", $Utf8)
}

function Get-Json($url, $headers = @{}) {
    # Decode as UTF-8 explicitly (PowerShell 5.1 otherwise garbles umlauts)
    $resp = Invoke-WebRequest -UseBasicParsing -Uri $url -Headers $headers -UserAgent 'Mozilla/5.0 (Windows NT 10.0) JobAgent/1.0' -TimeoutSec 30
    $ms = New-Object IO.MemoryStream
    $resp.RawContentStream.CopyTo($ms)
    $txt = $Utf8.GetString($ms.ToArray())
    # BA appends a "facetten" block with case-variant duplicate keys that PS 5.1 can't parse; we don't need it
    $m = [regex]::Match($txt, ',\s*"facetten"\s*:')
    if ($m.Success) { $txt = $txt.Substring(0, $m.Index) + '}' }
    return ($txt | ConvertFrom-Json)
}

function Get-DistanceKm($lat1, $lon1, $lat2, $lon2) {
    $r = 6371; $d = [Math]::PI / 180
    $a = [Math]::Pow([Math]::Sin(($lat2 - $lat1) * $d / 2), 2) +
         [Math]::Cos($lat1 * $d) * [Math]::Cos($lat2 * $d) * [Math]::Pow([Math]::Sin(($lon2 - $lon1) * $d / 2), 2)
    return [Math]::Round(2 * $r * [Math]::Asin([Math]::Sqrt($a)))
}

# ---------- config ----------
$cfg = [IO.File]::ReadAllText($ConfigPath, $Utf8) | ConvertFrom-Json
# In the cloud (GitHub Actions) the topic comes from a secret so it never appears in the repository
if ($env:NTFY_TOPIC) { $cfg.ntfyTopic = $env:NTFY_TOPIC }
elseif ($env:GITHUB_ACTIONS) { throw 'NTFY_TOPIC secret is not set in the repository settings.' }
$JobsUrl = $env:JOBS_URL
if (-not $cfg.ntfyTopic) {
    # Random, hard-to-guess topic: anyone who knows the topic name can read it.
    $chars = 'abcdefghijkmnpqrstuvwxyz23456789'.ToCharArray()
    $cfg.ntfyTopic = 'jobs-' + (-join (1..18 | ForEach-Object { $chars | Get-Random }))
    [IO.File]::WriteAllText($ConfigPath, ($cfg | ConvertTo-Json -Depth 5), $Utf8)
}
$opt = [Text.RegularExpressions.RegexOptions]::IgnoreCase
$reMust    = New-Object Text.RegularExpressions.Regex($cfg.titleMustMatch, $opt)
$reExclude = New-Object Text.RegularExpressions.Regex($cfg.titleExclude, $opt)
$reLevel   = New-Object Text.RegularExpressions.Regex($cfg.levelBoost, $opt)
$reInd     = New-Object Text.RegularExpressions.Regex($cfg.industryBoost, $opt)
$reSus     = New-Object Text.RegularExpressions.Regex($cfg.sustainBoost, $opt)
$reLvlOk   = New-Object Text.RegularExpressions.Regex($cfg.levelOk, $opt)
$reRemote  = New-Object Text.RegularExpressions.Regex($cfg.remoteLocationsOk, $opt)

# ---------- notifications ----------
function Send-Push($title, $body, $clickUrl, $priority = 3, $tags = '') {
    # RFC 2047 encode the title so umlauts/emoji survive HTTP headers
    $encTitle = '=?UTF-8?B?' + [Convert]::ToBase64String($Utf8.GetBytes($title)) + '?='
    $headers = @{ 'Title' = $encTitle; 'Priority' = "$priority" }
    if ($clickUrl) { $headers['Click'] = [Uri]::new($clickUrl).AbsoluteUri }
    if ($tags) { $headers['Tags'] = $tags }
    Invoke-RestMethod -Method Post -Uri "$($cfg.ntfyServer)/$($cfg.ntfyTopic)" -Headers $headers `
        -Body $Utf8.GetBytes($body) -ContentType 'text/plain; charset=utf-8' -TimeoutSec 20 | Out-Null
}

if ($Test) {
    Send-Push 'Job Agent connected' "Notifications are working. You'll get a push here whenever a new matching job is posted." '' 3 'white_check_mark'
    Write-Host "Test notification sent to topic: $($cfg.ntfyTopic)"
    exit 0
}

# ---------- state ----------
$seen = @{}
if (Test-Path $SeenPath) {
    foreach ($l in [IO.File]::ReadAllLines($SeenPath, $Utf8)) {
        $p = $l.Split("`t"); if ($p.Count -ge 2) { $seen[$p[0]] = $p[1] }
    }
}
$firstRun = ($seen.Count -eq 0)
# BA only accepts specific values for veroeffentlichtseit (e.g. 1, 7, 14, 28); others are silently ignored
$lookback = if ($firstRun) { [int]$cfg.firstRunLookbackDays } else { 1 }
$maxPages = if ($firstRun) { 30 } else { 5 }

# PowerShell 7 (used in the cloud) auto-converts ISO date strings to DateTime; keep dates as plain yyyy-MM-dd text
function ConvertTo-DateText($d) {
    if ($d -is [datetime]) { return $d.ToString('yyyy-MM-dd') }
    $s = "$d"; if ($s.Length -ge 10) { return $s.Substring(0, 10) } else { return $s }
}

# ---------- scoring ----------
function New-Job($id, $source, $title, $company, $location, $url, $date, $remote, $distKm, $extraText) {
    $title = ($title -replace '\s+', ' ').Trim()
    if (-not $reMust.IsMatch($title)) { return $null }
    if ($reExclude.IsMatch($title)) { return $null }

    $score = 1
    $reasons = @()
    $hay = "$title $company $extraText"
    if ($reInd.IsMatch($hay)) { $score += 3; $reasons += 'industry' }
    elseif ($reSus.IsMatch($hay)) { $score += 2; $reasons += 'sustain' }
    if ($reLevel.IsMatch($title)) { $score += 2; $reasons += 'level' }
    elseif ($reLvlOk.IsMatch($title)) { $score += 1 }
    $regional = ($distKm -ne $null -and $distKm -le $cfg.home.radiusKm)
    if ($regional) { $score += 2; $reasons += 'near' }
    if ($remote) { $score += 1; $reasons += 'remote' }

    [pscustomobject]@{
        id = $id; source = $source; title = $title; company = "$company".Trim(); location = "$location"
        url = $url; date = (ConvertTo-DateText $date); remote = [bool]$remote; distKm = $distKm; score = $score
        reasons = ($reasons -join ','); found = (Get-Date).ToString('yyyy-MM-dd HH:mm')
    }
}

$jobs = New-Object System.Collections.ArrayList
$errors = @()

# ---------- source 1: Bundesagentur fuer Arbeit (nationwide) ----------
$baHeaders = @{ 'X-API-Key' = 'jobboerse-jobsuche' }
foreach ($term in $cfg.baSearchTerms) {
    try {
        for ($page = 1; $page -le $maxPages; $page++) {
            $q = "was=$([Uri]::EscapeDataString($term))&veroeffentlichtseit=$lookback&angebotsart=1&size=100&page=$page"
            $r = Get-Json "https://rest.arbeitsagentur.de/jobboerse/jobsuche-service/pc/v6/jobs?$q" $baHeaders
            $list = @($r.ergebnisliste)
            foreach ($s in $list) {
                if (-not $s.referenznummer) { continue }
                $loc = $s.stellenlokationen | Select-Object -First 1
                $dist = $null; $city = ''
                if ($loc) {
                    $city = $loc.adresse.ort
                    if ($loc.breite) { $dist = Get-DistanceKm $cfg.home.lat $cfg.home.lon $loc.breite $loc.laenge }
                }
                $url = "https://www.arbeitsagentur.de/jobsuche/jobdetail/$($s.referenznummer)"
                $j = New-Job "ba:$($s.referenznummer)" 'Arbeitsagentur' $s.stellenangebotsTitel $s.firma $city $url `
                    $s.datumErsteVeroeffentlichung ([bool]$s.homeofficemoeglich) $dist "$($s.hauptberuf) $(@($s.alleBerufe) -join ' ')"
                if ($j) { [void]$jobs.Add($j) }
            }
            if ($list.Count -lt 100) { break }
        }
    } catch { $errors += "BA '$term': $($_.Exception.Message)" }
}

# ---------- source 2: Arbeitnow (Germany, many English-language jobs) ----------
try {
    $cut = [DateTimeOffset]::UtcNow.AddDays(-$lookback).ToUnixTimeSeconds()
    for ($page = 1; $page -le 5; $page++) {
        $r = Get-Json "https://www.arbeitnow.com/api/job-board-api?page=$page"
        $list = @($r.data)
        foreach ($s in $list) {
            if ($s.created_at -lt $cut) { continue }
            $date = [DateTimeOffset]::FromUnixTimeSeconds($s.created_at).LocalDateTime.ToString('yyyy-MM-dd')
            $j = New-Job "an:$($s.slug)" 'Arbeitnow' $s.title $s.company_name $s.location $s.url $date ([bool]$s.remote) $null ((@($s.tags) -join ' ') + ' ' + (@($s.job_types) -join ' '))
            if ($j) { [void]$jobs.Add($j) }
        }
        if ($list.Count -eq 0 -or ($list | Measure-Object -Property created_at -Minimum).Minimum -lt $cut) { break }
    }
} catch { $errors += "Arbeitnow: $($_.Exception.Message)" }

# ---------- source 3: Remotive (remote marketing jobs open to Europe) ----------
try {
    $r = Get-Json 'https://remotive.com/api/remote-jobs?category=marketing&limit=100'
    $cutDate = (Get-Date).AddDays(-$lookback)
    foreach ($s in @($r.jobs)) {
        if (-not $reRemote.IsMatch("$($s.candidate_required_location)")) { continue }
        $d = [datetime]$s.publication_date
        if ($d -lt $cutDate) { continue }
        $j = New-Job "rm:$($s.id)" 'Remotive' $s.title $s.company_name "Remote ($($s.candidate_required_location))" $s.url $d.ToString('yyyy-MM-dd') $true $null ((@($s.tags) -join ' ') + ' ' + $s.category)
        if ($j) { [void]$jobs.Add($j) }
    }
} catch { $errors += "Remotive: $($_.Exception.Message)" }

foreach ($e in $errors) { Write-Log "WARN $e" }

# de-duplicate within this run (same job found via several search terms)
$unique = @{}
foreach ($j in $jobs) { if (-not $unique.ContainsKey($j.id)) { $unique[$j.id] = $j } }
$new = @($unique.Values | Where-Object { -not $seen.ContainsKey($_.id) } | Sort-Object score -Descending)

# ---------- notify ----------
if ($DryRun) {
    $p = @($new | Where-Object { $_.score -ge [int]$cfg.pushMinScore })
    Write-Host "`n$($unique.Count) matching jobs, $($new.Count) new, $($p.Count) would be pushed (dry run, nothing sent or saved):`n"
    $p | Select-Object score, reasons, source, @{n='title';e={$_.title.Substring(0,[Math]::Min(70,$_.title.Length))}}, @{n='company';e={"$($_.company)".Substring(0,[Math]::Min(35,"$($_.company)".Length))}}, location | Format-Table -AutoSize | Out-String -Width 250 | Write-Host
    exit 0
}

$pushed = 0
if ($firstRun) {
    $top = ($new | Select-Object -First 3 | ForEach-Object { "- $($_.title) @ $($_.company)" }) -join "`n"
    try {
        Send-Push "Job Agent is live: $($new.Count) matches" "Found $($new.Count) matching jobs from the last $lookback days. From now on you'll get a push for each new one.`n`nTop picks:`n$top" $JobsUrl 3 'rocket'
    } catch { Write-Log "WARN push failed: $($_.Exception.Message)" }
} else {
    $pushable = @($new | Where-Object { $_.score -ge [int]$cfg.pushMinScore })
    foreach ($j in $pushable) {
        if ($pushed -ge $cfg.maxPushesPerRun) { break }
        $prio = if ($j.score -ge 6) { 5 } elseif ($j.score -ge 4) { 4 } else { 3 }
        $tag  = if ($j.reasons -match 'industry') { 'seedling' } elseif ($j.reasons -match 'near') { 'round_pushpin' } else { 'briefcase' }
        $where = if ($j.distKm -ne $null) { "$($j.location) ($($j.distKm) km)" } else { $j.location }
        if ($j.remote) { $where += ' - remote possible' }
        $body = "$($j.company)`n$where`nvia $($j.source) - posted $($j.date)"
        try { Send-Push $j.title $body $j.url $prio $tag; $pushed++ } catch { Write-Log "WARN push failed: $($_.Exception.Message)" }
    }
    $rest = $pushable.Count - $pushed
    if ($rest -gt 0) {
        try { Send-Push "+$rest more new jobs" "Open the jobs list to see them all." $JobsUrl 3 'card_index' } catch {}
    }
}

# ---------- save state ----------
$today = (Get-Date).ToString('yyyy-MM-dd')
foreach ($j in $new) { $seen[$j.id] = $today }
$keepSeen = (Get-Date).AddDays(-90).ToString('yyyy-MM-dd')
$lines = $seen.GetEnumerator() | Where-Object { $_.Value -ge $keepSeen } | ForEach-Object { "$($_.Key)`t$($_.Value)" }
[IO.File]::WriteAllLines($SeenPath, [string[]]@($lines), $Utf8)

$all = @{}
if (Test-Path $JobsPath) {
    $parsed = [IO.File]::ReadAllText($JobsPath, $Utf8) | ConvertFrom-Json
    if ($parsed -and $parsed.PSObject.Properties['value']) { $parsed = $parsed.value }  # PS 5.1 array wrapper
    foreach ($j in @($parsed)) { if ($j -and $j.id) { $j.date = ConvertTo-DateText $j.date; $all[$j.id] = $j } }
}
foreach ($j in $new) { $all[$j.id] = $j }
$keepJobs = (Get-Date).AddDays(-[int]$cfg.keepJobsDays).ToString('yyyy-MM-dd')
$kept = @($all.Values | Where-Object { $_.date -ge $keepJobs } | Sort-Object @{e='date';Descending=$true}, @{e='score';Descending=$true})
$jsonItems = @($kept | ForEach-Object { $_ | ConvertTo-Json -Depth 4 -Compress })
[IO.File]::WriteAllText($JobsPath, '[' + ($jsonItems -join ",`n") + ']', $Utf8)

# ---------- HTML report ----------
function Enc($s) { [Net.WebUtility]::HtmlEncode("$s") }
$rows = foreach ($j in $kept) {
    $badges = @()
    if ($j.reasons -match 'industry') { $badges += '<span class="b ind">food / sustainability</span>' }
    if ($j.reasons -match 'sustain')  { $badges += '<span class="b ind">sustainability</span>' }
    if ($j.reasons -match 'level')    { $badges += '<span class="b lvl">entry level</span>' }
    if ($j.reasons -match 'near')     { $badges += '<span class="b near">near you</span>' }
    if ($j.remote)                    { $badges += '<span class="b rem">remote</span>' }
    $dist = if ($j.distKm -ne $null) { " &middot; $($j.distKm) km" } else { '' }
    "<tr data-score='$($j.score)' data-text='$(Enc ("$($j.title) $($j.company) $($j.location)").ToLower())'><td class='d'>$(Enc $j.date)</td><td><a href='$(Enc $j.url)' target='_blank' rel='noopener'>$(Enc $j.title)</a><div class='m'>$(Enc $j.company) &middot; $(Enc $j.location)$dist &middot; $(Enc $j.source)</div><div>$($badges -join ' ')</div></td><td class='s'>$($j.score)</td></tr>"
}
$html = @"
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Job Matches</title><style>
:root{--bg:#fafaf8;--fg:#1d1d1b;--mut:#6b6b66;--line:#e4e4df;--acc:#2f6b3a;--card:#fff}
@media (prefers-color-scheme:dark){:root{--bg:#161615;--fg:#ececea;--mut:#9a9a94;--line:#2c2c2a;--acc:#7cc48a;--card:#1e1e1c}}
body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.45 system-ui,Segoe UI,sans-serif}
main{max-width:960px;margin:0 auto;padding:24px 16px}h1{font-size:22px;margin:0 0 4px}.sub{color:var(--mut);margin-bottom:16px}
.bar{display:flex;gap:8px;flex-wrap:wrap;margin-bottom:12px}input,select{font:inherit;padding:6px 10px;border:1px solid var(--line);border-radius:6px;background:var(--card);color:var(--fg)}input{flex:1;min-width:180px}
table{width:100%;border-collapse:collapse;background:var(--card);border:1px solid var(--line);border-radius:8px;overflow:hidden}
td{padding:10px 12px;border-top:1px solid var(--line);vertical-align:top}.d{white-space:nowrap;color:var(--mut);width:90px}.s{text-align:right;color:var(--mut);width:30px}
a{color:var(--fg);font-weight:600;text-decoration:none}a:hover{color:var(--acc);text-decoration:underline}.m{color:var(--mut);font-size:13px}
.b{display:inline-block;font-size:11px;padding:1px 7px;border-radius:10px;margin-top:4px;border:1px solid var(--line)}.ind{color:var(--acc);border-color:var(--acc)}
</style></head><body><main><h1>Job matches</h1><div class="sub">$($kept.Count) jobs from the last $($cfg.keepJobsDays) days &middot; updated $((Get-Date).ToString('dd.MM.yyyy HH:mm')) &middot; score = relevance to your CV</div>
<div class="bar"><input id="q" placeholder="Filter, e.g. frankfurt, food, junior"><select id="min"><option value="0">All scores</option><option value="3">Score 3+</option><option value="5">Score 5+ (best)</option></select></div>
<table><tbody id="t">$($rows -join "`n")</tbody></table></main>
<script>const q=document.getElementById('q'),m=document.getElementById('min');function f(){const v=q.value.toLowerCase(),n=+m.value;for(const r of document.querySelectorAll('#t tr'))r.style.display=(r.dataset.text.includes(v)&&+r.dataset.score>=n)?'':'none'}q.oninput=f;m.onchange=f;</script></body></html>
"@
[IO.File]::WriteAllText($HtmlPath, $html, $Utf8)

Write-Log ("run ok: {0} matches, {1} new, {2} pushed{3}" -f $unique.Count, $new.Count, $pushed, $(if ($firstRun) { ' (first run - seeded)' } else { '' }))

# keep the log small
if ((Get-Item $LogPath).Length -gt 200KB) { $t = [IO.File]::ReadAllLines($LogPath); [IO.File]::WriteAllLines($LogPath, $t[-500..-1], $Utf8) }
