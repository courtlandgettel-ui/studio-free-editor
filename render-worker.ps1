# The free editor's worker. Asks each studio for its next video job, renders it with ffmpeg
# (cuts, one header line above the head, captions, music), saves the finished video straight
# into that studio's Drive video folder through the upload link the studio hands over, and
# reports back. Costs nothing to run. Studios and their worker keys are in studios.json
# beside this file. Run:  powershell -ExecutionPolicy Bypass -File render-worker.ps1
param([int]$MaxJobs = 10, [string]$SpecFile = "", [switch]$Quiet, [switch]$ToolsOnly, [string]$FoundTest = "", [string]$FoundShare = "", [switch]$FoundLoop, [string]$PlayTest = "")
$ErrorActionPreference = 'Stop'
# G_1: the studios answer in UTF-8; without this, accented letters (Spanish captions) arrive broken
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
# CLOUD_1: the same file runs on this PC (Windows) and on GitHub's free Linux machines.
# In the cloud the studio list comes from the STUDIOS_JSON secret, never from a file in the repository.
$isWin = ($env:OS -eq 'Windows_NT')
$curl = if ($isWin) { 'curl.exe' } else { 'curl' }
$cloud = [bool]$env:GITHUB_ACTIONS
$studios = @(); if (-not $SpecFile -and -not $ToolsOnly) { if ($env:STUDIOS_JSON) { $studios = $env:STUDIOS_JSON | ConvertFrom-Json } else { $studios = Get-Content (Join-Path $root "studios.json") -Raw | ConvertFrom-Json } }
# fonts: Windows has its own; the cloud machine gets free look-alikes when the first job arrives
$FONT = if ($isWin) { @{ head = 'Comic Sans MS'; cap = 'Segoe UI Black'; box = 'Arial Black'; serif = 'Georgia'; clean = 'Segoe UI Semibold'; hand = 'Ink Free' } } else { @{ head = 'Comic Neue'; cap = 'Montserrat Black'; box = 'Montserrat ExtraBold'; serif = 'DejaVu Serif'; clean = 'Montserrat SemiBold'; hand = 'Comic Neue' } }
# the cloud log is public: studios are numbered there, never named
if ($cloud) { for ($si = 0; $si -lt @($studios).Count; $si++) { $studios[$si].name = 'studio ' + ($si + 1) } }
$toolsReady = $isWin
function Tools {
  if ($script:toolsReady) { return }
  & sudo apt-get update -qq 2>&1 | Out-Null
  # one package at a time: a font that is missing must never stop ffmpeg from installing
  foreach ($pk in 'ffmpeg', 'fonts-comic-neue', 'fonts-montserrat', 'fonts-dejavu-core') { & sudo apt-get install -y -qq $pk 2>&1 | Out-Null }
  if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) { throw 'ffmpeg would not install on the cloud machine' }
  # BEHIND_1: the free person cut-out. If it will not install, videos still render with the normal effects.
  # Each install has a time limit, so a stuck download can never stall a run.
  try {
    $script:matteNote = [string](& python3 -c "import mediapipe, cv2; print('ok')" 2>&1 | Select-Object -Last 1)
    if ($script:matteNote.Trim() -ne 'ok') {
      & timeout 120 sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq libgl1 libglib2.0-0 2>&1 | Out-Null
      $pi = [string](& timeout 240 python3 -m pip install --quiet --no-input --disable-pip-version-check --user --break-system-packages mediapipe==0.10.21 2>&1 | Select-Object -Last 1)
      $script:matteNote = [string](& timeout 60 python3 -c "import mediapipe, cv2; print('ok')" 2>&1 | Select-Object -Last 1)
      if ($script:matteNote.Trim() -ne 'ok') { $script:matteNote = ('install: ' + $pi + ' | import: ' + $script:matteNote) }
    }
    'cut-out tool: ' + ($script:matteNote -replace '\s+', ' ')
  } catch { 'cut-out tool: not installed (' + $_.Exception.Message + ')' }
  $script:toolsReady = $true
}
# BEHIND_1: where Python with MediaPipe lives, or nothing when this machine has none
$matteReady = $null
function MattePy {
  if ($null -ne $script:matteReady) { return $script:matteReady }
  $script:matteReady = ''
  $eap = $ErrorActionPreference
  $cands = if ($isWin) { @((Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312\python.exe'), 'python') } else { @('python3') }
  foreach ($c in $cands) {
    try { $ErrorActionPreference = 'Continue'; $r = & $c -c "import mediapipe, cv2; print('ok')" 2>$null; if (([string]($r | Select-Object -Last 1)).Trim() -eq 'ok') { $script:matteReady = $c; break } } catch {}
  }
  $ErrorActionPreference = $eap
  return $script:matteReady
}
function FcOpt {
  # newer ffmpeg reads the filter file with -/filter_complex; older ones with -filter_complex_script
  $v = [string](& ffmpeg -version 2>&1 | Select-Object -First 1); $m = [regex]::Match($v, 'version (?:n)?(\d+)\.')
  if ($m.Success -and [int]$m.Groups[1].Value -lt 7) { return '-filter_complex_script' }
  return '-/filter_complex'
}
$work = Join-Path ([IO.Path]::GetTempPath()) 'studio-render'
New-Item -ItemType Directory -Force $work | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)
$logFile = Join-Path $root 'render-worker.log'
function Say($t) { if ($cloud) { $t = ([string]$t) -replace '[A-Za-z0-9_\-]{20,}', '[saved]' }; $line = ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $t); Add-Content -Path $logFile -Value $line -Encoding utf8; $line }

function Api($st, $body) {
  $tmp = [IO.Path]::GetTempFileName()
  [IO.File]::WriteAllText($tmp, ($body | ConvertTo-Json -Compress -Depth 6), $utf8)
  try { $raw = & $curl -s -L --max-time 180 -H 'Content-Type: application/json' --data-binary "@$tmp" ($st.url + '?page=render') }
  finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
  $txt = ($raw -join "`n")
  if ($txt -notmatch '^\s*\{') { throw ('the studio did not answer as expected: ' + $txt.Substring(0, [Math]::Min(120, $txt.Length))) }
  return $txt | ConvertFrom-Json
}
function DriveUrl($u) {
  $m = [regex]::Match([string]$u, '(?:[?&]id=|/d/)([A-Za-z0-9_-]{20,})')
  if ($u -match 'google\.com' -and $m.Success) { return 'https://drive.usercontent.google.com/download?id=' + $m.Groups[1].Value + '&export=download&confirm=t' }
  return [string]$u
}
function T($s) { $s = [Math]::Max(0, [double]$s); $h = [Math]::Floor($s / 3600); $m = [Math]::Floor(($s % 3600) / 60); $r = $s - $h * 3600 - $m * 60; return ('{0}:{1:00}:{2:00.00}' -f $h, $m, $r) }
function Clean($t) {
  $t = [string]$t
  $t = $t.Replace('&amp;', '&').Replace('&lt;', '<').Replace('&gt;', '>').Replace('&quot;', '"').Replace('&#39;', "'").Replace('&#x27;', "'")
  return (($t -replace '[{}\\]', '') -replace '\s+', ' ').Trim()
}
function AssColor($hex) { $h = ([string]$hex).TrimStart('#'); if ($h -notmatch '^[0-9A-Fa-f]{6}$') { $h = 'FFFFFF' }; return ('&H00' + $h.Substring(4, 2) + $h.Substring(2, 2) + $h.Substring(0, 2)).ToUpper() }
function Num($v, $d) { $x = 0.0; if ($null -ne $v -and [double]::TryParse([string]$v, [ref]$x) -and $x -gt 0) { return $x }; return $d }

# TIGHT_1: turns the studio's parts into the final list of pieces to keep, in whole frames
# (30 a second). When the studio sent the heard words, pauses and filler words are cut out,
# captions become word-by-word, and titles and cutaways are moved to their new times.
function PlanEdit($spec) {
  $look = $spec.look
  $keep = @($spec.keep | Sort-Object { [double]$_.start })
  $words = @(); foreach ($w in @($spec.words)) { if ($null -ne $w -and @($w).Count -ge 3) { $words += [pscustomobject]@{ s = [double]$w[0]; e = [double]$w[1]; w = [string]$w[2] } } }
  $tight = ($words.Count -gt 0 -and [string]$look.tight -ne 'off')
  # TALKONLY_1 (2026-12-15): the pause cut is only for talking videos. When the kept footage is mostly not talking
  # (salon work, a reveal, a result: few words spread over a long stretch), cutting the gaps between words would
  # throw the footage away and leave a few seconds of words. Then the kept pieces stay whole, captions still show.
  if ($tight -and [string]$look.tight -ne 'always') {
    $kSec = 0.0; $kWords = 0; $kSpoken = 0.0
    foreach ($k in $keep) { $ks = [double]$k.trim; $ke = $ks + [double]$k.length; $kSec += [Math]::Max(0, $ke - $ks); $in = @($words | Where-Object { $_.s -ge $ks - 0.06 -and $_.e -le $ke + 0.06 }); $kWords += $in.Count; foreach ($w in $in) { $kSpoken += [Math]::Max(0, $w.e - $w.s) } }
    if ($kSec -gt 0 -and $kWords / $kSec -lt 1.2) { $tight = $false; [void](Say ("    little talking ({0} words in {1:0.#} s): kept whole, no pause cut" -f $kWords, $kSec)) }
  }
  # TIGHT_2 (2026-12-15, Courtland: "make sure the free editor cuts down when possible"): before the pieces are
  # built, words that carry no meaning are marked to go: a spoken aside set off by a comma (like, / you know, /
  # I mean, / basically, / actually, / literally,), a "So" that only opens a sentence, a word said twice in a
  # row (the the), and a restart (the same 2-5 words said again within 4 seconds: the last take stays).
  # Whole sentences are never cut, and the hook keeps its place.
  if ($tight -and [string]$look.tight -ne 'light') {
    $nw = { param($x) ([string]$x).ToLower() -replace "[^a-z0-9']", '' }
    for ($i = 0; $i -lt $words.Count; $i++) { $words[$i] | Add-Member d $false -Force }
    for ($i = 0; $i -lt $words.Count; $i++) {
      $w = $words[$i]; $t1 = & $nw $w.w; $comma = $w.w -match ',$'
      $prevEnd = ($i -eq 0) -or ($words[$i - 1].w -match '[.?!]$')
      if ($comma -and $t1 -in @('like', 'basically', 'actually', 'literally')) { $w.d = $true; continue }
      if ($comma -and $i -gt 0 -and (($t1 -eq 'know' -and (& $nw $words[$i - 1].w) -eq 'you') -or ($t1 -eq 'mean' -and (& $nw $words[$i - 1].w) -eq 'i'))) { $w.d = $true; $words[$i - 1].d = $true; continue }
      if ($prevEnd -and $t1 -eq 'so' -and $i + 1 -lt $words.Count -and $words[$i + 1].s - $w.e -lt 0.6 -and -not ($words[$i + 1].w -match '[.?!]$')) { $w.d = $true; continue }
      if ($i + 1 -lt $words.Count -and $t1 -ne '' -and $t1 -eq (& $nw $words[$i + 1].w) -and $words[$i + 1].s - $w.e -lt 0.6 -and $t1 -notin @('very', 'really', 'so', 'no', 'yes', 'bye', 'go')) { $w.d = $true; continue }
    }
    for ($k = 5; $k -ge 2; $k--) {
      for ($i = 0; $i + 2 * $k -le $words.Count; $i++) {
        for ($j = $i + $k; $j -le [Math]::Min($words.Count - $k, $i + $k + 3); $j++) {
          if ($words[$j].s - $words[$i].s -gt 4) { break }
          $same = $true; for ($q = 0; $q -lt $k; $q++) { if ((& $nw $words[$i + $q].w) -ne (& $nw $words[$j + $q].w)) { $same = $false; break } }
          if ($same) { for ($q = $i; $q -lt $j; $q++) { $words[$q].d = $true }; break }
        }
      }
    }
  }
  # OPEN_1 / TRIM_1: the studio may send, in the original's seconds and always as whole sentences,
  #   open = [s, e]            the sentence the finished video opens on (it is moved to the front)
  #   only = [[s, e], ...]     the sentences that stay; everything else said is left out
  # Both need the heard words. A sentence is never cut inside: pieces start and end between words.
  $only = @(); foreach ($r in @($spec.only)) { if ($null -ne $r -and @($r).Count -ge 2 -and [double]$r[1] -gt [double]$r[0]) { $only += , @([double]$r[0], [double]$r[1]) } }
  $open = $null; if ($null -ne $spec.open -and @($spec.open).Count -ge 2) { $os = [double]$spec.open[0]; $oe = [double]$spec.open[1]; if ($oe - $os -ge 0.8 -and $oe - $os -le 12) { $open = @($os, $oe) } }
  if (-not $tight) { $only = @(); $open = $null }
  $build = {
    param($useOnly)
    $raw = @()   # pieces in the original's seconds: s, e, the words inside, and z (-1 = the opening sentence)
    foreach ($k in $keep) {
      $ks = [double]$k.trim; $ke = $ks + [double]$k.length
      $in = @(); if ($tight) { $in = @($words | Where-Object { $_.s -ge $ks - 0.06 -and $_.e -le $ke + 0.06 }) }
      if (-not $in.Count) { $raw += [pscustomobject]@{ s = $ks; e = $ke; w = @(); z = 1 }; continue }
      $run = $null; $prevEnd = $ks; $skipped = $false; $pw = $ks
      foreach ($w in $in) {
        if ($w.w -match '^(u+h*m*|u+m+|e+r+m*|a+h+|h+m+|m+)[,.]?$' -or $w.d) { $skipped = $true; $pw = $w.e; continue }
        $mid = ($w.s + $w.e) / 2; $z = 1
        if ($open -and $mid -ge $open[0] -and $mid -lt $open[1]) { $z = -1 }
        elseif ($useOnly -and $only.Count) { $z = 0; for ($oi = 0; $oi -lt $only.Count; $oi++) { if ($mid -ge $only[$oi][0] -and $mid -lt $only[$oi][1]) { $z = $oi + 2; break } } }
        $gap = if ($run) { $w.s - $run.last } else { 0 }
        if ($run -and ($z -ne $run.z -or $gap -gt 0.3 -or ($skipped -and $gap -gt 0.1))) {
          $run.e = [Math]::Min($ke, [Math]::Min($run.last + 0.1, [Math]::Max($run.last, $w.s - 0.02))); $raw += $run; $prevEnd = $run.e; $run = $null
        }
        if ($z -eq 0) { $pw = $w.e; $skipped = $false; continue }
        if (-not $run) { $run = [pscustomobject]@{ s = [Math]::Max($prevEnd, [Math]::Max($ks, [Math]::Max($w.s - 0.06, [Math]::Min($w.s, $pw)))); e = 0.0; last = 0.0; w = @(); z = $z } }
        $run.w += $w; $run.last = $w.e; $skipped = $false; $pw = $w.e
      }
      if ($run) { $run.e = [Math]::Min($ke, $run.last + 0.15); $raw += $run }
    }
    $sg = @(); $fr = 0; $lastB = 0
    foreach ($r in $raw) {
      $A = [Math]::Max($lastB, [int][Math]::Round($r.s * 30)); $B = [int][Math]::Round($r.e * 30)
      if ($B - $A -lt 2) { continue }
      $sg += [pscustomobject]@{ A = $A; B = $B; s = $A / 30.0; e = $B / 30.0; n = $fr / 30.0; c = $fr; w = $r.w; z = $r.z }
      $fr += ($B - $A); $lastB = $B
    }
    return [pscustomobject]@{ segs = $sg; frames = $fr }
  }
  $built = & $build $true
  # a trim that would leave under 8 seconds is not trusted: keep everything that was said
  if ($only.Count -and $built.frames -lt 240) { $built = & $build $false; $only = @() }
  $segs = @($built.segs); $at = $built.frames
  if (-not $segs.Count) { throw 'the job has no video parts' }
  $total = $at / 30.0
  # the opening sentence goes first; the rest follows in the order it was said
  $move = $null
  $first = @($segs | Where-Object { $_.z -eq -1 })
  if ($first.Count -and $segs[0].z -ne -1) {
    $ma = [int]$first[0].c; $mb = [int]($first[-1].c + ($first[-1].B - $first[-1].A))
    $move = [pscustomobject]@{ a = $ma; b = $mb; frames = $at }
    foreach ($g in $segs) { if ($g.z -eq -1) { $g.n = ($g.c - $ma) / 30.0 } elseif ($g.c -lt $ma) { $g.n = ($g.c + ($mb - $ma)) / 30.0 } }
    $segs = @($segs | Sort-Object { [double]$_.n })
  }
  # old timeline (the studio's) -> original seconds -> new timeline
  $toNew = {
    param($t)
    $o = -1.0; foreach ($k in $keep) { $st = [double]$k.start; if ($t -ge $st - 0.001 -and $t -lt $st + [double]$k.length) { $o = [double]$k.trim + ($t - $st); break } }
    if ($o -lt 0) { return [Math]::Min($total, [double]$t) }
    foreach ($g in $segs) { if ($o -ge $g.s -and $o -lt $g.e) { return $g.n + ($o - $g.s) } }
    # the moment itself was cut: use the next piece said after it, unless that sentence was left out
    $nx = $null; foreach ($g in $segs) { if ($g.s -gt $o -and ($null -eq $nx -or $g.s -lt $nx.s)) { $nx = $g } }
    if ($null -eq $nx) { if ($only.Count) { return -1.0 }; return $total }
    if ($only.Count -and $nx.s - $o -gt 1.0) { return -1.0 }
    return $nx.n
  }
  $P = [pscustomobject]@{ segs = $segs; total = $total; tight = $tight; titles = @(); caps = @(); wcaps = @(); broll = @(); zoom = @(); move = $move }
  foreach ($t in @($spec.titles)) { if ($null -eq $t) { continue }; $ns = if ([double]$t.s -lt 0.3) { 0.0 } elseif ($tight) { & $toNew ([double]$t.s) } else { [double]$t.s }; if ($ns -lt 0) { continue }; $P.titles += [pscustomobject]@{ s = $ns; l = [double]$t.l; t = $t.t; pos = $t.pos } }
  foreach ($b in @($spec.broll)) { if ($null -eq $b -or -not $b.src) { continue }; $ns = if ($tight) { & $toNew ([double]$b.s) } else { [double]$b.s }; if ($ns -lt 0) { continue }; if ($ns -lt 2.5 -or $ns + [double]$b.l -gt $total - 3) { continue }; $P.broll += [pscustomobject]@{ s = $ns; l = [double]$b.l; src = [string]$b.src } }
  # G_1: finalWords are words already timed on the finished video (a Spanish edition's voice)
  $fw = @(); foreach ($w in @($spec.finalWords)) { if ($null -ne $w -and @($w).Count -ge 3) { $fw += [pscustomobject]@{ s = [double]$w[0]; e = [double]$w[1]; t = (Clean ([string]$w[2])) } } }
  if ($fw.Count -or ($tight -and $spec.wordCaps)) {
    # word-by-word captions: two or three words on screen, the one being said in colour
    $all = @(); if ($fw.Count) { $all = @($fw | Where-Object { $_.s -lt $total }) } else { foreach ($g in $segs) { foreach ($w in $g.w) { $ns = [double]$g.n + [Math]::Max(0.0, [double]$w.s - [double]$g.s); $all += [pscustomobject]@{ s = $ns; e = $g.n + [Math]::Min($g.e - $g.s, $w.e - $g.s); t = (Clean $w.w) } } } }
    $grp = @(); $len = 0
    for ($i = 0; $i -lt $all.Count; $i++) {
      $w = $all[$i]; if (-not $w.t) { continue }
      $grp += $w; $len += $w.t.Length + 1
      $next = if ($i + 1 -lt $all.Count) { $all[$i + 1] } else { $null }
      if ($grp.Count -ge 3 -or $len -ge 16 -or $w.t -match '[.?!,;:]$' -or $null -eq $next -or $next.s - $w.e -gt 0.5 -or ($len + $next.t.Length) -gt 20) {
        $endAt = [Math]::Min($total, $grp[-1].e + 0.3); if ($next -and $next.s -lt $endAt) { $endAt = $next.s }
        $P.wcaps += [pscustomobject]@{ w = $grp; e = $endAt }; $grp = @(); $len = 0
      }
    }
  } else {
    foreach ($c in @($spec.caps)) { if ($null -eq $c) { continue }; $ns = if ($tight) { & $toNew ([double]$c.s) } else { [double]$c.s }; if ($ns -lt 0) { continue }; $P.caps += [pscustomobject]@{ s = $ns; l = [double]$c.l; t = $c.t } }
  }
  if ($tight -and [string]$look.zoom -ne 'off') {
    # a gentle push-in on every other beat, changing only at a cut and at most every 3.5 seconds
    $on = $false; $from = 0.0
    foreach ($g in $segs) { if ($g.n - $from -ge 3.5) { if ($on) { $P.zoom += , @($from, $g.n) }; $on = -not $on; $from = $g.n } }
    if ($on -and $total - $from -gt 1) { $P.zoom += , @($from, $total) }
  }
  return $P
}

function MakeAss($spec, $path, $total, $P) {
  $look = $spec.look
  $capOutline = ([string]$look.cap -eq 'outline')
  $capScale = [Math]::Max(0.7, [Math]::Min(1.3, (Num $look.capScale 1)))
  $capV = if ([string]$look.capPlace -eq 'mid') { 760 } else { 470 }
  # BRAND_1: a studio's saved look may ask for a serif or a clean face instead of the playful default
  $headFont = if ($FONT.ContainsKey([string]$look.headFont)) { $FONT[[string]$look.headFont] } else { $FONT.head }
  $capFont = if ($FONT.ContainsKey([string]$look.capFont)) { $FONT[[string]$look.capFont] } else { $FONT.cap }
  $boxFont = if ($FONT.ContainsKey([string]$look.capFont)) { $FONT[[string]$look.capFont] } else { $FONT.box }
  $sb = New-Object System.Text.StringBuilder
  foreach ($l in @('[Script Info]', 'ScriptType: v4.00+', 'PlayResX: 1080', 'PlayResY: 1920', 'WrapStyle: 0', 'ScaledBorderAndShadow: yes', '', '[V4+ Styles]',
      'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding',
      ('Style: Head,' + $headFont + ',74,' + '&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,1,0,0,0,100,100,1,0,1,8,0,8,40,40,140,1'))) { [void]$sb.AppendLine($l) }
  if ($capOutline) { [void]$sb.AppendLine(('Style: Cap,' + $capFont + ',{0},&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,1,0,0,100,100,0,0,1,7,2,2,60,60,{1},1' -f [Math]::Round(78 * $capScale), $capV)) }
  else { [void]$sb.AppendLine(('Style: Cap,' + $boxFont + ',{0},&H00FFFFFF,&H00FFFFFF,&H50000000,&H50000000,0,0,0,0,100,100,0,0,3,14,0,2,70,70,{1},1' -f [Math]::Round(60 * $capScale), $capV)) }
  [void]$sb.AppendLine('Style: Tit,' + $FONT.cap + ',62,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,8,0,8,50,50,140,1')
  # SERIES_1: a numbered mini series. A neutral box in the studio's colour opens each part with the series name and
  # "PART 2 OF 5", and closes it with what comes next. Both sit over the picture, so the length never changes.
  $se = $spec.series
  if ($null -ne $se -and (Clean $se.name)) {
    $seInk = AssColor $(if ($se.color) { $se.color } else { '#B08D3C' }); $seBox = AssColor $(if ($se.bg) { $se.bg } else { '#F4EFE6' })
    [void]$sb.AppendLine('Style: Ser,' + $FONT.serif + ',64,' + $seInk + ',' + $seInk + ',' + $seBox + ',' + $seBox + ',1,0,0,0,100,100,2,0,3,26,0,5,90,90,0,1')
  }
  foreach ($l in @('', '[Events]', 'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text')) { [void]$sb.AppendLine($l) }
  $head = (Clean $spec.head).ToUpper()
  if ($head) {
    $fs = [Math]::Min(74, [Math]::Floor(960 / ($head.Length * 0.56)))
    $fs = [Math]::Round([Math]::Max(34, $fs) * [Math]::Max(0.7, [Math]::Min(1.2, (Num $look.headScale 1))))
    $col = AssColor $look.headColor
    $colTag = '\1c' + $col.Replace('&H00', '&H') + '&'
    [void]$sb.AppendLine(('Dialogue: 3,{0},{1},Head,,0,0,0,,{{\q2\fad(250,300)\fs{2}\bord13\3c&H000000&{3}}}{4}' -f (T 0.15), (T ($total + 5)), $fs, $colTag, $head))
    [void]$sb.AppendLine(('Dialogue: 4,{0},{1},Head,,0,0,0,,{{\q2\fad(250,300)\fs{2}\bord3\3c{5}&{3}}}{4}' -f (T 0.15), (T ($total + 5)), $fs, $colTag, $head, $col.Replace('&H00', '&H')))
  }
  foreach ($t in @($P.titles)) {
    if ($null -eq $t) { continue }
    $txt = Clean $t.t; if (-not $txt) { continue }
    $s = [double]$t.s; $e = $s + [double]$t.l
    if ($head -and [string]$t.pos -eq 'top') { continue }
    $an = if ([string]$t.pos -eq 'center') { '\an5' } else { '' }
    [void]$sb.AppendLine(('Dialogue: 2,{0},{1},Tit,,0,0,0,,{{\fad(200,200){2}}}{3}' -f (T $s), (T $e), $an, $txt.ToUpper()))
  }
  if ($null -ne $se -and (Clean $se.name)) {
    $sName = (Clean $se.name).ToUpper(); $sPart = [int](Num $se.part 1); $sOf = [int](Num $se.of 1)
    $sFs = [Math]::Max(40, [Math]::Min(64, [Math]::Floor(900 / ([Math]::Max(8, $sName.Length) * 0.62))))
    $oEnd = [Math]::Min(2.6, [Math]::Max(1.2, $total - 0.4))
    [void]$sb.AppendLine(('Dialogue: 6,{0},{1},Ser,,0,0,0,,{{\an5\pos(540,820)\fad(250,300)\fs{2}}}{3}\N{{\fs40\fsp6}}PART {4} OF {5}' -f (T 0.1), (T $oEnd), $sFs, $sName, $sPart, $sOf))
    $nx = (Clean $se.next).ToUpper()
    if ($nx -and $total -ge 6) { [void]$sb.AppendLine(('Dialogue: 6,{0},{1},Ser,,0,0,0,,{{\an5\pos(540,820)\fad(300,200)\fs50}}{2}' -f (T ($total - 2.4)), (T ($total + 0.2)), $nx)) }
  }
  $hi = AssColor $(if ($look.capColor) { $look.capColor } else { '#FFE14D' })
  $hiTag = '{\1c' + $hi.Replace('&H00', '&H') + '&}'
  foreach ($g in @($P.wcaps)) {
    $ws = @($g.w)
    for ($wi = 0; $wi -lt $ws.Count; $wi++) {
      $s = [double]$ws[$wi].s; $e = if ($wi + 1 -lt $ws.Count) { [double]$ws[$wi + 1].s } else { [double]$g.e }
      if ($e - $s -lt 0.04) { continue }
      $parts = @(); for ($wj = 0; $wj -lt $ws.Count; $wj++) { $x = ([string]$ws[$wj].t) -replace '[.,;:]+$', ''; if ($capOutline) { $x = $x.ToUpper() }; if ($wj -eq $wi) { $x = $hiTag + $x + '{\1c&HFFFFFF&}' }; $parts += $x }
      [void]$sb.AppendLine(('Dialogue: 0,{0},{1},Cap,,0,0,0,,{2}' -f (T $s), (T $e), ($parts -join ' ')))
    }
  }
  $capList = @($P.caps | Where-Object { $null -ne $_ } | Sort-Object { [double]$_.s })
  for ($ci2 = 0; $ci2 -lt $capList.Count; $ci2++) {
    $c = $capList[$ci2]
    if ($null -eq $c) { continue }
    $txt = Clean $c.t; if (-not $txt) { continue }
    if ($capOutline) { $txt = $txt.ToUpper() }
    $s = [double]$c.s; $e = $s + [double]$c.l
    if ($ci2 + 1 -lt $capList.Count) { $nx = [double]$capList[$ci2 + 1].s; if ($e -gt $nx) { $e = $nx } }
    if ($e -gt $total) { $e = $total }
    if ($e - $s -lt 0.12) { continue }
    [void]$sb.AppendLine(('Dialogue: 0,{0},{1},Cap,,0,0,0,,{2}' -f (T $s), (T $e), $txt))
  }
  [IO.File]::WriteAllText($path, $sb.ToString(), $utf8)
}

# CLIP_1: a clip cut from deep inside a long recording. Instead of reading the whole original from its
# first frame, the editor jumps to 3 seconds before the first part it needs and reads only as far as the
# last part. Every time the studio sent in the original's seconds (parts, heard words, open, only) is
# moved back by the same amount, once.
function SeekSpec($spec) {
  if ($null -ne $spec.PSObject.Properties['seekAt']) { return }
  $min = [double]::MaxValue; $max = 0.0
  foreach ($k in @($spec.keep)) { $a = [double]$k.trim; $b = $a + [double]$k.length; if ($a -lt $min) { $min = $a }; if ($b -gt $max) { $max = $b } }
  $ss = 0.0; if ($min -gt 20 -and $min -lt [double]::MaxValue -and -not $spec.voice -and -not $spec.noSeek) { $ss = [Math]::Floor($min - 3) }
  if ($ss -gt 0) {
    foreach ($k in @($spec.keep)) { $k.trim = [Math]::Round([double]$k.trim - $ss, 3) }
    foreach ($w in @($spec.words)) { if ($null -ne $w -and @($w).Count -ge 3) { $w[0] = [double]$w[0] - $ss; $w[1] = [double]$w[1] - $ss } }
    if ($null -ne $spec.open -and @($spec.open).Count -ge 2) { $spec.open = @(([double]$spec.open[0] - $ss), ([double]$spec.open[1] - $ss)) }
    if ($null -ne $spec.only -and @($spec.only).Count) { $spec.only = @(@($spec.only) | ForEach-Object { , @(([double]$_[0] - $ss), ([double]$_[1] - $ss)) }) }
  }
  $spec | Add-Member -NotePropertyName seekAt -NotePropertyValue $ss -Force
  $spec | Add-Member -NotePropertyName seekLen -NotePropertyValue ([Math]::Ceiling($max - $ss + 4)) -Force
}
# CLIP_1: the original is downloaded once and kept for six hours, so ten clips of one long recording
# share one download. Returns the path of the kept file.
function GetSrc($src) {
  $cdir = Join-Path $work 'src-cache'; New-Item -ItemType Directory -Force $cdir | Out-Null
  Get-ChildItem $cdir -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt (Get-Date).AddHours(-6) } | Remove-Item -Force -ErrorAction SilentlyContinue
  $u = DriveUrl $src
  $sha = [Security.Cryptography.SHA1]::Create(); $key = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($u)) | ForEach-Object { $_.ToString('x2') }); $sha.Dispose()
  $f = Join-Path $cdir "$key.bin"
  if ((Test-Path $f) -and (Get-Item $f).Length -gt 100000) { Write-Host (Say ("  original already here ({0:0} MB), not downloaded again" -f ((Get-Item $f).Length / 1MB))); return $f }
  $part = "$f.part"; if (Test-Path $part) { Remove-Item $part -Force }
  & $curl -s -L --max-time 3600 -o $part $u
  if (-not (Test-Path $part) -or (Get-Item $part).Length -lt 100000) { if (Test-Path $part) { Remove-Item $part -Force }; throw 'the original video would not download' }
  Move-Item $part $f -Force
  return $f
}
# FX_1: named effects learned from an owner's reference reel. The studio sends fx = { names, color, accent, word, tag,
# line, card, ask }; the worker places each one in its own stretch of the finished video. A studio whose saved look
# lists no effects sends nothing and its videos come out exactly as before.
#   punch       a quick push-in, twice
#   colourframe the picture steps back into a frame on a flat colour, one script word above it
#   bigword     one big word above the head that changes colour part-way
#   lettermask  the picture shows only through giant block letters on a flat colour
#   wallfall    a wall of stills from the same video falls behind the framed picture
#   strip       a strip of stills from the same video crosses at chest level
#   card        a note card slides up, holds a line of text, slides away
#   endcard     the last frame freezes, blurs and greys under a closing question
# REEL4_1 (2026-12-14), four more looks from an owner's reference reel:
#   snap        a flash, the picture snaps to black and white, then a flash back to colour
#   colourcycle the background behind the person cycles through the studio's colours (fx.cycle)
#   reelscroll  the owner's old reels scroll up past, behind the person
#   doodle      hand-drawn doodles (hearts, stars, sparkles, a squiggle, an arrow) pop in around the person
function FxHex($h, $d) { $x = ([string]$h).TrimStart('#'); if ($x -notmatch '^[0-9A-Fa-f]{6}$') { $x = $d }; return $x.ToUpper() }
function FxWrap($t, $n) { $out = @(); $line = ''; foreach ($w in ((Clean $t) -split '\s+')) { if (-not $w) { continue }; if ($line -and ($line.Length + 1 + $w.Length) -gt $n) { $out += $line; $line = $w } else { $line = if ($line) { "$line $w" } else { $w } } }; if ($line) { $out += $line }; return $out }
function PlanFx($spec, $total) {
  $R = [pscustomobject]@{ list = @(); punch = @(); endLen = 0.0; color = 'A65A44'; accent = 'F7A8C4'; top = 0.3; big = $false; pull = 0.0; mw = 0.0; mh = 0.0; xs = @(); heads = @(); bandL = @(); bandLo = @(); bandHi = @(); fs0 = 1.0; fy0 = 0.0 }
  $fx = $spec.fx; if ($null -eq $fx -or $spec.voice -or $spec.musicOnly) { return $R }
  $R.color = FxHex $fx.color 'A65A44'; $R.accent = FxHex $fx.accent 'F7A8C4'
  $names = @(); foreach ($n in @($fx.names)) { $n = ([string]$n).ToLower().Trim(); if ($n -and $names -notcontains $n) { $names += $n } }
  # HOOKS7_1: an opening move the owner chose for this one video, in its first seconds
  #   pullback    starts 3x close on the subject and eases back out over 1.5 s
  #   handwrite   the opening line writes itself on, line by line, in a handwriting font
  #   lowbattery  a drawn phone-style pop-up card drops in with the opening line, then leaves
  if ($names -contains 'pullback' -and $total -ge 3) { $R.pull = 1.5 }
  if ($names -contains 'handwrite' -and (Clean $fx.hand) -and $total -ge 3.2) { $R.list += [pscustomobject]@{ n = 'handwrite'; s = 0.12; e = 2.6 } }
  elseif ($names -contains 'lowbattery' -and (Clean $fx.pop) -and $total -ge 3.4) { $R.list += [pscustomobject]@{ n = 'lowbattery'; s = 0.3; e = 3.0 } }
  # a short video (under 8 s) still gets the words that follow, straight after any opening move
  if ($total -lt 8 -and $total -ge 4.5 -and $names -contains 'wordsfollow' -and (Clean $fx.follow)) { $w0 = $(if ($R.pull -gt 0 -or @($R.list).Count) { 1.7 } else { 0.6 }); $R.list += [pscustomobject]@{ n = 'wordsfollow'; s = $w0; e = [Math]::Round([Math]::Min($total - 0.3, $w0 + 4.4), 2) } }
  if (-not $names.Count -or $total -lt 8) { return $R }
  $need = @{ bigword = 'word'; lettermask = 'line'; card = 'card'; endcard = 'ask'; wordsfollow = 'follow' }
  $len = @{ colourframe = 2.4; bigword = 4.0; lettermask = 2.6; wallfall = 3.2; strip = 4.0; card = 4.6; snap = 3.6; colourcycle = 4.0; reelscroll = 3.6; doodle = 3.6; wordsfollow = 4.4 }
  $body = @(); foreach ($n in $names) { if (-not $len.ContainsKey($n)) { continue }; if ($need.ContainsKey($n) -and -not (Clean $fx.($need[$n]))) { continue }; $body += $n }
  if ($names -contains 'punch') { $R.punch += , @(0.0, 2.4, 1.6); $s = [Math]::Round($total * 0.86, 2); if ($s -gt 6 -and $s + 1.4 -lt $total - 0.3) { $R.punch += , @($s, ($s + 1.4), 0.3) } }
  if ($names -contains 'endcard' -and (Clean $fx.ask)) { $R.endLen = 2.6 }
  $a = $(if (@($R.punch).Count) { 2.6 } else { 1.5 }); if ($R.pull -gt 0 -or @($R.list).Count) { $a = [Math]::Max($a, 3.1) }; $b = $total - 1.2; $max = [int][Math]::Floor(($b - $a) / 4.5); if ($body.Count -gt $max) { $body = @($body | Select-Object -First ([Math]::Max(0, $max))) }
  if ($body.Count) {
    $slot = ($b - $a) / $body.Count
    for ($i = 0; $i -lt $body.Count; $i++) { $n = $body[$i]; $l = [Math]::Min($len[$n], $slot * 0.8); $s = [Math]::Round($a + $i * $slot + ($slot - $l) * 0.35, 2); $R.list += [pscustomobject]@{ n = $n; s = $s; e = [Math]::Round($s + $l, 2) } }
  }
  return $R
}
function FxAss($spec, $F, $path, $total, $maskPath, $backPath) {
  # the words of the effects ride in the same caption file, so they use the same fonts on this PC and in the cloud
  $fx = $spec.fx; $ev = @(); $mk = @(); $bk = @()
  $acc = AssColor $F.accent; $capMid = ([string]$spec.look.capPlace -eq 'mid')
  foreach ($x in @($F.list)) {
    $s = T $x.s; $e = T $x.e
    if ($x.n -eq 'bigword') {
      $w = (Clean $fx.word); if ($w.Length -gt 9) { $w = $w.Substring(0, 9) }; $fs = [Math]::Min(230, [Math]::Floor(1000 / ([Math]::Max(3, $w.Length) * 0.5))); $m = T ($x.s + ($x.e - $x.s) * 0.6)
      if ($backPath) {
        # behind the person: bigger, lower (head height), and it changes to the accent colour part-way
        $fb = [Math]::Min(420, [Math]::Floor(1040 / ([Math]::Max(3, $w.Length) * 0.5)))
        $wy = [int][Math]::Max($fb * 0.5 + 30, $F.top * 1920 - $fb * 0.12)
        $bk += ('Dialogue: 6,{0},{1},Tit,,0,0,0,,{{\an5\pos(540,{5})\fn{2}\i1\b1\fs{3}\bord0\shad4\4c&H00202020&\4a&H90&\c&H00FFFFFF&\fad(150,0)}}{4}' -f $s, $m, $FONT.serif, $fb, $w.ToLower(), $wy)
        $bk += ('Dialogue: 6,{0},{1},Tit,,0,0,0,,{{\an5\pos(540,{6})\fn{2}\i1\b1\fs{3}\bord0\shad4\4c&H00202020&\4a&H90&\c{5}\fad(0,150)}}{4}' -f $m, $e, $FONT.serif, $fb, $w.ToLower(), $acc, $wy)
      } else {
      $ev += ('Dialogue: 6,{0},{1},Tit,,0,0,0,,{{\an5\pos(540,340)\fn{2}\i1\b1\fs{3}\bord0\shad0\c&H00161616&\fad(150,0)}}{4}' -f $s, $m, $FONT.serif, $fs, $w.ToLower())
      $ev += ('Dialogue: 6,{0},{1},Tit,,0,0,0,,{{\an5\pos(540,340)\fn{2}\i1\b1\fs{3}\bord0\shad0\c{5}\fad(0,150)}}{4}' -f $m, $e, $FONT.serif, $fs, $w.ToLower(), $acc)
      }
    }
    elseif ($x.n -eq 'colourframe' -and (Clean $fx.tag)) {
      $w = (Clean $fx.tag); if ($w.Length -gt 14) { $w = $w.Substring(0, 14) }
      $ev += ('Dialogue: 6,{0},{1},Tit,,0,0,0,,{{\an5\pos(540,272)\fn{2}\i1\fs104\bord0\shad0\c&H00FFFFFF&\fad(120,120)}}{3}' -f $s, $e, $FONT.serif, $w.ToLower())
    }
    elseif ($x.n -eq 'card') {
      $y = if ($capMid) { 1560 } else { 1170 }; $lines = @(FxWrap $fx.card 24 | Select-Object -First 3); $in = T ($x.s + 0.35); $out = T ($x.e - 0.35)
      $box = '{\p1}m 34 0 l 886 0 b 905 0 920 15 920 34 l 920 286 b 920 305 905 320 886 320 l 34 320 b 15 320 0 305 0 286 l 0 34 b 0 15 15 0 34 0{\p0}'
      $bt = '\an5\bord0\shad0\c&H00E9F2F7&'; $tt = ('\an5\fn{0}\fs64\b1\bord0\shad0\c&H00262626&' -f $FONT.clean); $txt = ($lines -join '\N')
      $ev += ('Dialogue: 4,{0},{1},Tit,,0,0,0,,{{{2}\move(540,2120,540,{3})}}{4}' -f $s, $in, $bt, $y, $box); $ev += ('Dialogue: 5,{0},{1},Tit,,0,0,0,,{{{2}\move(540,2120,540,{3})}}{4}' -f $s, $in, $tt, $y, $txt)
      $ev += ('Dialogue: 4,{0},{1},Tit,,0,0,0,,{{{2}\pos(540,{3})}}{4}' -f $in, $out, $bt, $y, $box); $ev += ('Dialogue: 5,{0},{1},Tit,,0,0,0,,{{{2}\pos(540,{3})}}{4}' -f $in, $out, $tt, $y, $txt)
      $ev += ('Dialogue: 4,{0},{1},Tit,,0,0,0,,{{{2}\move(540,{3},540,2120)}}{4}' -f $out, $e, $bt, $y, $box); $ev += ('Dialogue: 5,{0},{1},Tit,,0,0,0,,{{{2}\move(540,{3},540,2120)}}{4}' -f $out, $e, $tt, $y, $txt)
    }
    elseif ($x.n -eq 'doodle') {
      # REEL4_1: doodles pop in one after another around the head, in the accent colour with a white edge
      $hy = [double]$F.top * 1920; if ($hy -lt 300) { $hy = 300 }
      # the doodle colour: fx.doodle, else the first cycle colour, else the accent
      $dh = FxHex $fx.doodle ''; if (-not $dh -and $null -ne $fx.cycle -and @($fx.cycle).Count) { $dh = FxHex @($fx.cycle)[0] '' }; if (-not $dh) { $dh = $F.accent }; $dcol = AssColor $dh
      $shapes = @(
        @{ p = 'm 60 105 b 20 75 0 50 0 30 b 0 10 20 0 35 0 b 48 0 56 8 60 18 b 64 8 72 0 85 0 b 100 0 120 10 120 30 b 120 50 100 75 60 105'; x = 215; y = ($hy - 60); r = -12; o = $false },
        @{ p = 'm 60 0 l 74 42 l 120 42 l 83 68 l 97 112 l 60 86 l 23 112 l 37 68 l 0 42 l 46 42 l 60 0'; x = 860; y = ($hy - 120); r = 10; o = $false },
        @{ p = 'm 50 0 b 54 38 62 46 100 50 b 62 54 54 62 50 100 b 46 62 38 54 0 50 b 38 46 46 38 50 0'; x = 300; y = ($hy - 250); r = 0; o = $false },
        @{ p = 'm 0 20 b 20 0 40 0 60 20 b 80 40 100 40 120 20 b 140 0 160 0 180 20'; x = 770; y = ($hy - 260); r = -8; o = $true },
        @{ p = 'm 0 0 l 90 0 l 90 -20 l 130 10 l 90 40 l 90 20 l 0 20 l 0 0'; x = 190; y = ($hy + 250); r = -25; o = $false },
        @{ p = 'm 50 0 b 54 38 62 46 100 50 b 62 54 54 62 50 100 b 46 62 38 54 0 50 b 38 46 46 38 50 0'; x = 880; y = ($hy + 200); r = 15; o = $false })
      for ($di = 0; $di -lt $shapes.Count; $di++) {
        $sh = $shapes[$di]; $ds = T ($x.s + $di * 0.22); $yy = [int][Math]::Max(110, [Math]::Min(1780, $sh.y)); $dur = [int](([double]$x.e - [double]$x.s - $di * 0.22) * 1000)
        $fill = if ($sh.o) { ('\1a&HFF&\3c{0}\bord10' -f $dcol) } else { ('\1c{0}\3c&H00FFFFFF&\bord7' -f $dcol) }
        $ev += ('Dialogue: 7,{0},{1},Tit,,0,0,0,,{{\an7\pos({2},{3})\p1\shad3\4a&HA0&{4}\frz{5}\fscx0\fscy0\t(0,180,\fscx165\fscy165)\t(180,300,\fscx145\fscy145)\t(300,{6},\frz{7})\fad(0,180)}}{8}{{\p0}}' -f $ds, $e, ($sh.x - 60), ($yy - 55), $fill, $sh.r, $dur, ($sh.r * -1), $sh.p)
      }
    }
    elseif ($x.n -eq 'handwrite') {
      # HOOKS7_1: the opening line writes itself on, one line after another, in the look's colour with a white edge
      $lines = @(FxWrap $fx.hand 15 | Select-Object -First 3); $n = [Math]::Max(1, $lines.Count); $fs = $(if ($n -ge 3) { 100 } else { 124 }); $step = [Math]::Round($fs * 1.08); $y0 = 470 - ($n - 1) * $step / 2
      $per = [int](1500 / $n); $hc = AssColor $F.color
      for ($i = 0; $i -lt $lines.Count; $i++) {
        $t0 = $i * $per; $yy = [int]($y0 + $i * $step); $wpx = [Math]::Min(1000, [int]($lines[$i].Length * $fs * 0.52) + 40); $l0 = [int](540 - $wpx / 2)
        $ev += ('Dialogue: 8,{0},{1},Tit,,0,0,0,,{{\an5\pos(540,{2})\fn{3}\fs{4}\b1\bord9\3c&H00FFFFFF&\shad3\4a&HA0&\c{5}\clip({6},0,{6},1920)\t({7},{8},\clip({6},0,{9},1920))\fad(0,220)}}{10}' -f $s, $e, $yy, $FONT.hand, $fs, $hc, $l0, $t0, ($t0 + $per), ($l0 + $wpx), $lines[$i])
      }
    }
    elseif ($x.n -eq 'lowbattery') {
      # HOOKS7_1: our own drawn pop-up card (not any phone maker's art or words): a battery running low and the opening line
      $tl = @(FxWrap $fx.pop 20 | Select-Object -First 2); $L = 90; $Tp = 210; $in = [double]$x.s + 0.28; $out = [double]$x.e - 0.28
      $parts = @(
        @{ d = '{\p1}m 40 0 l 860 0 b 882 0 900 18 900 40 l 900 200 b 900 222 882 240 860 240 l 40 240 b 18 240 0 222 0 200 l 0 40 b 0 18 18 0 40 0{\p0}'; dx = 0; dy = 0; st = '\1c&H00F7F7F7&\bord0\shad6\4a&HB0&\4c&H00000000&'; ly = 4 },
        @{ d = '{\p1}m 0 0 l 96 0 l 96 50 l 0 50 l 0 0{\p0}'; dx = 46; dy = 52; st = '\1a&HFF&\bord5\3c&H00303030&\shad0'; ly = 5 },
        @{ d = '{\p1}m 0 0 l 10 0 l 10 22 l 0 22 l 0 0{\p0}'; dx = 147; dy = 66; st = '\1c&H00303030&\bord0\shad0'; ly = 5 },
        @{ d = '{\p1}m 0 0 l 18 0 l 18 38 l 0 38 l 0 0{\p0}'; dx = 53; dy = 58; st = '\1c&H003030E0&\bord0\shad0'; ly = 5 },
        @{ d = ($tl -join '\N'); dx = 200; dy = 34; st = ('\fn{0}\b1\fs56\bord0\shad0\c&H00222222&' -f $FONT.clean); ly = 6 },
        @{ d = 'Keep watching'; dx = 200; dy = 176; st = ('\fn{0}\fs38\bord0\shad0\c&H00707070&' -f $FONT.clean); ly = 6 })
      foreach ($pt in $parts) {
        $px = $L + $pt.dx; $py = $Tp + $pt.dy; $up = -300 + $pt.dy
        $ev += ('Dialogue: {0},{1},{2},Tit,,0,0,0,,{{\an7\move({3},{4},{3},{5}){6}}}{7}' -f $pt.ly, $s, (T $in), $px, $up, $py, $pt.st, $pt.d)
        $ev += ('Dialogue: {0},{1},{2},Tit,,0,0,0,,{{\an7\pos({3},{4}){5}}}{6}' -f $pt.ly, (T $in), (T $out), $px, $py, $pt.st, $pt.d)
        $ev += ('Dialogue: {0},{1},{2},Tit,,0,0,0,,{{\an7\move({3},{4},{3},{5}){6}}}{7}' -f $pt.ly, (T $out), $e, $px, $py, $up, $pt.st, $pt.d)
      }
    }
    elseif ($x.n -eq 'wordsfollow') {
      # HOOKS7_1: big words stand behind the person and slide along with them as they walk; with nobody steady in the picture they drift across the top
      $ws = @((Clean $fx.follow).ToUpper() -split '\s+' | Where-Object { $_ } | Select-Object -First 2); $long = ($ws | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum
      # one line across, at head height: the head hides the middle of the words and the ends show either side
      $txt = ($ws -join ' '); $fs = [Math]::Min(330, [Math]::Floor(1010 / ([Math]::Max(4, $txt.Length) * 0.62)))
      $wy = [int][Math]::Max($fs * 0.5 + 60, [Math]::Min(1150, [double]$F.top * 1920 + $fs * 0.22))
      # WORDBAND_1: put the words in the clearest strip above the head when it fits, so the whole word reads; colour picked to stand out from what is behind it
      $wb = WordBand $F $fs $txt.Length
      if ($wb.above) { $fs = $wb.fs; $wy = $wb.y }
      $wcol = WordColour $F $wy @($F.accent, $F.color)
      $st = ('\an5\fn{0}\b1\fs{1}\bord{3}\3c{4}\shad4\4c&H00202020&\4a&HA0&\c{2}' -f $FONT.box, $fs, (AssColor $wcol.c), $(if ($wcol.edge) { 3 } else { 0 }), (AssColor $wcol.o))
      Say ("words that follow: head top " + [string]$wb.ht + ", ") | Out-Null; Say ('words that follow: ' + $(if ($wb.above) { 'above the head' } else { 'behind the head' }) + ', size ' + $fs + ', colour ' + $wcol.c + ' (contrast ' + $wcol.r + ')') | Out-Null
      $x | Add-Member -NotePropertyName half -NotePropertyValue ([Math]::Min(500, $txt.Length * $fs * 0.31 + 30)) -Force
      $fpath = @($x.path)
      if ($backPath -and $fpath.Count -ge 2) {
        for ($i = 0; $i -lt $fpath.Count - 1; $i++) {
          $a0 = $fpath[$i]; $a1 = $fpath[$i + 1]; $fad = $(if ($i -eq 0) { '\fad(200,0)' } elseif ($i -eq $fpath.Count - 2) { '\fad(0,200)' } else { '' })
          $bk += ('Dialogue: 6,{0},{1},Tit,,0,0,0,,{{{2}\move({3},{5},{4},{5}){6}}}{7}' -f (T $a0[0]), (T $a1[0]), $st, [int][Math]::Max($x.half + 20, [Math]::Min(1060 - $x.half, [double]$a0[1])), [int][Math]::Max($x.half + 20, [Math]::Min(1060 - $x.half, [double]$a1[1])), $wy, $fad, $txt)
        }
      } else {
        $ev += ('Dialogue: 6,{0},{1},Tit,,0,0,0,,{{{2}\move({4},{5},{6},{5})\fad(200,200)}}{3}' -f $s, $e, $st, $txt, [int][Math]::Max($x.half + 20, 400), $wy, [int][Math]::Min(1060 - $x.half, 680))
      }
    }
    elseif ($x.n -eq 'lettermask') {
      $ws = @((Clean $fx.line).ToUpper() -split '\s+' | Where-Object { $_ } | Select-Object -First 4); $longest = ($ws | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum
      $fs = [Math]::Min(430, [Math]::Floor(1010 / ([Math]::Max(2, $longest) * 0.66))); $fs = [Math]::Min($fs, [Math]::Floor(1500 / ([Math]::Max(1, $ws.Count) * 0.9))); $step = [Math]::Round($fs * 0.9); $y0 = 960 - ($ws.Count - 1) * $step / 2
      for ($i = 0; $i -lt $ws.Count; $i++) { $mk += ('Dialogue: 0,{0},{1},Tit,,0,0,0,,{{\an5\pos(540,{2})\fn{3}\b1\fs{4}\bord0\shad0\c&H00FFFFFF&}}{5}' -f $s, $e, [Math]::Round($y0 + $i * $step), $FONT.box, $fs, $ws[$i]) }
    }
  }
  if ($F.endLen -gt 0) {
    $lines = @(FxWrap $fx.ask 20 | Select-Object -First 4)
    $ev += ('Dialogue: 6,{0},{1},Tit,,0,0,0,,{{\an5\pos(540,820)\fn{2}\i1\fs92\bord0\shad0\c&H00FFFFFF&\fad(250,0)}}{3}' -f (T ($total + 0.15)), (T ($total + $F.endLen)), $FONT.serif, ($lines -join '\N'))
  }
  $hide = @(); foreach ($x in @($F.list)) { if ($x.n -eq 'lettermask' -or $x.n -eq 'bigword' -or $x.n -eq 'handwrite' -or $x.n -eq 'lowbattery') { $hide += , @(([double]$x.s - 0.2), ([double]$x.e + 0.2)) } }
  if ($F.endLen -gt 0) { $hide += , @(($total - 0.1), ($total + 99)) }
  if ($hide.Count) {
    $vis = @(); $at = 0.15; foreach ($h in @($hide | Sort-Object { $_[0] })) { if ($h[0] - $at -gt 0.7) { $vis += , @($at, $h[0]) }; if ($h[1] -gt $at) { $at = $h[1] } }
    if (($total + 5) - $at -gt 0.7 -and $F.endLen -le 0) { $vis += , @($at, ($total + 5)) }
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($l in [IO.File]::ReadAllLines($path, $utf8)) {
      $m = [regex]::Match($l, '^(Dialogue: [34],)[^,]+,[^,]+,(Head,.*)$')
      if ($m.Success) { foreach ($v in $vis) { $out.Add($m.Groups[1].Value + (T $v[0]) + ',' + (T $v[1]) + ',' + $m.Groups[2].Value) } } else { $out.Add($l) }
    }
    [IO.File]::WriteAllText($path, (($out -join "`r`n") + "`r`n"), $utf8)
  }
  if ($ev.Count) { [IO.File]::AppendAllText($path, (($ev -join "`r`n") + "`r`n"), $utf8) }
  if ($mk.Count) {
    $h = @('[Script Info]', 'ScriptType: v4.00+', 'PlayResX: 1080', 'PlayResY: 1920', 'WrapStyle: 2', '', '[V4+ Styles]', 'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding',
      ('Style: Tit,' + $FONT.box + ',300,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,1,0,0,0,100,100,0,0,1,0,0,5,0,0,0,1'), '', '[Events]', 'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text')
    [IO.File]::WriteAllText($maskPath, ((($h + $mk) -join "`r`n") + "`r`n"), $utf8)
  }
  if ($bk.Count -and $backPath) {
    $h = @('[Script Info]', 'ScriptType: v4.00+', 'PlayResX: 1080', 'PlayResY: 1920', 'WrapStyle: 2', '', '[V4+ Styles]', 'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding',
      ('Style: Tit,' + $FONT.serif + ',300,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,1,0,0,0,100,100,0,0,1,0,0,5,0,0,0,1'), '', '[Events]', 'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text')
    [IO.File]::WriteAllText($backPath, ((($h + $bk) -join "`r`n") + "`r`n"), $utf8)
  }
}

# HOOKS7_1: where the person stands across the finished video, as [seconds, pixels across] every quarter second, read
# from the cut-out (cut-out frames are the picture's own frames, every 5th one) through the segments in the order they play
function WordBand($F, $fs, $n) {
  # WORDBAND_1: the strip between the header and the top of the head, from the cut-out; the word goes there when it fits at a readable size
  $hs = @(@($F.heads) | Where-Object { [double]$_ -ge 0 } | ForEach-Object { [double]$_ } | Sort-Object)
  if ($hs.Count -lt 3) { return @{ above = $false; ht = -1 } }
  $ht = $hs[[int][Math]::Floor($hs.Count * 0.25)]
  $hy = (($ht - 0.5) * [double]$F.fs0 + 0.5 + [double]$F.fy0) * 1920
  $top = 250; $room = $hy - 40 - $top
  $f2 = [Math]::Min([double]$fs, $room / 0.8)
  if ($f2 -lt 140) { return @{ above = $false; ht = [Math]::Round($ht, 3) } }
  return @{ above = $true; ht = [Math]::Round($ht, 3); fs = [int][Math]::Floor($f2); y = [int]($top + $room / 2) }
}

function WordColour($F, $wy, $brand) {
  # WORDBAND_1: pick the studio colour that stands out most from the background behind the word; fall back to near-black or white, with an outline
  # the background behind the word changes as the camera moves: a colour must stand out from both its darker and its lighter moments
  $Ls = @(128.0); $b = @($F.bandL)
  if ($b.Count -eq 16) { $sy = (($wy / 1920 - 0.5 - [double]$F.fy0) / [Math]::Max(0.2, [double]$F.fs0)) + 0.5; $k = [int][Math]::Max(0, [Math]::Min(15, [Math]::Floor($sy * 16)))
    $Ls = @([double]$b[$k]); if (@($F.bandLo).Count -eq 16) { $Ls = @([double]$F.bandLo[$k], [double]$b[$k], [double]$F.bandHi[$k]) } }
  $lin = { param($c) $c = $c / 255.0; if ($c -le 0.03928) { $c / 12.92 } else { [Math]::Pow(($c + 0.055) / 1.055, 2.4) } }
  $rel = { param($h) $h = ([string]$h).TrimStart('#'); if ($h -notmatch '^[0-9A-Fa-f]{6}$') { return 1.0 }; 0.2126 * (& $lin ([Convert]::ToInt32($h.Substring(0, 2), 16))) + 0.7152 * (& $lin ([Convert]::ToInt32($h.Substring(2, 2), 16))) + 0.0722 * (& $lin ([Convert]::ToInt32($h.Substring(4, 2), 16))) }
  $Lb = & $lin $Ls[[int][Math]::Floor($Ls.Count / 2)]
  $ratio = { param($h) $a = & $rel $h; $m = 99.0; foreach ($l in $Ls) { $q = & $lin $l; $hi = [Math]::Max($a, $q); $lo = [Math]::Min($a, $q); $m = [Math]::Min($m, ($hi + 0.05) / ($lo + 0.05)) }; $m }
  $best = $null; $br = 0.0
  foreach ($c in @($brand)) { if (-not $c) { continue }; $r = & $ratio $c; if ($r -gt $br) { $best = ([string]$c).TrimStart('#'); $br = $r } }
  if ($br -ge 3.0) { return @{ c = $best; o = $(if ((& $rel $best) -gt 0.3) { '1A1A1A' } else { 'FFFFFF' }); edge = ($br -lt 4.5); r = [Math]::Round($br, 1) } }
  $dark = '161210'; $rd = & $ratio $dark; $rw = & $ratio 'FFFFFF'
  if ($rd -ge $rw) { return @{ c = $dark; o = 'FFFFFF'; edge = $true; r = [Math]::Round($rd, 1) } }
  return @{ c = 'FFFFFF'; o = '1A1A1A'; edge = $true; r = [Math]::Round($rw, 1) }
}

function FxFollow($P, $F, $Sc, $fx0, $s, $e) {
  $xs = @($F.xs); if ($xs.Count -lt 2 -or $F.mw -le 0 -or $F.mh -le 0) { return @() }
  $L = New-Object System.Collections.Generic.List[int]; foreach ($sg in @($P.segs)) { for ($k = [int]$sg.A; $k -lt [int]$sg.B; $k++) { $L.Add($k) } }
  $ord = $L  # the segments are already in the order they play (an opening sentence lifted to the front included)
  $scl = [Math]::Max(1080 / $F.mw, 1920 / $F.mh); $W = $F.mw * $scl; $out = @(); $last = -1.0
  for ($t = [double]$s; $t -le [double]$e + 0.001; $t += 0.25) {
    $fi = [int][Math]::Floor($t * 30); if ($fi -ge $ord.Count) { $fi = $ord.Count - 1 }; if ($fi -lt 0) { continue }
    $xi = [int][Math]::Floor($ord[$fi] / 5); $v = -1.0
    for ($d = 0; $d -lt 12 -and $v -lt 0; $d++) { foreach ($j in @(($xi - $d), ($xi + $d))) { if ($v -lt 0 -and $j -ge 0 -and $j -lt $xs.Count -and [double]$xs[$j] -ge 0) { $v = [double]$xs[$j] } } }
    if ($v -lt 0) { if ($last -ge 0) { $px = $last } else { continue } }
    else { $xo = $v * $W - ($W - 1080) / 2; $px = ($xo - 540) * $Sc + 540 + $fx0 * 1080; $px = [Math]::Max(220, [Math]::Min(860, $px)) }
    if ($last -ge 0) { $px = 0.6 * $px + 0.4 * $last }
    $last = $px; $out += , @([Math]::Min($t, [double]$e), [Math]::Round($px))
  }
  return $out
}

function Render($spec, $dir, $bitK) {
  # OWNFIX_1 (2027-01-01): "music only" (an owner's ask: "add only music. take my voice out"). The owner's own video whole, her
  # voice taken out, the studio's music under it, and no captions of what she said (there is nothing said to show).
  if ($spec.musicOnly) {
    foreach ($k0 in @('caps', 'titles', 'words', 'finalWords')) { $spec | Add-Member -NotePropertyName $k0 -NotePropertyValue @() -Force }
    $spec | Add-Member -NotePropertyName wordCaps -NotePropertyValue $false -Force
    $spec | Add-Member -NotePropertyName head -NotePropertyValue '' -Force
    if (-not @($spec.keep).Count) {
      $mSrc = if ($spec.PSObject.Properties['srcPath'] -and $spec.srcPath) { [string]$spec.srcPath } else { (Join-Path $dir 'src.bin') }
      $mLen = 0.0; [void][double]::TryParse(([string](& ffprobe -v error -show_entries format=duration -of csv=p=0 $mSrc | Select-Object -First 1)), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$mLen)
      if ($mLen -le 0.5) { throw 'the original video would not open' }
      $spec | Add-Member -NotePropertyName keep -NotePropertyValue @([pscustomobject]@{ trim = 0.0; start = 0.0; length = [Math]::Round($mLen - 0.05, 3) }) -Force
    }
  }
  if (-not @($spec.keep).Count) { throw 'the job has no video parts' }
  SeekSpec $spec
  $P = PlanEdit $spec
  $total = $P.total
  MakeAss $spec (Join-Path $dir 'job.ass') $total $P
  $ci = [Globalization.CultureInfo]::InvariantCulture
  # FX_1: the effects this video gets, and their words added to the caption file
  $F = PlanFx $spec $total
  # BEHIND_1: when a person is steady in the picture, colour, big word, wall and strip go BEHIND them
  $srcM = if ($spec.PSObject.Properties['srcPath'] -and $spec.srcPath) { [string]$spec.srcPath } else { (Join-Path $dir 'src.bin') }
  $bhNames = @('colourframe', 'bigword', 'wallfall', 'strip', 'colourcycle', 'reelscroll', 'wordsfollow'); $bhN = @($F.list | Where-Object { $bhNames -contains $_.n }).Count
  $hasMatte = $false; $matteFile = Join-Path $dir 'matte.mp4'; Remove-Item $matteFile -ErrorAction SilentlyContinue
  if (($bhN -gt 0 -or $F.pull -gt 0) -and [string]$spec.fx.behind -ne 'off' -and -not (Test-Path (Join-Path $dir 'voice.bin'))) {
    $py = MattePy; $msc = Join-Path $root 'matte.py'
    if ($py -and (Test-Path $msc)) {
      try {
        $ma = @($msc, $srcM, $matteFile); if ([double]$spec.seekAt -gt 0) { $ma += @(([double]$spec.seekAt).ToString('0.###', $ci), ([double]$spec.seekLen).ToString('0.###', $ci)) }
        $ErrorActionPreference = 'Continue'; $mr = & $py @ma 2>$null; $ErrorActionPreference = 'Stop'; $hasMatte = ($LASTEXITCODE -eq 0) -and (Test-Path $matteFile)
        if ($hasMatte) { try { $mj = ([string]($mr | Select-Object -Last 1)) | ConvertFrom-Json; $tp = [double]$mj.top; $cv = [double]$mj.cover
          $fs0 = 1.0; $fy0 = 0.0; if ($null -ne $spec.fill -and (Num $spec.fill.scale 1) -gt 1.01) { $fs0 = [Math]::Min(2.3, (Num $spec.fill.scale 1)); try { if ($null -ne $spec.fill.y) { $fy0 = [double]$spec.fill.y } } catch {} }
          $F.top = [Math]::Max(0.02, [Math]::Min(0.7, ($tp - 0.5) * $fs0 + 0.5 + $fy0)); $F.big = ($cv * $fs0) -gt 0.42
          if ($null -ne $mj.xs) { $F.xs = @($mj.xs); $F.mw = [double]$mj.w; $F.mh = [double]$mj.h }; if ($null -ne $mj.heads) { $F.heads = @($mj.heads) }; if ($null -ne $mj.bandL) { $F.bandL = @($mj.bandL) }; if ($null -ne $mj.bandLo) { $F.bandLo = @($mj.bandLo); $F.bandHi = @($mj.bandHi) }; $F.fs0 = $fs0; $F.fy0 = $fy0
          $fx0 = 0.0; try { if ($null -ne $spec.fill -and $null -ne $spec.fill.x -and (Num $spec.fill.scale 1) -gt 1.01) { $fx0 = [double]$spec.fill.x } } catch {}
          foreach ($xi in @($F.list | Where-Object { $_.n -eq 'wordsfollow' })) { try { $fp = @(FxFollow $P $F $fs0 $fx0 $xi.s $xi.e); $xi | Add-Member -NotePropertyName path -NotePropertyValue $fp -Force; Say ('words that follow: ' + $fp.Count + ' points') | Out-Null } catch { Say ('words that follow skipped: ' + $_.Exception.Message + ' line ' + $_.InvocationInfo.ScriptLineNumber) | Out-Null } } } catch {} }
        Say ('cut-out: ' + ([string]($mr | Select-Object -Last 1)).Substring(0, [Math]::Min(240, ([string]($mr | Select-Object -Last 1)).Length))) | Out-Null
      } catch { $hasMatte = $false; Say ('cut-out skipped: ' + $_.Exception.Message) | Out-Null }
      $ErrorActionPreference = 'Stop'
    }
  }
  $backFile = if ($hasMatte) { Join-Path $dir 'fxback.ass' } else { $null }
  if ($backFile) { Remove-Item $backFile -ErrorAction SilentlyContinue }
  if (@($F.list).Count -or $F.endLen -gt 0) { FxAss $spec $F (Join-Path $dir 'job.ass') $total (Join-Path $dir 'fxmask.ass') $backFile }
  $fxN = { param($v) ([double]$v).ToString('0.###', $ci) }
  $g = New-Object System.Text.StringBuilder
  # whole frames picked by number, sound picked in frame-sized blocks, so picture and sound stay together
  $pick = (@($P.segs | ForEach-Object { "gte(n,$($_.A))*lt(n,$($_.B))" }) -join '+')
  [void]$g.Append("[0:v]setpts=PTS-STARTPTS,fps=30,select='${pick}',setpts=N/30/TB,scale=1080:1920:force_original_aspect_ratio=increase,crop=1080:1920[vc0];")
  # OPEN_1: the picked frames are in the order they were said; the opening sentence is lifted to the front
  $hasVoice = Test-Path (Join-Path $dir 'voice.bin')
  $mv = $P.move; if ($hasVoice) { $mv = $null }
  $mvParts = @(); if ($mv) { $mvParts += , @($mv.a, $mv.b); if ($mv.a -gt 0) { $mvParts += , @(0, $mv.a) }; if ($mv.b -lt $mv.frames) { $mvParts += , @($mv.b, $mv.frames) } }
  if ($mvParts.Count -ge 2) {
    $mn = $mvParts.Count; [void]$g.Append("[vc0]split=$mn" + ((0..($mn - 1) | ForEach-Object { "[vs$_]" }) -join '') + ';')
    for ($mi = 0; $mi -lt $mn; $mi++) { [void]$g.Append("[vs$mi]trim=start_frame=$($mvParts[$mi][0]):end_frame=$($mvParts[$mi][1]),setpts=PTS-STARTPTS[vm$mi];") }
    [void]$g.Append(((0..($mn - 1) | ForEach-Object { "[vm$_]" }) -join '') + "concat=n=${mn}:v=1:a=0[vc];")
  } else { [void]$g.Append('[vc0]null[vc];') }
  # G_1: voice.bin is a finished voice track (a Spanish edition) laid under the picture as it is;
  # clean = room hum and hiss taken down before the cut
  # VOICE_1: clean = "strong" is the owner's own pick for a noisy phone video: deeper noise cut, then the gaps between words pulled down
  $off = if ($hasVoice) { 2 } else { 1 }
  if ($hasVoice) { [void]$g.Append("[1:a]asetpts=PTS-STARTPTS,aresample=48000[ac];") }
  else {
    $cl = if ([string]$spec.clean -eq 'strong') { 'highpass=f=90,afftdn=nr=20:nf=-35:tn=1,agate=threshold=0.012:ratio=2:attack=8:release=250:range=0.3,' } elseif ($spec.clean) { 'highpass=f=70,afftdn=nr=10:nf=-45:tn=1,' } else { '' }
    [void]$g.Append("[0:a]asetpts=PTS-STARTPTS,aresample=48000,${cl}asetnsamples=n=1600:p=0,aselect='${pick}',asetpts=N/48000/TB[ac0];")
    if ($mvParts.Count -ge 2) {
      $mn = $mvParts.Count; [void]$g.Append("[ac0]asplit=$mn" + ((0..($mn - 1) | ForEach-Object { "[as$_]" }) -join '') + ';')
      for ($mi = 0; $mi -lt $mn; $mi++) { [void]$g.Append("[as$mi]atrim=start_sample=$($mvParts[$mi][0] * 1600):end_sample=$($mvParts[$mi][1] * 1600),asetpts=PTS-STARTPTS[am$mi];") }
      [void]$g.Append(((0..($mn - 1) | ForEach-Object { "[am$_]" }) -join '') + "concat=n=${mn}:v=0:a=1[ac];")
    } else { [void]$g.Append('[ac0]anull[ac];') }
  }
  $cur = 'vc'
  # FILLFREE_1: fill the screen. When the studio measured empty bands around the picture it sends
  # fill = { scale, x, y } (x right and y up, as shares of the frame); the picture is enlarged and
  # re-centred so the bands fall outside the frame.
  $fl = $spec.fill
  if ($null -ne $fl -and (Num $fl.scale 1) -gt 1.01) {
    $S = [Math]::Min(2.3, (Num $fl.scale 1)); $fw = 2 * [Math]::Floor(540 * $S); $fh = 2 * [Math]::Floor(960 * $S)
    $fx = 0.0; $fy = 0.0; try { if ($null -ne $fl.x) { $fx = [double]$fl.x }; if ($null -ne $fl.y) { $fy = [double]$fl.y } } catch {}
    $x0 = [int][Math]::Max(0, [Math]::Min($fw - 1080, [Math]::Round(($fw - 1080) / 2 - $fx * 1080)))
    $y0 = [int][Math]::Max(0, [Math]::Min($fh - 1920, [Math]::Round(($fh - 1920) / 2 + $fy * 1920)))
    [void]$g.Append("[vc]scale=${fw}:${fh},crop=1080:1920:${x0}:${y0}[vf];")
    $cur = 'vf'
  }
  if (@($P.zoom).Count -or @($F.punch).Count -or $F.pull -gt 0) {
    $z = if (@($P.zoom).Count) { (@($P.zoom | ForEach-Object { 'between(t,' + ([double]$_[0]).ToString('0.###', $ci) + ',' + ([double]$_[1] - 0.001).ToString('0.###', $ci) + ')' }) -join '+') } else { '0' }
    # FX_1 punch: a quick, deeper push-in on top of the gentle one
    $pz = if (@($F.punch).Count) { (@($F.punch | ForEach-Object { 'between(t,' + (& $fxN $_[0]) + ',' + (& $fxN ($_[1] - 0.001)) + ')*min(1,(t-' + (& $fxN $_[0]) + ')/' + (& $fxN $_[2]) + ')' }) -join '+') } else { '0' }
    # the push-in may be aimed at a subject: fx.focus = [across, down] as parts of the frame, fx.push = how deep
    $pfx = '0.5'; $pfy = '0.3'; $pd = '0.26'
    if ($null -ne $spec.fx) {
      if ($null -ne $spec.fx.focus -and @($spec.fx.focus).Count -ge 2) { $pfx = & $fxN ([Math]::Max(0, [Math]::Min(1, (Num $spec.fx.focus[0] 0.5)))); $pfy = & $fxN ([Math]::Max(0, [Math]::Min(1, (Num $spec.fx.focus[1] 0.3)))) }
      if ($null -ne $spec.fx.push) { $pd = & $fxN ([Math]::Max(0.15, [Math]::Min(0.6, (Num $spec.fx.push 0.26)))) }
    }
    # HOOKS7_1 pull-back: the first 1.5 s start three times closer and ease back out
    $pb = '0'; if ($F.pull -gt 0) { $pl = & $fxN $F.pull; $pb = "2*lt(t,$pl)*pow(1-t/$pl,2)"; if ($null -eq $spec.fx.focus) { $pfy = & $fxN ([Math]::Max(0.2, [Math]::Min(0.6, [double]$F.top + 0.08))); $x0p = @(@($F.xs) | Where-Object { [double]$_ -ge 0 } | Select-Object -First 1); if ($x0p.Count -and $F.mw -gt 0) { $sclP = [Math]::Max(1080 / $F.mw, 1920 / $F.mh); $Wp = $F.mw * $sclP; $pfx = & $fxN ([Math]::Max(0.08, [Math]::Min(0.92, ([double]$x0p[0] * $Wp - ($Wp - 1080) / 2) / 1080))) } } }
    [void]$g.Append("[$cur]scale=w='2*trunc(540*(1+0.08*(${z})+${pd}*(${pz})+${pb}))':h='2*trunc(960*(1+0.08*(${z})+${pd}*(${pz})+${pb}))':eval=frame,crop=1080:1920:x='(2*trunc(540*(1+0.08*(${z})+${pd}*(${pz})+${pb}))-1080)*${pfx}':y='(2*trunc(960*(1+0.08*(${z})+${pd}*(${pz})+${pb}))-1920)*${pfy}'[vz];")
    $cur = 'vz'
  }
  $kIn = -1
  if ($hasMatte) {
    $kIn = $off; $off++
    $vst = @($g.ToString().Split(';') | Where-Object { $_ -match '^\[(0:v|v[a-z]+[0-9]*)\]' })
    $kch = (($vst -join ';') + ';').Replace('[0:v]', "[${kIn}:v]")
    $kch = [regex]::Replace($kch, '\[(v[a-z]+[0-9]*)\]', '[k$1]')
    [void]$g.Append($kch)
    [void]$g.Append("[k$cur]format=gray,split=$bhN" + ((0..($bhN - 1) | ForEach-Object { "[km$_]" }) -join '') + ';')
  }
  $ki = 0
  $bi = 0; $bIn = @()
  foreach ($b in @($P.broll)) {
    $bf = Join-Path $dir "b$bi.mp4"
    try { & $curl -s -L --max-time 120 -o $bf $b.src } catch {}
    if (-not (Test-Path $bf) -or (Get-Item $bf).Length -lt 50000) { continue }
    $inN = $off + $bIn.Count; $bIn += "b$bi.mp4"
    $bs = ([double]$b.s).ToString('0.###', $ci); $bl = ([double]$b.l).ToString('0.###', $ci); $be = ([double]$b.s + [double]$b.l).ToString('0.###', $ci)
    [void]$g.Append("[${inN}:v]trim=0:${bl},fps=30,scale=1080:1920:force_original_aspect_ratio=increase,crop=1080:1920,setpts=PTS-STARTPTS+${bs}/TB[b$bi];[$cur][b$bi]overlay=enable='between(t,${bs},${be})':eof_action=pass[vb$bi];")
    $cur = "vb$bi"; $bi++
  }
  # FX_1: each effect is laid over its own stretch; outside that stretch the picture passes through untouched
  $xIn = @(); $fonts = $(if ($isWin) { ":fontsdir='C\:/Windows/Fonts'" } else { '' })
  $srcIn0 = if ($spec.PSObject.Properties['srcPath'] -and $spec.srcPath) { [string]$spec.srcPath } else { 'src.bin' }
  # BEHIND_1: the wall and the strip are made from the owner's own past posts when the studio sends their pictures
  # (fx.wall = picture addresses); with fewer than six usable ones, stills from this same video are used instead
  $needWall = @($F.list | Where-Object { $_.n -eq 'wallfall' -or $_.n -eq 'strip' -or $_.n -eq 'reelscroll' }).Count -gt 0; $wallOk = $false
  $wl = @(); if ($null -ne $spec.fx -and $null -ne $spec.fx.wall) { $wl = @($spec.fx.wall | Where-Object { $_ } | Select-Object -First 24) }
  if ($needWall -and $wl.Count -ge 6) {
    Get-ChildItem $dir -Filter 'wt*.jpg' -ErrorAction SilentlyContinue | Remove-Item -ErrorAction SilentlyContinue
    $wn = 0; $wr = 0
    foreach ($w in $wl) {
      $raw = Join-Path $dir "wr$wr.img"; $wr++; Remove-Item $raw -ErrorAction SilentlyContinue
      try { if ($SpecFile -and ([string]$w) -notmatch '^https?:') { Copy-Item -LiteralPath ([string]$w) $raw } elseif (([string]$w) -match '^https://') { & $curl -s -L --max-time 40 -o $raw ([string]$w) } } catch {}
      if (-not (Test-Path $raw) -or (Get-Item $raw).Length -lt 3000) { continue }
      $tf = Join-Path $dir ('wt{0:D3}.jpg' -f $wn)
      & ffmpeg -y -v error -i $raw -frames:v 1 -vf 'scale=270:480:force_original_aspect_ratio=increase,crop=270:480' $tf 2>&1 | Out-Null
      if ((Test-Path $tf) -and (Get-Item $tf).Length -gt 1500) { $wn++ }
    }
    if ($wn -ge 6) {
      for ($wi = $wn; $wi -lt 24; $wi++) { Copy-Item (Join-Path $dir ('wt{0:D3}.jpg' -f ($wi % $wn))) (Join-Path $dir ('wt{0:D3}.jpg' -f $wi)) -Force }
      Remove-Item (Join-Path $dir 'wall.png'), (Join-Path $dir 'strip.png') -ErrorAction SilentlyContinue
      Push-Location $dir; try { & ffmpeg -y -v error -framerate 1 -i 'wt%03d.jpg' -filter_complex "[0:v]split=2[a][b];[a]tile=4x6[w];[b]select='lt(n,10)',scale=192:340,pad=200:348:4:4:white,tile=10x1[s]" -map '[w]' -frames:v 1 wall.png -map '[s]' -frames:v 1 strip.png 2>&1 | Out-Null } finally { Pop-Location }
      $wallOk = (Test-Path (Join-Path $dir 'wall.png')) -and (Test-Path (Join-Path $dir 'strip.png'))
    }
  }
  if ($needWall -and -not $wallOk) {
    # stills from the same video, made once: a wall of 24 and a strip of 10
    $lo = [double]::MaxValue; $hi = 0.0; foreach ($k in @($spec.keep)) { $ka = [double]$k.trim; $kb = $ka + [double]$k.length; if ($ka -lt $lo) { $lo = $ka }; if ($kb -gt $hi) { $hi = $kb } }
    $span = [Math]::Max(2.0, $hi - $lo); $pa = @('-y', '-v', 'error')
    if ([double]$spec.seekAt -gt 0) { $pa += @('-ss', (& $fxN $spec.seekAt), '-t', (& $fxN $spec.seekLen)) }
    $pa += @('-ss', (& $fxN $lo), '-t', (& $fxN $span), '-i', $srcIn0, '-filter_complex', ("[0:v]fps=" + (& $fxN (24.5 / $span)) + ",split=2[a][b];[a]scale=270:480:force_original_aspect_ratio=increase,crop=270:480,tile=4x6[w];[b]select='lt(n,10)',scale=192:340:force_original_aspect_ratio=increase,crop=192:340,pad=200:348:4:4:white,tile=10x1[s]"), '-map', '[w]', '-frames:v', '1', 'wall.png', '-map', '[s]', '-frames:v', '1', 'strip.png')
    Push-Location $dir; try { & ffmpeg @pa 2>&1 | Out-Null } finally { Pop-Location }
  }
  $fi = 0
  # REEL4_1: the cycle colours come from the studio's look (fx.cycle), else its own two colours plus a blue and a purple
  $cyc = @(); if ($null -ne $spec.fx -and $null -ne $spec.fx.cycle) { foreach ($c in @($spec.fx.cycle)) { $h = FxHex $c ''; if ($h) { $cyc += $h } } }
  if ($cyc.Count -lt 2) { $cyc = @($F.accent, '7FA7D9', '9B7BC4', $F.color) }
  $cycBg = { param($o, $s) $q = "color=c=0x$($cyc[0]):s=1080x1920:r=30"; $n = $cyc.Count; $per = & $fxN (0.9 * $n); for ($c2 = 1; $c2 -lt $n; $c2++) { $q += ",drawbox=c=0x$($cyc[$c2]):t=fill:enable='between(mod(t-$s,$per),$(& $fxN (0.9 * $c2)),$(& $fxN (0.9 * ($c2 + 1))))'" }; return $q + "[${o}bg];" }
  $scrollBg = { param($o, $s, $inN) "color=c=black:s=1080x1920:r=30[${o}b0];[${inN}:v]format=yuv420p,split[${o}w1][${o}w2];[${o}w1][${o}w2]vstack[${o}ww];[${o}b0][${o}ww]overlay=x=0:y='-mod((t-$s)*420,2880)',drawbox=c=black@0.22:t=fill[${o}bg];" }
  foreach ($x in @($F.list)) {
    $s = & $fxN $x.s; $e = & $fxN $x.e; $en = "enable='between(t,$s,$e)'"; $o = "fx$fi"
    if ($hasMatte -and $bhNames -contains $x.n) {
      # the person, cut out of this same stretch of picture; one who fills the frame is set lower over colour and wall, so the background shows
      $pa = "[$cur]split=3[${o}m][${o}s][${o}p];[${o}p][km$ki]alphamerge[${o}pa];"; $ki++; $pov = 'overlay=shortest=1'
      if ($F.big -and ($x.n -eq 'colourframe' -or $x.n -eq 'wallfall')) { $pa = "[$cur]split=3[${o}m][${o}s][${o}p];[${o}p][km$($ki - 1)]alphamerge[${o}pa];"; $pov = 'overlay=0:' + ([int][Math]::Round([Math]::Max(0.0, 0.42 - [double]$F.top) * 1920)) + ':shortest=1' }
      if ($x.n -eq 'colourframe') {
        [void]$g.Append($pa + "[${o}s]nullsink;color=c=0x$($F.color):s=1080x1920:r=30[${o}bg];[${o}bg][${o}pa]${pov}[${o}c];[${o}m][${o}c]overlay=${en}[$o];")
      }
      elseif (($x.n -eq 'bigword' -or $x.n -eq 'wordsfollow') -and $backFile -and (Test-Path $backFile)) {
        [void]$g.Append($pa + "[${o}s]ass=fxback.ass${fonts}[${o}sb];[${o}sb][${o}pa]overlay=shortest=1[${o}c];[${o}m][${o}c]overlay=${en}[$o];")
      }
      elseif ($x.n -eq 'wallfall' -and (Test-Path (Join-Path $dir 'wall.png')) -and (Get-Item (Join-Path $dir 'wall.png')).Length -gt 5000) {
        $inN = $off + $bIn.Count + $xIn.Count; $xIn += 'wall.png'
        [void]$g.Append($pa + "[${o}s]nullsink;color=c=black:s=1080x1920:r=30[${o}bg];[${inN}:v]format=yuv420p[${o}w];[${o}bg][${o}w]overlay=x=0:y='min(0,-960+(t-$s)*300)',drawbox=c=black@0.18:t=fill[${o}wb];[${o}wb][${o}pa]${pov}[${o}c];[${o}m][${o}c]overlay=${en}[$o];")
      }
      elseif ($x.n -eq 'strip' -and (Test-Path (Join-Path $dir 'strip.png')) -and (Get-Item (Join-Path $dir 'strip.png')).Length -gt 5000) {
        $inN = $off + $bIn.Count + $xIn.Count; $xIn += 'strip.png'; $sp = & $fxN (3880 / ([double]$x.e - [double]$x.s)); $sty = [int][Math]::Max(250, [Math]::Min(760, $F.top * 1920 - 150))
        [void]$g.Append($pa + "[${inN}:v]scale=iw*1.4:-2[${o}st];[${o}s][${o}st]overlay=x='1080-(t-$s)*$sp':y=${sty}[${o}sb];[${o}sb][${o}pa]overlay=shortest=1[${o}c];[${o}m][${o}c]overlay=${en}[$o];")
      }
      elseif ($x.n -eq 'colourcycle') {
        [void]$g.Append($pa + "[${o}s]nullsink;" + (& $cycBg $o $s) + "[${o}bg][${o}pa]${pov}[${o}c];[${o}m][${o}c]overlay=${en}[$o];")
      }
      elseif ($x.n -eq 'reelscroll' -and (Test-Path (Join-Path $dir 'wall.png')) -and (Get-Item (Join-Path $dir 'wall.png')).Length -gt 5000) {
        $inN = $off + $bIn.Count + $xIn.Count; $xIn += 'wall.png'
        [void]$g.Append($pa + "[${o}s]nullsink;" + (& $scrollBg $o $s $inN) + "[${o}bg][${o}pa]${pov}[${o}c];[${o}m][${o}c]overlay=${en}[$o];")
      }
      else { [void]$g.Append($pa + "[${o}s]nullsink;[${o}pa]nullsink;[${o}m]null[$o];") }
      $cur = $o
    }
    elseif ($x.n -eq 'snap') {
      # REEL4_1: a white flash, black and white with a little more contrast, a flash back to colour
      $f1 = & $fxN ([double]$x.s + 0.08); $f2 = & $fxN ([double]$x.e - 0.08)
      [void]$g.Append("[$cur]hue=s=0:${en},eq=contrast=1.18:${en},drawbox=c=white@0.7:t=fill:enable='between(t,$s,$f1)+between(t,$f2,$e)'[$o];"); $cur = $o
    }
    elseif ($x.n -eq 'colourcycle') {
      [void]$g.Append((& $cycBg $o $s) + "[$cur]split[${o}m][${o}s];[${o}s]scale=810:1440[${o}ss];[${o}bg][${o}ss]overlay=135:330:shortest=1[${o}c];[${o}m][${o}c]overlay=${en}[$o];"); $cur = $o
    }
    elseif ($x.n -eq 'reelscroll' -and (Test-Path (Join-Path $dir 'wall.png')) -and (Get-Item (Join-Path $dir 'wall.png')).Length -gt 5000) {
      $inN = $off + $bIn.Count + $xIn.Count; $xIn += 'wall.png'
      [void]$g.Append((& $scrollBg $o $s $inN) + "[$cur]split[${o}m][${o}s];[${o}s]scale=810:1440[${o}ss];[${o}bg][${o}ss]overlay=135:240:shortest=1[${o}c];[${o}m][${o}c]overlay=${en}[$o];"); $cur = $o
    }
    elseif ($x.n -eq 'colourframe') {
      [void]$g.Append("color=c=0x$($F.color):s=1080x1920:r=30[${o}bg];[$cur]split[${o}m][${o}s];[${o}s]scale=810:1440[${o}ss];[${o}bg][${o}ss]overlay=135:330:shortest=1[${o}c];[${o}m][${o}c]overlay=${en}[$o];"); $cur = $o
    }
    elseif ($x.n -eq 'lettermask' -and (Test-Path (Join-Path $dir 'fxmask.ass'))) {
      [void]$g.Append("color=c=black:s=1080x1920:r=30,ass=fxmask.ass${fonts},format=gray,split=2[${o}k][${o}k2];[${o}k2]boxblur=9:2,lutyuv=y=val*0.62[${o}ks];color=c=black:s=1080x1920:r=30[${o}bl];[${o}bl][${o}ks]alphamerge[${o}sh];color=c=0x$($F.color):s=1080x1920:r=30[${o}b0];[${o}b0][${o}sh]overlay=9:13[${o}bg];[$cur]split[${o}m][${o}s];[${o}s]eq=brightness=-0.13:contrast=1.3:saturation=1.2[${o}sd];[${o}sd][${o}k]alphamerge[${o}a];[${o}bg][${o}a]overlay=shortest=1[${o}c];[${o}m][${o}c]overlay=${en}[$o];"); $cur = $o
    }
    elseif ($x.n -eq 'wallfall' -and (Test-Path (Join-Path $dir 'wall.png')) -and (Get-Item (Join-Path $dir 'wall.png')).Length -gt 5000) {
      $inN = $off + $bIn.Count + $xIn.Count; $xIn += 'wall.png'
      [void]$g.Append("color=c=black:s=1080x1920:r=30[${o}bg];[${inN}:v]format=yuv420p[${o}w];[${o}bg][${o}w]overlay=x=0:y='min(0,-960+(t-$s)*300)',drawbox=c=black@0.3:t=fill[${o}wb];[$cur]split[${o}m][${o}s];[${o}s]scale=810:1440[${o}ss];[${o}wb][${o}ss]overlay=135:240:shortest=1[${o}c];[${o}m][${o}c]overlay=${en}[$o];"); $cur = $o
    }
    elseif ($x.n -eq 'strip' -and (Test-Path (Join-Path $dir 'strip.png')) -and (Get-Item (Join-Path $dir 'strip.png')).Length -gt 5000) {
      $inN = $off + $bIn.Count + $xIn.Count; $xIn += 'strip.png'; $sy = if ([string]$spec.look.capPlace -eq 'mid') { 1330 } else { 1010 }; $sp = & $fxN (3080 / ([double]$x.e - [double]$x.s))
      [void]$g.Append("[$cur][${inN}:v]overlay=x='1080-(t-$s)*$sp':y=${sy}:${en}[$o];"); $cur = $o
    }
    $fi++
  }
  if ($F.endLen -gt 0) {
    $tt = & $fxN $total; $el = & $fxN $F.endLen
    [void]$g.Append("[$cur]tpad=stop_mode=clone:stop_duration=${el},boxblur=24:2:enable='gte(t,$tt)',hue=s=0.2:enable='gte(t,$tt)',drawbox=c=black@0.38:t=fill:enable='gte(t,$tt)'[fxend];[ac]apad=pad_dur=${el}[acp];"); $cur = 'fxend'
  } else { [void]$g.Append('[ac]anull[acp];') }
  # LOGO_1: the studio's own logo. A small mark in the top-left corner, under the header line and clear of the captions
  # and of the platform buttons on the right; a bigger one on the end card when the video has one. The studio sends the
  # logo picture itself (spec.logo.b64) only when the owner has "Add my logo to my videos" on.
  $hasLogo = $false
  if ($null -ne $spec.logo -and $spec.logo.b64) {
    try { [IO.File]::WriteAllBytes((Join-Path $dir 'logo.png'), [Convert]::FromBase64String([string]$spec.logo.b64)); $hasLogo = ((Get-Item (Join-Path $dir 'logo.png')).Length -gt 200) } catch { $hasLogo = $false }
  }
  if ($hasLogo) {
    $lgN = $off + $bIn.Count + $xIn.Count; $xIn += 'logo.png'
    $tEnd = if ($F.endLen -gt 0) { & $fxN $total } else { '99999' }
    [void]$g.Append("[$cur]ass=job.ass" + $fonts + ",format=yuv420p[lgv0];[${lgN}:v]format=rgba,split=2[lga][lgb];")
    [void]$g.Append("[lga]scale=250:116:force_original_aspect_ratio=decrease,split[lgs1][lgs2];[lgs2]pad=iw+28:ih+22:14:11:color=0xFBF7F1@0.88,drawbox=x=0:y=0:w=iw:h=ih:color=0xFBF7F1@0.88:t=fill:replace=1[lgp];[lgp][lgs1]overlay=14:11[lgm];[lgv0][lgm]overlay=40:262:shortest=1:enable='lt(t,$tEnd)'[lgv1];")
    if ($F.endLen -gt 0 -and $spec.logo.end) { [void]$g.Append("[lgb]scale=520:300:force_original_aspect_ratio=decrease,split[lge1][lge2];[lge2]pad=iw+48:ih+36:24:18:color=0xFBF7F1@0.92,drawbox=x=0:y=0:w=iw:h=ih:color=0xFBF7F1@0.92:t=fill:replace=1[lep];[lep][lge1]overlay=24:18[lge];[lgv1][lge]overlay=(W-w)/2:360:shortest=1:enable='gte(t,$tEnd)',format=yuv420p[v];") }
    else { [void]$g.Append("[lgb]nullsink;[lgv1]format=yuv420p[v];") }
  } else { [void]$g.Append("[$cur]ass=job.ass" + $fonts + ",format=yuv420p[v];") }
  $hasMusic = Test-Path (Join-Path $dir 'music.mp3')
  $mIn = $off + $bIn.Count + $xIn.Count
  if ($spec.musicOnly) {
    # OWNFIX_1: her voice is not used at all; the music is the whole sound, faded in and out
    if (-not $hasMusic) { throw 'music only needs a music track, and none came with the job' }
    $mAll = $total + $F.endLen; $mFo = [Math]::Max(0, $mAll - 1.5)
    [void]$g.Append("[acp]anullsink;[${mIn}:a]asetpts=PTS-STARTPTS,aresample=48000,volume=0.6,afade=t=in:d=0.4,afade=t=out:st=$(& $fxN $mFo):d=1.5,atrim=0:$(& $fxN $mAll)[a]")
  } elseif ($hasMusic) {
    # G_1: the music sits fuller in the gaps and drops under the voice by itself
    $vol = ([Math]::Max(0.06, [Math]::Min(0.3, (Num $spec.music.volume 0.3) * 0.6))).ToString('0.###', $ci)
    [void]$g.Append("[${mIn}:a]volume=${vol}[m];[acp]asplit=2[av][sc];[m][sc]sidechaincompress=threshold=0.05:ratio=3:attack=15:release=350[md];[av][md]amix=inputs=2:duration=first:normalize=0[a]")
  } else { [void]$g.Append('[acp]anull[a]') }
  [IO.File]::WriteAllText((Join-Path $dir 'filter.txt'), $g.ToString(), $utf8)
  $srcIn = if ($spec.PSObject.Properties['srcPath'] -and $spec.srcPath) { [string]$spec.srcPath } else { 'src.bin' }
  $a = @('-y', '-v', 'error')
  if ([double]$spec.seekAt -gt 0) { $a += @('-ss', ([double]$spec.seekAt).ToString('0.###', $ci), '-t', ([double]$spec.seekLen).ToString('0.###', $ci)) }
  $a += @('-i', $srcIn)
  if ($hasVoice) { $a += @('-i', 'voice.bin') }
  if ($hasMatte) { $a += @('-i', 'matte.mp4') }
  foreach ($bf in $bIn) { $a += @('-i', $bf) }
  foreach ($xf in $xIn) { $a += @('-loop', '1', '-framerate', '30', '-i', $xf) }
  if ($hasMusic) { $a += @('-stream_loop', '-1', '-i', 'music.mp3') }
  $a += @((FcOpt), 'filter.txt', '-map', '[v]', '-map', '[a]', '-c:v', 'libx264', '-preset', 'slow')
  if ($bitK) { $a += @('-b:v', "${bitK}k", '-maxrate', "${bitK}k", '-bufsize', "$($bitK * 2)k") } else { $a += @('-crf', '17', '-maxrate', '6500k', '-bufsize', '13000k') }
  $a += @('-c:a', 'aac', '-b:a', '160k', '-shortest', '-movflags', '+faststart', 'out.mp4')
  Push-Location $dir
  try { $err = & ffmpeg @a 2>&1; if ($LASTEXITCODE -ne 0) { throw ('ffmpeg: ' + (($err | Out-String).Trim() -replace '\s+', ' ')) } }
  finally { Pop-Location }
  return ($total + $F.endLen)
}

# REVEAL_1: a before-and-after reveal reel from two of the owner's own pictures (or short clips).
# The studio sends reveal = { a, b, aStill, bStill, aKind, bKind, style, title, print, bg, ink, acc }.
# Before holds, the after is revealed (wipe, slider with a white bar, or a flash), the after holds,
# then both sit side by side. One line of small print can sit at the foot. No voice; music if sent.
function RevGet($u, $still, $kind, $out) {
  Remove-Item $out -ErrorAction SilentlyContinue
  $tryList = @(); if ($kind -ne 'video' -and $still) { $tryList += [string]$still }; $tryList += [string]$u
  foreach ($x in $tryList) {
    if (-not $x) { continue }
    try { if ($x -notmatch '^https?:') { if ($SpecFile -and (Test-Path -LiteralPath $x)) { Copy-Item -LiteralPath $x $out -Force } } else { & $curl -s -L --max-time 300 -o $out (DriveUrl $x) } } catch {}
    if ((Test-Path $out) -and (Get-Item $out).Length -gt 3000) { return }
    Remove-Item $out -ErrorAction SilentlyContinue
  }
  throw 'one of the two pictures would not download'
}
function RenderReveal($spec, $dir) {
  $rv = $spec.reveal; $ci = [Globalization.CultureInfo]::InvariantCulture
  $n = { param($v) ([double]$v).ToString('0.###', $ci) }
  RevGet $rv.a $rv.aStill ([string]$rv.aKind) (Join-Path $dir 'rva.bin')
  RevGet $rv.b $rv.bStill ([string]$rv.bKind) (Join-Path $dir 'rvb.bin')
  $style = ([string]$rv.style).ToLower(); if (@('wipe', 'slider', 'flash') -notcontains $style) { $style = 'wipe' }
  $hold = 2.4; $D = if ($style -eq 'slider') { 2.6 } elseif ($style -eq 'flash') { 0.7 } else { 0.9 }; $after = 3.4; $both = 2.6; $xf = 0.4
  $M = $hold + $D + $after; $total = $M + $both - $xf
  $bg = FxHex $rv.bg 'F4ECE4'; $ink = FxHex $rv.ink '2B211C'; $acc = FxHex $rv.acc 'C9A25E'
  $look = $spec.look
  $headFont = if ($null -ne $look -and $FONT.ContainsKey([string]$look.headFont)) { $FONT[[string]$look.headFont] } else { $FONT.cap }
  # words: title at the top, BEFORE / AFTER tags, small print at the foot
  $sb = New-Object System.Text.StringBuilder
  foreach ($l in @('[Script Info]', 'ScriptType: v4.00+', 'PlayResX: 1080', 'PlayResY: 1920', 'WrapStyle: 0', 'ScaledBorderAndShadow: yes', '', '[V4+ Styles]',
      'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding',
      ('Style: Tit,' + $headFont + ',72,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,1,0,0,0,100,100,0,0,1,8,2,8,60,60,150,1'),
      ('Style: Tag,' + $FONT.box + ',58,' + (AssColor $ink) + ',' + (AssColor $ink) + ',&H10FFFFFF,&H10FFFFFF,0,0,0,0,100,100,3,0,3,16,0,2,60,60,330,1'),
      ('Style: Two,' + $FONT.box + ',46,' + (AssColor $ink) + ',' + (AssColor $ink) + ',&H00FFFFFF,&H00FFFFFF,0,0,0,0,100,100,3,0,1,0,0,5,0,0,0,1'),
      ('Style: Top2,' + $headFont + ',70,' + (AssColor $ink) + ',' + (AssColor $ink) + ',&H00FFFFFF,&H00FFFFFF,1,0,0,0,100,100,0,0,1,0,0,8,60,60,300,1'),
      ('Style: Prt,' + $FONT.clean + ',34,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,4,0,2,60,60,120,1'),
      ('Style: Prt2,' + $FONT.clean + ',34,' + (AssColor $ink) + ',' + (AssColor $ink) + ',&H00FFFFFF,&H00FFFFFF,0,0,0,0,100,100,0,0,1,0,0,2,60,60,120,1'),
      '', '[Events]', 'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text')) { [void]$sb.AppendLine($l) }
  $title = Clean $rv.title; if ($title.Length -gt 60) { $title = $title.Substring(0, 60) }
  $tfs = if ($title) { [Math]::Max(40, [Math]::Min(72, [Math]::Floor(1700 / [Math]::Max(1, $title.Length)))) } else { 72 }
  $mEnd = $M - $xf
  if ($title) {
    [void]$sb.AppendLine(('Dialogue: 3,{0},{1},Tit,,0,0,0,,{{\fad(250,200)\fs{2}}}{3}' -f (T 0.1), (T $mEnd), $tfs, $title))
    [void]$sb.AppendLine(('Dialogue: 3,{0},{1},Top2,,0,0,0,,{{\fad(250,0)\fs{2}}}{3}' -f (T $M), (T ($total + 2)), $tfs, $title))
  }
  $la = Clean $rv.labelA; if (-not $la) { $la = 'BEFORE' }; $lb = Clean $rv.labelB; if (-not $lb) { $lb = 'AFTER' }
  [void]$sb.AppendLine(('Dialogue: 2,{0},{1},Tag,,0,0,0,,{{\fad(200,150)}}{2}' -f (T 0.2), (T ($hold + $D * 0.35)), $la))
  [void]$sb.AppendLine(('Dialogue: 2,{0},{1},Tag,,0,0,0,,{{\fad(200,150)}}{2}' -f (T ($hold + $D * 0.8)), (T $mEnd), $lb))
  [void]$sb.AppendLine(('Dialogue: 2,{0},{1},Two,,0,0,0,,{{\fad(250,0)\pos(275,1500)}}{2}' -f (T $M), (T ($total + 2)), $la))
  [void]$sb.AppendLine(('Dialogue: 2,{0},{1},Two,,0,0,0,,{{\fad(250,0)\pos(805,1500)}}{2}' -f (T $M), (T ($total + 2)), $lb))
  $prt = Clean $rv.print; if ($prt.Length -gt 110) { $prt = $prt.Substring(0, 110) }
  if ($prt) {
    [void]$sb.AppendLine(('Dialogue: 4,{0},{1},Prt,,0,0,0,,{2}' -f (T 0), (T $mEnd), $prt))
    [void]$sb.AppendLine(('Dialogue: 4,{0},{1},Prt2,,0,0,0,,{2}' -f (T $M), (T ($total + 2)), $prt))
  }
  [IO.File]::WriteAllText((Join-Path $dir 'reveal.ass'), $sb.ToString(), $utf8)
  $fonts = $(if ($isWin) { ":fontsdir='C\:/Windows/Fonts'" } else { '' })
  $fit = 'fps=30,scale=1080:1920:force_original_aspect_ratio=increase,crop=1080:1920,setsar=1,format=yuv420p'
  $tr = if ($style -eq 'flash') { 'fadewhite' } else { 'wipeleft' }
  $g = New-Object System.Text.StringBuilder
  [void]$g.Append("[0:v]${fit},split=2[a1][a2];[1:v]${fit},split=2[b1][b2];")
  [void]$g.Append("[a1]trim=0:$(& $n ($hold + $D)),setpts=PTS-STARTPTS[A];[b1]trim=0:$(& $n ($D + $after)),setpts=PTS-STARTPTS[B];")
  [void]$g.Append("[A][B]xfade=transition=${tr}:duration=$(& $n $D):offset=$(& $n $hold)[x0];")
  if ($style -eq 'slider') {
    [void]$g.Append("color=c=white:s=12x1920:r=30:d=$(& $n $M)[bar];[x0][bar]overlay=x='1080*(1-(t-$(& $n $hold))/$(& $n $D))-6':y=0:enable='between(t,$(& $n $hold),$(& $n ($hold + $D)))':shortest=1[x1];")
  } else { [void]$g.Append('[x0]null[x1];') }
  [void]$g.Append("color=c=0x${bg}:s=1080x1920:r=30:d=$(& $n $both)[bb];[a2]trim=0:$(& $n $both),setpts=PTS-STARTPTS,scale=500:888,pad=516:904:8:8:white[as];[b2]trim=0:$(& $n $both),setpts=PTS-STARTPTS,scale=500:888,pad=516:904:8:8:white[bs];")
  [void]$g.Append("[bb][as]overlay=17:520:shortest=1[t1];[t1][bs]overlay=547:520:shortest=1,format=yuv420p,setsar=1[BB];")
  [void]$g.Append("[x1][BB]xfade=transition=fade:duration=$(& $n $xf):offset=$(& $n ($M - $xf))[x2];[x2]ass=reveal.ass${fonts},format=yuv420p[v];")
  $hasMusic = Test-Path (Join-Path $dir 'music.mp3')
  if ($hasMusic) { $vol = ([Math]::Max(0.1, [Math]::Min(0.5, (Num $spec.music.volume 0.3)))).ToString('0.###', $ci); [void]$g.Append("[2:a]volume=${vol},afade=t=in:d=0.4,afade=t=out:st=$(& $n ($total - 1.2)):d=1.2,atrim=0:$(& $n $total)[a]") }
  else { [void]$g.Append("anullsrc=r=48000:cl=stereo,atrim=0:$(& $n $total)[a]") }
  [IO.File]::WriteAllText((Join-Path $dir 'filter.txt'), $g.ToString(), $utf8)
  $a = @('-y', '-v', 'error')
  foreach ($pair in @(@('rva.bin', [string]$rv.aKind), @('rvb.bin', [string]$rv.bKind))) {
    if ($pair[1] -eq 'video') { $a += @('-stream_loop', '-1', '-t', '14', '-i', $pair[0]) } else { $a += @('-loop', '1', '-framerate', '30', '-t', '14', '-i', $pair[0]) }
  }
  if ($hasMusic) { $a += @('-stream_loop', '-1', '-i', 'music.mp3') }
  $a += @((FcOpt), 'filter.txt', '-map', '[v]', '-map', '[a]', '-t', (& $n $total), '-c:v', 'libx264', '-preset', 'slow', '-crf', '17', '-maxrate', '6500k', '-bufsize', '13000k', '-c:a', 'aac', '-b:a', '128k', '-movflags', '+faststart', 'out.mp4')
  Push-Location $dir
  try { $err = & ffmpeg @a 2>&1; if ($LASTEXITCODE -ne 0) { throw ('ffmpeg: ' + (($err | Out-String).Trim() -replace '\s+', ' ')) } }
  finally { Pop-Location }
  return $total
}

# STILL_1: a picture post turned into a short upright video for TikTok and YouTube.
# The studio sends still = { src, seconds, bg }. The whole card sits inside the frame on the studio's bar colour
# and is zoomed in slowly. Music if sent, silence if not. No words are added: the card already carries them.
function RenderStill($spec, $dir) {
  $sv = $spec.still; $ci = [Globalization.CultureInfo]::InvariantCulture
  $n = { param($v) ([double]$v).ToString('0.###', $ci) }
  try { RevGet $sv.src $null 'image' (Join-Path $dir 'still.bin') } catch { throw 'the picture would not download' }
  $total = [Math]::Max(5, [Math]::Min(20, (Num $sv.seconds 8)))
  $bg = FxHex $sv.bg '000000'
  $frames = [int][Math]::Round($total * 30)
  $g = New-Object System.Text.StringBuilder
  [void]$g.Append("[0:v]scale=2160:3840:force_original_aspect_ratio=decrease,pad=2160:3840:(ow-iw)/2:(oh-ih)/2:color=0x${bg},setsar=1,zoompan=z='1+0.08*on/${frames}':x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':d=1:s=1080x1920:fps=30,format=yuv420p[v];")
  $hasMusic = Test-Path (Join-Path $dir 'music.mp3')
  if ($hasMusic) { $vol = ([Math]::Max(0.1, [Math]::Min(0.5, (Num $spec.music.volume 0.3)))).ToString('0.###', $ci); [void]$g.Append("[1:a]volume=${vol},afade=t=in:d=0.4,afade=t=out:st=$(& $n ($total - 1.2)):d=1.2,atrim=0:$(& $n $total)[a]") }
  else { [void]$g.Append("anullsrc=r=48000:cl=stereo,atrim=0:$(& $n $total)[a]") }
  [IO.File]::WriteAllText((Join-Path $dir 'filter.txt'), $g.ToString(), $utf8)
  $a = @('-y', '-v', 'error', '-loop', '1', '-framerate', '30', '-t', (& $n ($total + 1)), '-i', 'still.bin')
  if ($hasMusic) { $a += @('-stream_loop', '-1', '-i', 'music.mp3') }
  $a += @((FcOpt), 'filter.txt', '-map', '[v]', '-map', '[a]', '-t', (& $n $total), '-c:v', 'libx264', '-preset', 'slow', '-crf', '18', '-maxrate', '6500k', '-bufsize', '13000k', '-c:a', 'aac', '-b:a', '128k', '-movflags', '+faststart', 'out.mp4')
  Push-Location $dir
  try { $err = & ffmpeg @a 2>&1; if ($LASTEXITCODE -ne 0) { throw ('ffmpeg: ' + (($err | Out-String).Trim() -replace '\s+', ' ')) } }
  finally { Pop-Location }
  return $total
}

# REPORT_1: the owner's monthly report as a short upright video of title cards.
# The studio sends cards = { slides: [{ big, small }], bg, ink, acc, secs, brand }, plus voice (her own voice reading the
# report, made with her ElevenLabs key) and music when it has them. With a voice the cards share its length;
# without one each card holds secs (default 6). Nothing is posted.
function RenderCards($spec, $dir) {
  $cv = $spec.cards; $ci = [Globalization.CultureInfo]::InvariantCulture
  $n = { param($v) ([double]$v).ToString('0.###', $ci) }
  $sl = @($cv.slides | Where-Object { $_ -and ((Clean $_.big) -or (Clean $_.small)) } | Select-Object -First 8)
  if ($sl.Count -lt 1) { throw 'the report has no cards' }
  $hasVoice = Test-Path (Join-Path $dir 'voice.bin'); $hasMusic = Test-Path (Join-Path $dir 'music.mp3')
  $vlen = 0.0
  if ($hasVoice) { [void][double]::TryParse(([string](& ffprobe -v error -show_entries format=duration -of csv=p=0 (Join-Path $dir 'voice.bin') | Select-Object -First 1)), [Globalization.NumberStyles]::Float, $ci, [ref]$vlen); if ($vlen -lt 3) { $hasVoice = $false } }
  $per = if ($hasVoice) { ($vlen + 1.2) / $sl.Count } else { [Math]::Max(3, [Math]::Min(10, (Num $cv.secs 6))) }
  $total = [Math]::Min(90, $per * $sl.Count); $per = $total / $sl.Count
  $bg = FxHex $cv.bg '111111'; $ink = FxHex $cv.ink 'FFFFFF'; $acc = FxHex $cv.acc 'F2C14E'
  $A = AssColor $acc; $I = AssColor $ink
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.AppendLine('[Script Info]'); [void]$sb.AppendLine('ScriptType: v4.00+'); [void]$sb.AppendLine('PlayResX: 1080'); [void]$sb.AppendLine('PlayResY: 1920'); [void]$sb.AppendLine('WrapStyle: 2'); [void]$sb.AppendLine('')
  [void]$sb.AppendLine('[V4+ Styles]')
  [void]$sb.AppendLine('Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding')
  [void]$sb.AppendLine(('Style: Huge,Arial,250,{0},{0},&H00000000,&H64000000,-1,0,0,0,100,100,-4,0,1,0,6,5,60,60,0,1' -f $A))
  [void]$sb.AppendLine(('Style: Big,Arial,88,{0},{0},&H00000000,&H64000000,-1,0,0,0,100,100,0,0,1,0,4,5,90,90,0,1' -f $I))
  [void]$sb.AppendLine(('Style: Small,Arial,52,{0},{0},&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,5,120,120,0,1' -f $I))
  [void]$sb.AppendLine(('Style: Foot,Arial,38,{0},{0},&H00000000,&H00000000,-1,0,0,0,100,100,6,0,1,0,0,5,0,0,0,1' -f $I))
  [void]$sb.AppendLine(('Style: Shape,Arial,20,{0},{0},&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,7,0,0,0,1' -f $A))
  [void]$sb.AppendLine(''); [void]$sb.AppendLine('[Events]'); [void]$sb.AppendLine('Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text')
  $end = T ($total + 1)
  # a soft glow of her accent colour behind the words, and a thin line under the top
  [void]$sb.AppendLine(('Dialogue: 0,{0},{1},Shape,,0,0,0,,{{\an7\pos(0,0)\1a&HD4&\blur120\p1}}m 90 860 b 90 580 300 380 540 380 b 780 380 990 580 990 860 b 990 1140 780 1340 540 1340 b 300 1340 90 1140 90 860{{\p0}}' -f (T 0), $end))
  [void]$sb.AppendLine(('Dialogue: 1,{0},{1},Shape,,0,0,0,,{{\an7\pos(0,0)\1a&H40&\p1}}m 470 300 l 610 300 l 610 308 l 470 308{{\p0}}' -f (T 0), $end))
  $brand = Clean $cv.brand; if ($brand.Length -gt 40) { $brand = $brand.Substring(0, 40) }
  if ($brand) { [void]$sb.AppendLine(('Dialogue: 1,{0},{1},Foot,,0,0,0,,{{\1a&H50&\pos(540,1800)}}{2}' -f (T 0), $end, $brand.ToUpper())) }
  for ($i = 0; $i -lt $sl.Count; $i++) {
    $s0 = $i * $per; $s1 = $s0 + $per
    $bigRaw = Clean $sl[$i].big; $num = ''
    if ($bigRaw -match '^([$]?[0-9][0-9,.]*[%+kK]?)\s+(.+)$' -and $Matches[1].Length -le 7) { $num = $Matches[1]; $bigRaw = $Matches[2] }
    $big = (FxWrap $bigRaw 17) -join '\N'; $small = (FxWrap $sl[$i].small 30) -join '\N'
    $yB = if ($num) { 1010 } else { 860 }; $yS = if ($num) { 1260 } else { 1150 }
    if ($num) { [void]$sb.AppendLine(('Dialogue: 3,{0},{1},Huge,,0,0,0,,{{\fad(250,250)\move(540,800,540,760,0,450)}}{2}' -f (T $s0), (T $s1), $num)) }
    if ($big) { [void]$sb.AppendLine(('Dialogue: 3,{0},{1},Big,,0,0,0,,{{\fad(300,250)\move(540,{3},540,{4},80,520)}}{2}' -f (T $s0), (T $s1), $big, ($yB + 40), $yB)) }
    if ($small) { [void]$sb.AppendLine(('Dialogue: 3,{0},{1},Small,,0,0,0,,{{\fad(450,250)\move(540,{3},540,{4},200,650)}}{2}' -f (T ($s0 + 0.1)), (T $s1), $small, ($yS + 30), $yS)) }
    # progress dots: this card's dot is wider and in her accent colour
    $x0 = 540 - ($sl.Count - 1) * 22
    for ($j = 0; $j -lt $sl.Count; $j++) {
      $cx = $x0 + $j * 44
      if ($j -eq $i) { $d = "m $($cx - 16) 1640 l $($cx + 16) 1640 l $($cx + 16) 1652 l $($cx - 16) 1652"; $al = '&H00&'; $col = $A } else { $d = "m $($cx - 6) 1640 l $($cx + 6) 1640 l $($cx + 6) 1652 l $($cx - 6) 1652"; $al = '&H70&'; $col = $I }
      [void]$sb.AppendLine(('Dialogue: 2,{0},{1},Shape,,0,0,0,,{{\an7\pos(0,0)\1c{2}\1a{3}\p1}}{4}{{\p0}}' -f (T $s0), (T $s1), $col, $al, $d))
    }
  }
  [IO.File]::WriteAllText((Join-Path $dir 'cards.ass'), $sb.ToString(), $utf8)
  $fonts = $(if ($isWin) { ":fontsdir='C\:/Windows/Fonts'" } else { '' })
  $g = New-Object System.Text.StringBuilder
  [void]$g.Append("color=c=0x${bg}:s=1080x1920:r=30:d=$(& $n ($total + 0.5)),vignette=angle=0.55,ass=cards.ass${fonts},format=yuv420p[v];")
  $ins = @(); $k = 0
  if ($hasVoice) { $ins += @('-i', 'voice.bin'); $vi = $k; $k++ }
  if ($hasMusic) { $ins += @('-stream_loop', '-1', '-i', 'music.mp3'); $mi = $k; $k++ }
  $fade = "afade=t=out:st=$(& $n ($total - 1.2)):d=1.2,atrim=0:$(& $n $total)"
  if ($hasVoice -and $hasMusic) { [void]$g.Append("[${vi}:a]adelay=400|400,apad[vo];[${mi}:a]volume=0.10[mu];[vo][mu]amix=inputs=2:duration=first:normalize=0,${fade}[a]") }
  elseif ($hasVoice) { [void]$g.Append("[${vi}:a]adelay=400|400,apad,${fade}[a]") }
  elseif ($hasMusic) { [void]$g.Append("[${mi}:a]volume=0.3,afade=t=in:d=0.4,${fade}[a]") }
  else { [void]$g.Append("anullsrc=r=48000:cl=stereo,atrim=0:$(& $n $total)[a]") }
  [IO.File]::WriteAllText((Join-Path $dir 'filter.txt'), $g.ToString(), $utf8)
  $a = @('-y', '-v', 'error') + $ins + @((FcOpt), 'filter.txt', '-map', '[v]', '-map', '[a]', '-t', (& $n $total), '-c:v', 'libx264', '-preset', 'medium', '-crf', '19', '-c:a', 'aac', '-b:a', '128k', '-movflags', '+faststart', 'out.mp4')
  Push-Location $dir
  try { $err = & ffmpeg @a 2>&1; if ($LASTEXITCODE -ne 0) { throw ('ffmpeg: ' + (($err | Out-String).Trim() -replace '\s+', ' ')) } }
  finally { Pop-Location }
  return $total
}

# SEE_1: a sheet of frames taken evenly across a whole video, so the studio's robots can see its pace, every title
# and the ending. The studio sends sheet = { src, n, cols, w } and gets one JPEG back. Nothing is changed on any video.
function RenderSheet($spec, $dir) {
  $sv = $spec.sheet; $ci = [Globalization.CultureInfo]::InvariantCulture
  $srcFile = if (Test-Path -LiteralPath ([string]$sv.src)) { [string]$sv.src } else { GetSrc $sv.src }
  $len = 0.0; [void][double]::TryParse(([string](& ffprobe -v error -show_entries format=duration -of csv=p=0 $srcFile | Select-Object -First 1)), [Globalization.NumberStyles]::Float, $ci, [ref]$len)
  if ($len -le 0.5) { throw 'the video would not open' }
  $n = [int](Num $sv.n 12); if ($n -lt 4) { $n = 4 }; if ($n -gt 16) { $n = 16 }
  $cols = [int](Num $sv.cols 4); if ($cols -lt 2) { $cols = 4 }; $w = [int](Num $sv.w 270); if ($w -lt 120 -or $w -gt 480) { $w = 270 }
  $rows = [int][Math]::Ceiling($n / $cols)
  for ($i = 0; $i -lt $n; $i++) {
    $t = 0.1 + ($len - 0.4) * $i / ($n - 1); if ($t -lt 0) { $t = 0 }
    $f = Join-Path $dir ('f{0:00}.jpg' -f $i)
    $err = & ffmpeg -y -v error -ss $t.ToString('0.000', $ci) -i $srcFile -frames:v 1 -vf "scale=${w}:-2" -q:v 3 $f 2>&1
    if (-not (Test-Path $f)) { $err = & ffmpeg -y -v error -sseof -0.6 -i $srcFile -frames:v 1 -vf "scale=${w}:-2" -q:v 3 $f 2>&1 }
    if (-not (Test-Path $f)) { throw ("frame $i would not come out: " + (($err | Out-String).Trim() -replace '\s+', ' ')) }
  }
  $out = Join-Path $dir 'sheet.jpg'
  $err = & ffmpeg -y -v error -start_number 0 -i (Join-Path $dir 'f%02d.jpg') -vf "tile=${cols}x${rows}:padding=6:margin=6:color=white" -frames:v 1 -q:v 3 $out 2>&1
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path $out)) { throw ('the frame sheet would not come out: ' + (($err | Out-String).Trim() -replace '\s+', ' ')) }
  return $len
}

# FIND_2: two finishing touches the owner took on the Get found sheet. They are laid over the finished video.
#   share = one line shown over the last seconds ("Send this to someone who needs it").
#   loop  = the last half second melts into the opening picture and the sound eases out, so when the
#           video starts again there is no hard cut. The opening words are never touched.
function FoundPass($spec, $dir, $total) {
  $f = if ($spec.PSObject.Properties['found']) { $spec.found } else { $null }
  if (-not $f) { return $total }
  $share = if ($f.PSObject.Properties['share']) { Clean $f.share } else { '' }
  if ($share.Length -gt 80) { $share = $share.Substring(0, 80) }
  $loop = [bool]($f.PSObject.Properties['loop'] -and $f.loop -and ($total -ge 6))
  if (-not $share -and -not $loop) { return $total }
  $ci = [Globalization.CultureInfo]::InvariantCulture; $n = { param($v) ([double]$v).ToString('0.###', $ci) }
  $x = 0.5; $fonts = $(if ($isWin) { ":fontsdir='C\:/Windows/Fonts'" } else { '' })
  $g = New-Object System.Text.StringBuilder; $cur = '0:v'
  if ($share) {
    $e = if ($loop) { $total - $x } else { $total }; $s = [Math]::Max(0, $e - 2.8)
    $lines = @(FxWrap $share 26 | Select-Object -First 2)
    $ass = @('[Script Info]', 'ScriptType: v4.00+', 'PlayResX: 1080', 'PlayResY: 1920', 'WrapStyle: 0', 'ScaledBorderAndShadow: yes', '', '[V4+ Styles]',
      'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding',
      ('Style: Sh,' + $FONT.box + ',56,&H00FFFFFF,&H00FFFFFF,&H3C000000,&H3C000000,0,0,0,0,100,100,0,0,3,16,0,8,80,80,250,1'), '', '[Events]', 'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text',
      ('Dialogue: 9,{0},{1},Sh,,0,0,0,,{{\fad(250,200)}}{2}' -f (T $s), (T $e), ($lines -join '\N')))
    [IO.File]::WriteAllText((Join-Path $dir 'found.ass'), ($ass -join "`n"), $utf8)
    [void]$g.Append("[$cur]ass=found.ass${fonts}[sv];"); $cur = 'sv'
  }
  if ($loop) {
    [void]$g.Append("[0:v]trim=end_frame=1,loop=loop=-1:size=1:start=0,trim=duration=$(& $n $x),setpts=PTS-STARTPTS,format=yuva420p,fade=t=in:st=0:d=$(& $n $x):alpha=1,setpts=PTS+$(& $n ($total - $x))/TB[ff];[$cur][ff]overlay=eof_action=pass[lv];"); $cur = 'lv'
    [void]$g.Append("[0:a]afade=t=out:st=$(& $n ($total - 0.3)):d=0.3[a];")
  } else { [void]$g.Append('[0:a]anull[a];') }
  [void]$g.Append("[$cur]format=yuv420p[v]")
  [IO.File]::WriteAllText((Join-Path $dir 'found.txt'), $g.ToString(), $utf8)
  $a = @('-y', '-v', 'error', '-i', 'out.mp4', (FcOpt), 'found.txt', '-map', '[v]', '-map', '[a]', '-t', (& $n $total), '-c:v', 'libx264', '-preset', 'slow', '-crf', '17', '-maxrate', '6500k', '-bufsize', '13000k', '-c:a', 'aac', '-b:a', '128k', '-movflags', '+faststart', 'found.mp4')
  Push-Location $dir
  try { $err = (& ffmpeg @a 2>&1 | Out-String) }
  finally { Pop-Location }
  $made = Join-Path $dir 'found.mp4'
  if (-not (Test-Path $made) -or (Get-Item $made).Length -lt 50000) { Say ('  the share line / loop ending was skipped: ' + (([string]$err) -replace '\s+', ' ')); return $total }
  if ((Get-Item $made).Length -gt 44MB) { Say '  the share line / loop ending was skipped: the file would be too big to post'; Remove-Item $made -Force; return $total }
  Move-Item $made (Join-Path $dir 'out.mp4') -Force
  Say ('  get found: ' + $(if ($share) { 'share line' } else { '' }) + $(if ($share -and $loop) { ' + ' } else { '' }) + $(if ($loop) { 'loop ending' } else { '' }))
  return $total
}
# PLAY_1 (2026-12-27): a preview copy any browser can play, for an owner video a desktop browser cannot draw
# (HEVC, 10-bit or HDR, as iPhones film). Display only: the copy is small (720 across), upright, 8-bit H.264 with
# its colours brought down from HDR so it is not washed out or green. The original is never touched and stays
# what every edit is cut from. A video a browser can already play gets no copy at all.
function PlayInfo($f) {
  $j = (& ffprobe -v error -select_streams v:0 -show_entries 'stream=codec_name,profile,pix_fmt,color_transfer:format=duration' -of json $f 2>$null | Out-String) | ConvertFrom-Json
  $s = @($j.streams)[0]; if (-not $s) { throw 'the video has no picture' }
  $why = @(); if ([string]$s.codec_name -ne 'h264') { $why += [string]$s.codec_name }
  if (([string]$s.pix_fmt) -match '10|12' -or ([string]$s.profile) -match '10') { $why += '10-bit' }
  $hdr = @('arib-std-b67', 'smpte2084') -contains [string]$s.color_transfer; if ($hdr) { $why += 'HDR' }
  $len = 0.0; [void][double]::TryParse([string]$j.format.duration, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$len)
  return @{ ok = ($why.Count -eq 0); why = ($why -join ', '); hdr = $hdr; len = $len }
}
function RenderPlay($srcFile, $dir) {
  $info = PlayInfo $srcFile
  if ($info.ok) { return @{ plays = $true; len = $info.len; why = '' } }
  $out = Join-Path $dir 'play.mp4'; $fit = "scale='if(gt(iw,ih),-2,720)':'if(gt(iw,ih),720,-2)'"
  $tone = 'zscale=t=linear:npl=203,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p,'
  $enc = @('-c:v', 'libx264', '-preset', 'veryfast', '-crf', '24', '-profile:v', 'high', '-level', '4.1', '-pix_fmt', 'yuv420p', '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709', '-c:a', 'aac', '-b:a', '128k', '-ac', '2', '-movflags', '+faststart', $out)
  $err = ''
  if ($info.hdr) { $err = (& ffmpeg -y -v error -i $srcFile -vf ($tone + $fit) @enc 2>&1 | Out-String) }
  if (-not (Test-Path $out) -or (Get-Item $out).Length -lt 20000) {
    if ($info.hdr) { Say ('  no tone mapping on this machine, plain colours instead: ' + (($err -replace '\s+', ' ').Trim())) }
    $err = (& ffmpeg -y -v error -i $srcFile -vf ($fit + ',format=yuv420p') @enc 2>&1 | Out-String)
  }
  if (-not (Test-Path $out) -or (Get-Item $out).Length -lt 20000) { throw ('the preview copy would not come out: ' + (($err -replace '\s+', ' ').Trim())) }
  $o = PlayInfo $out
  if (-not $o.ok) { throw ('the preview copy is still not playable: ' + $o.why) }
  if ([Math]::Abs($o.len - $info.len) -gt 1.0) { throw ("the preview copy is {0:0.0} s, the original {1:0.0} s" -f $o.len, $info.len) }
  return @{ plays = $false; len = $o.len; why = $info.why; out = $out }
}
if ($PlayTest) {
  # test on this machine only: make the preview copy of one local video, contact no studio
  $dir = Join-Path $work 'play-test'; if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }; New-Item -ItemType Directory -Force $dir | Out-Null
  $r = RenderPlay $PlayTest $dir
  if ($r.plays) { Say ("play test: already plays in any browser ({0:0.0} s), no copy made" -f $r.len); return }
  Copy-Item $r.out (Join-Path $root 'play-test-out.mp4') -Force
  Say ("play test: copy made ({0}), {1:0.0} s, {2:0.0} MB" -f $r.why, $r.len, ((Get-Item (Join-Path $root 'play-test-out.mp4')).Length / 1MB))
  return
}
if ($FoundTest) {
  # test on this machine only: lay the share line and loop ending over one finished video, contact no studio
  $dir = Join-Path $work 'found-test'
  if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
  New-Item -ItemType Directory -Force $dir | Out-Null
  Copy-Item -LiteralPath $FoundTest (Join-Path $dir 'out.mp4')
  $len = 0.0; [void][double]::TryParse(([string](& ffprobe -v error -show_entries format=duration -of csv=p=0 (Join-Path $dir 'out.mp4') | Select-Object -First 1)), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$len)
  $sp = [pscustomobject]@{ found = [pscustomobject]@{ share = $FoundShare; loop = [bool]$FoundLoop } }
  [void](FoundPass $sp $dir $len)
  Copy-Item (Join-Path $dir 'out.mp4') (Join-Path $root 'found-test-out.mp4') -Force
  Say ("found test done: {0:0.0} s in, file {1:0.0} MB" -f $len, ((Get-Item (Join-Path $root 'found-test-out.mp4')).Length / 1MB))
  return
}
# FILM_1 (2026-12-30): a short film from many photos and videos, in the order the owner chose. The studio sends
# film = { title, sub, color, ink, cream, items[{k: v|p|slot, role, url, start, len, sound, words[[s,e,w]]}], end{logo{b64,type}, name, lines[]} }.
# Each piece becomes one 1080x1920 stretch (videos trimmed, HDR toned when the machine can, photos with a gentle push-in,
# wide photos framed whole in her colour); talking clips keep their sound and get captions from the words the studio kept;
# then her logo and closing line. Labels, title and captions are drawn once over the whole film.
function FilmGet($u, $out) {
  if ($SpecFile -and ([string]$u) -notmatch '^https?:' -and (Test-Path -LiteralPath ([string]$u))) { Copy-Item -LiteralPath ([string]$u) $out -Force; return }
  & $curl -s -L --max-time 1200 -o $out (DriveUrl $u)
}
function FilmProbe($f) {
  $o = @{ w = 0; h = 0; tr = ''; len = 0.0; audio = $false; rot = 0 }
  $v = (& ffprobe -v error -select_streams v:0 -show_entries stream=width,height,color_transfer:stream_side_data=rotation -of default=nw=1 $f 2>$null) -join "`n"
  $m = [regex]::Match($v, 'width=(\d+)'); if ($m.Success) { $o.w = [int]$m.Groups[1].Value }
  $m = [regex]::Match($v, 'height=(\d+)'); if ($m.Success) { $o.h = [int]$m.Groups[1].Value }
  $m = [regex]::Match($v, 'color_transfer=(\S+)'); if ($m.Success) { $o.tr = $m.Groups[1].Value }
  $m = [regex]::Match($v, 'rotation=(-?\d+)'); if ($m.Success) { $o.rot = [int]$m.Groups[1].Value }
  if ([Math]::Abs($o.rot) -eq 90 -or [Math]::Abs($o.rot) -eq 270) { $t = $o.w; $o.w = $o.h; $o.h = $t }
  $d = [string](& ffprobe -v error -show_entries format=duration -of csv=p=0 $f 2>$null | Select-Object -First 1); $x = 0.0
  if ([double]::TryParse($d, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$x)) { $o.len = $x }
  $a = (& ffprobe -v error -select_streams a -show_entries stream=index -of csv=p=0 $f 2>$null) -join ''; $o.audio = [bool]($a.Trim())
  return $o
}
# a phone photo's turn flag (EXIF orientation): ffmpeg does not turn still pictures by it, so the film reads it here
function FilmOrient($f) {
  try {
    $fs = [IO.File]::OpenRead($f); $b = New-Object byte[] 131072; $n = $fs.Read($b, 0, $b.Length); $fs.Close()
    if ($n -lt 12 -or $b[0] -ne 0xFF -or $b[1] -ne 0xD8) { return 1 }
    for ($i = 2; $i -lt $n - 12; $i++) {
      if ($b[$i] -eq 0x45 -and $b[$i + 1] -eq 0x78 -and $b[$i + 2] -eq 0x69 -and $b[$i + 3] -eq 0x66 -and $b[$i + 4] -eq 0 -and $b[$i + 5] -eq 0) {
        $t = $i + 6; $le = ($b[$t] -eq 0x49)
        $u16 = { param($o) if ($le) { [int]$b[$o] + 256 * [int]$b[$o + 1] } else { 256 * [int]$b[$o] + [int]$b[$o + 1] } }
        $u32 = { param($o) if ($le) { [int64]$b[$o] + 256 * [int64]$b[$o + 1] + 65536 * [int64]$b[$o + 2] + 16777216 * [int64]$b[$o + 3] } else { 16777216 * [int64]$b[$o] + 65536 * [int64]$b[$o + 1] + 256 * [int64]$b[$o + 2] + [int64]$b[$o + 3] } }
        $ifd = $t + [int](& $u32 ($t + 4)); if ($ifd + 2 -ge $n) { return 1 }
        $cnt = & $u16 $ifd
        for ($k = 0; $k -lt $cnt; $k++) { $e = $ifd + 2 + 12 * $k; if ($e + 12 -ge $n) { break }; if ((& $u16 $e) -eq 0x0112) { $v = & $u16 ($e + 8); if ($v -ge 1 -and $v -le 8) { return $v }; return 1 } }
        return 1
      }
    }
  } catch {}
  return 1
}
function FilmHex($h, $d) { $x = ([string]$h).TrimStart('#'); if ($x -notmatch '^[0-9A-Fa-f]{6}$') { $x = $d }; return $x.ToUpper() }
function FilmAssC($hex, $alpha) { $h = FilmHex $hex 'FFFFFF'; return ('&H' + $alpha + $h.Substring(4, 2) + $h.Substring(2, 2) + $h.Substring(0, 2)).ToUpper() }
function FilmEsc($t) { return ((Clean $t) -replace '\r?\n', '\N') }
function RenderFilm($spec, $dir) {
  $F = $spec.film; $W = 1080; $H = 1920; $FPS = 30
  $gold = FilmHex $F.color 'D8B878'; $ink = FilmHex $F.ink '111111'; $cream = FilmHex $F.cream 'FAF4E8'
  $hasZ = [bool](((& ffmpeg -hide_banner -filters 2>$null) -join "`n") -match '\szscale\s')
  $ci = [Globalization.CultureInfo]::InvariantCulture
  $segs = @(); $tl = @(); $t = 0.0; $i = 0
  foreach ($it in @($F.items)) {
    $seg = Join-Path $dir ("seg{0:D2}.mp4" -f $i); $len = [Math]::Max(0.8, (Num $it.len 2.0)); $role = [string]$it.role
    $aIn = @('-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=stereo'); $aMap = '1:a'
    if ([string]$it.k -eq 'slot') {
      & ffmpeg -y -v error -f lavfi -i ("color=c=0x{0}:s={1}x{2}:r={3}" -f $ink, $W, $H, $FPS) @aIn -t $len -map 0:v -map $aMap -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p -c:a aac -ar 48000 -ac 2 $seg 2>&1 | Out-Null
    } else {
      $src = Join-Path $dir ("in{0:D2}.bin" -f $i); FilmGet $it.url $src
      if (-not (Test-Path $src) -or (Get-Item $src).Length -lt 2000) { throw ("piece {0} would not download" -f ($i + 1)) }
      $p = FilmProbe $src
      $turn = ''
      if ([string]$it.k -eq 'p') { $o = FilmOrient $src; if ($o -eq 6) { $turn = 'transpose=1,' } elseif ($o -eq 8) { $turn = 'transpose=2,' } elseif ($o -eq 3) { $turn = 'hflip,vflip,' }; if ($o -eq 6 -or $o -eq 8) { $tw = $p.w; $p.w = $p.h; $p.h = $tw } }
      if ([string]$it.k -eq 'v') {
        $st = [Math]::Max(0, [double](Num $it.start 0)); if ($p.len -gt 0 -and $st -ge $p.len - 0.5) { $st = 0 }
        if ($p.len -gt 0) { $len = [Math]::Min($len, $p.len - $st - 0.05) }
        $tone = ''; if ($hasZ -and $p.tr -match 'smpte2084|arib-std-b67') { $tone = 'zscale=t=linear:npl=203,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p,' }
        $vf = "${tone}scale=${W}:${H}:force_original_aspect_ratio=increase,crop=${W}:${H},fps=${FPS},setsar=1,format=yuv420p"
        if ($it.sound -and $p.audio) { $aIn = @(); $aMap = '0:a:0' }
        $ss = $st.ToString('0.###', $ci); $ll = $len.ToString('0.###', $ci)
        & ffmpeg -y -v error -ss $ss -t $ll -i $src @aIn -t $ll -vf $vf -map 0:v:0 -map $aMap -af 'aresample=48000,aformat=channel_layouts=stereo' -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p -c:a aac -ar 48000 -ac 2 $seg 2>&1 | Out-Null
      } else {
        $n = [int][Math]::Round($len * $FPS); $BW = [int]($W * 1.2); $BH = [int]($H * 1.2)
        # framed whole in her colour: a small picture (it would blur if blown up) or a wide After picture (the whole look shows);
        # every other picture fills the screen
        $wide = ($p.w -gt 0 -and $p.w -gt $p.h * 1.05 -and ($role -eq 'after' -or [Math]::Max($p.w, $p.h) -lt 1300))
        if ($p.w -gt 0 -and [Math]::Max($p.w, $p.h) -lt 900) { $wide = $true }
        $last = ($role -eq 'after' -and $i -eq @($F.items).Count - 1)
        $z1 = if ($role -eq 'after' -and -not $wide) { 1.10 } else { 1.08 }
        if ($wide) {
          $fw = [int]([Math]::Floor($BW * 0.84 / 2) * 2); $fh = [int]([Math]::Floor($fw * $p.h / [Math]::Max(1, $p.w) / 2) * 2); $fx = [int](($BW - $fw) / 2); $fy = [int](($BH - $fh) / 2 - 48)
          $fc = "color=c=0x${ink}:s=${BW}x${BH}[bg];[0:v]${turn}scale=${fw}:${fh},setsar=1[fg];[bg][fg]overlay=${fx}:${fy},drawbox=x=$($fx - 10):y=$($fy - 10):w=$($fw + 20):h=$($fh + 20):color=0x${gold}:t=4[c]"
        } else {
          $fc = "[0:v]${turn}scale=${BW}:${BH}:force_original_aspect_ratio=increase,crop=${BW}:${BH},setsar=1[c]"
        }
        $zp = "zoompan=z='1+(" + ($z1 - 1).ToString('0.###', $ci) + ")*on/$n':x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':d=${n}:s=${W}x${H}:fps=${FPS}"
        $fc += ";[c]${zp},format=yuv420p[v]"
        & ffmpeg -y -v error -noautorotate -i $src @aIn -filter_complex $fc -map '[v]' -map $aMap -frames:v $n -t ($len.ToString('0.###', $ci)) -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p -c:a aac -ar 48000 -ac 2 $seg 2>&1 | Out-Null
      }
    }
    if (-not (Test-Path $seg) -or (Get-Item $seg).Length -lt 1000) { throw ("piece {0} could not be made" -f ($i + 1)) }
    $sl = (FilmProbe $seg).len; if ($sl -le 0) { $sl = $len }
    $tl += [pscustomobject]@{ s = $t; e = $t + $sl; role = $role; k = [string]$it.k; words = @($it.words) }
    $segs += $seg; $t += $sl; $i++
  }
  # the end card: her logo on ink, the closing line drawn with the captions below
  $endLen = 3.0; $endSeg = Join-Path $dir 'seg99.mp4'; $logo = $null
  if ($F.end -and $F.end.logo -and $F.end.logo.b64) { $logo = Join-Path $dir 'logo.img'; [IO.File]::WriteAllBytes($logo, [Convert]::FromBase64String([string]$F.end.logo.b64)) }
  if ($logo) { & ffmpeg -y -v error -f lavfi -i ("color=c=0x{0}:s={1}x{2}:r={3}" -f $ink, $W, $H, $FPS) -i $logo -f lavfi -i 'anullsrc=r=48000:cl=stereo' -filter_complex "[1:v]scale=900:-2[lg];[0:v][lg]overlay=(W-w)/2:820-h/2,format=yuv420p[v]" -map '[v]' -map 2:a -t $endLen -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p -c:a aac -ar 48000 -ac 2 $endSeg 2>&1 | Out-Null }
  else { & ffmpeg -y -v error -f lavfi -i ("color=c=0x{0}:s={1}x{2}:r={3}" -f $ink, $W, $H, $FPS) -f lavfi -i 'anullsrc=r=48000:cl=stereo' -map 0:v -map 1:a -t $endLen -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p -c:a aac -ar 48000 -ac 2 $endSeg 2>&1 | Out-Null }
  $endAt = $t; $segs += $endSeg; $t += $endLen
  $lst = Join-Path $dir 'film-list.txt'; [IO.File]::WriteAllText($lst, (($segs | ForEach-Object { "file '" + ($_ -replace '\\', '/') + "'" }) -join "`n"), $utf8)
  $joined = Join-Path $dir 'joined.mp4'
  & ffmpeg -y -v error -f concat -safe 0 -i $lst -c copy $joined 2>&1 | Out-Null
  if (-not (Test-Path $joined)) { throw 'the pieces would not join' }
  # one subtitle file for the whole film: title, labels, captions, the slot card and the end card
  $serif = $FONT.serif; $ib = FilmAssC $ink '38'; $ic = FilmAssC $ink '50'
  $L = @('[Script Info]', 'ScriptType: v4.00+', "PlayResX: $W", "PlayResY: $H", 'WrapStyle: 0', 'ScaledBorderAndShadow: yes', '', '[V4+ Styles]',
    'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding',
    ('Style: Tag,' + $serif + ',80,' + (FilmAssC $gold '00') + ',' + (FilmAssC $gold '00') + ',' + $ib + ',' + $ib + ',1,0,0,0,100,100,2,0,3,22,0,8,60,60,250,1'),
    ('Style: Sub,' + $serif + ',54,' + (FilmAssC $gold '00') + ',' + (FilmAssC $gold '00') + ',' + $ib + ',' + $ib + ',0,0,0,0,100,100,1,0,3,14,0,8,60,60,372,1'),
    ('Style: Cap,' + $serif + ',60,' + (FilmAssC $cream '00') + ',' + (FilmAssC $cream '00') + ',' + $ic + ',' + $ic + ',0,1,0,0,100,100,0,0,3,20,0,2,90,90,430,1'),
    ('Style: Card,' + $serif + ',84,' + (FilmAssC $gold '00') + ',' + (FilmAssC $gold '00') + ',&H00000000,&H00000000,1,0,0,0,100,100,0,0,1,0,0,5,80,80,0,1'),
    ('Style: Small,' + $serif + ',48,' + (FilmAssC $gold '00') + ',' + (FilmAssC $gold '00') + ',&H00000000,&H00000000,0,1,0,0,100,100,0,0,1,0,0,5,80,80,0,1'),
    '', '[Events]', 'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text')
  $ev = New-Object System.Collections.Generic.List[string]
  $D = { param($s, $e, $st, $txt) $ev.Add(('Dialogue: 0,{0},{1},{2},,0,0,0,,{3}' -f (T $s), (T $e), $st, $txt)) }
  $NAME0 = @{ before = 1; during = 1; after = 1 }
  $title = (FilmEsc $F.title).ToUpper(); $sub = FilmEsc $F.sub; $tEnd = 2.6; if ($tl.Count -and $NAME0.ContainsKey($tl[0].role)) { $tEnd = [Math]::Min(2.2, ($tl[0].e - $tl[0].s) * 0.55) } elseif ($tl.Count) { $tEnd = [Math]::Min(2.6, $tl[0].e) }
  if ($title) { & $D 0 $tEnd 'Tag' $title; if ($sub) { & $D 0 $tEnd 'Sub' $sub } }
  # Before / During / After over each run of pieces with the same label (talking clips and slots carry none)
  $NAME = @{ before = 'BEFORE'; during = 'DURING'; after = 'AFTER' }; $k = 0
  while ($k -lt $tl.Count) {
    $r = $tl[$k].role; $j = $k; while ($j + 1 -lt $tl.Count -and $tl[$j + 1].role -eq $r) { $j++ }
    if ($NAME.ContainsKey($r)) { $s0 = $tl[$k].s; if ($k -eq 0 -and $title) { $s0 = $tEnd }; if ($tl[$j].e - $s0 -gt 0.4) { & $D $s0 $tl[$j].e 'Tag' $NAME[$r] } }
    $k = $j + 1
  }
  # captions: her own words, a short line at a time, filler words left out
  foreach ($x in $tl) {
    if ($x.k -eq 'slot') { & $D $x.s $x.e 'Card' '{\pos(540,880)}Your clip goes here'; & $D $x.s $x.e 'Small' '{\pos(540,1040)}first cut: add it, then make the film again'; continue }
    $ws = @(); foreach ($w in $x.words) { if ($null -ne $w -and @($w).Count -ge 3) { $tx = [string]$w[2]; if ($tx -match '^(?i)(um+|uh+|erm|hmm+)[,.]?$') { continue }; $ws += [pscustomobject]@{ s = [double]$w[0]; e = [double]$w[1]; w = $tx } } }
    $grp = @(); $cur = @()
    foreach ($w in $ws) { $cur += $w; if ($cur.Count -ge 8 -or ($w.w -match '[.?!]$' -and $cur.Count -ge 2) -or ($w.w -match ',$' -and $cur.Count -ge 4)) { $grp += , @($cur); $cur = @() } }
    if ($cur.Count) { if ($grp.Count -and $cur.Count -le 2 -and @($grp[-1]).Count + $cur.Count -le 10) { $grp[-1] = @($grp[-1]) + $cur } else { $grp += , @($cur) } }
    for ($g = 0; $g -lt $grp.Count; $g++) {
      $a = $grp[$g]; $gs = $x.s + $a[0].s; $ge = $x.s + $a[-1].e + 0.15
      if ($g + 1 -lt $grp.Count) { $nx = $x.s + $grp[$g + 1][0].s; if ($nx - $ge -lt 0.5) { $ge = $nx - 0.02 } }
      $ge = [Math]::Min($ge, $x.e); $txt = (FilmEsc (($a | ForEach-Object { $_.w }) -join ' ')); $newS = ($g -eq 0 -or ([string]$grp[$g - 1][-1].w) -match '[.?!]$'); if ($txt -and $newS) { $txt = $txt.Substring(0, 1).ToUpper() + $txt.Substring(1) }
      if ($ge - $gs -gt 0.2 -and $txt) { & $D $gs $ge 'Cap' $txt }
    }
  }
  $lines = @($F.end.lines | Where-Object { $_ }); $yy = if ($logo) { 1180 } else { 860 }
  if (-not $logo -and $F.end.name) { & $D $endAt $t 'Card' ('{\pos(540,760)}' + (FilmEsc $F.end.name)) }
  foreach ($ln in $lines) { & $D $endAt $t 'Card' ('{\pos(540,' + $yy + ')}' + (FilmEsc $ln)); $yy += 120 }
  $assPath = Join-Path $dir 'film.ass'; [IO.File]::WriteAllText($assPath, (($L + $ev) -join "`n") + "`n", $utf8)
  $fonts = $(if ($isWin) { ":fontsdir='C\:/Windows/Fonts'" } else { '' })
  $out = Join-Path $dir 'out.mp4'; Push-Location $dir
  try { & ffmpeg -y -v error -i 'joined.mp4' -vf ("ass=film.ass" + $fonts) -af 'highpass=f=80,loudnorm=I=-15:TP=-1.5:LRA=9' -c:v libx264 -preset medium -crf 19 -pix_fmt yuv420p -c:a aac -b:a 160k -ar 48000 -movflags +faststart 'out.mp4' 2>&1 | Out-Null }
  finally { Pop-Location }
  if (-not (Test-Path $out) -or (Get-Item $out).Length -lt 100000) { throw 'the film would not finish' }
  return $t
}
if ($ToolsOnly) { Tools; return }
if ($SpecFile) {
  # test on this machine only: render one job from a saved spec, contact no studio
  $spec = Get-Content $SpecFile -Raw -Encoding UTF8 | ConvertFrom-Json; Tools
  $dir = Join-Path $work 'spec-test'
  if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
  New-Item -ItemType Directory -Force $dir | Out-Null
  if ($spec.PSObject.Properties['film'] -and $spec.film) {
    $total = RenderFilm $spec $dir
    Copy-Item (Join-Path $dir 'out.mp4') (Join-Path $root 'spec-test-out.mp4') -Force
    Copy-Item (Join-Path $dir 'film.ass') (Join-Path $root 'spec-test.ass') -Force
    Say ("film test done: {0:0.0} s, file {1:0.0} MB" -f $total, ((Get-Item (Join-Path $root 'spec-test-out.mp4')).Length / 1MB))
    return
  }
  if ($spec.PSObject.Properties['reveal'] -and $spec.reveal) {
    if ($spec.music -and $spec.music.src -and (Test-Path -LiteralPath ([string]$spec.music.src))) { Copy-Item -LiteralPath ([string]$spec.music.src) (Join-Path $dir 'music.mp3') }
    $total = RenderReveal $spec $dir
    Copy-Item (Join-Path $dir 'out.mp4') (Join-Path $root 'spec-test-out.mp4') -Force
    Say ("reveal test done: {0:0.0} s, file {1:0.0} MB" -f $total, ((Get-Item (Join-Path $root 'spec-test-out.mp4')).Length / 1MB))
    return
  }
  if ($spec.PSObject.Properties['sheet'] -and $spec.sheet) {
    $slen = RenderSheet $spec $dir
    Copy-Item (Join-Path $dir 'sheet.jpg') (Join-Path $root 'spec-test-sheet.jpg') -Force
    Say ("frame sheet test done: {0:0.0} s video, {1:0} KB" -f $slen, ((Get-Item (Join-Path $root 'spec-test-sheet.jpg')).Length / 1KB))
    return
  }
  if ($spec.PSObject.Properties['cards'] -and $spec.cards) {
    if ($spec.music -and $spec.music.src -and (Test-Path -LiteralPath ([string]$spec.music.src))) { Copy-Item -LiteralPath ([string]$spec.music.src) (Join-Path $dir 'music.mp3') }
    if ($spec.voice -and (Test-Path -LiteralPath ([string]$spec.voice))) { Copy-Item -LiteralPath ([string]$spec.voice) (Join-Path $dir 'voice.bin') }
    $total = RenderCards $spec $dir
    Copy-Item (Join-Path $dir 'out.mp4') (Join-Path $root 'spec-test-out.mp4') -Force
    Say ("report cards test done: {0:0.0} s, file {1:0.00} MB" -f $total, ((Get-Item (Join-Path $root 'spec-test-out.mp4')).Length / 1MB))
    return
  }
  if ($spec.PSObject.Properties['still'] -and $spec.still) {
    if ($spec.music -and $spec.music.src -and (Test-Path -LiteralPath ([string]$spec.music.src))) { Copy-Item -LiteralPath ([string]$spec.music.src) (Join-Path $dir 'music.mp3') }
    $total = RenderStill $spec $dir
    Copy-Item (Join-Path $dir 'out.mp4') (Join-Path $root 'spec-test-out.mp4') -Force
    Say ("picture video test done: {0:0.0} s, file {1:0.00} MB" -f $total, ((Get-Item (Join-Path $root 'spec-test-out.mp4')).Length / 1MB))
    return
  }
  if (Test-Path -LiteralPath ([string]$spec.src)) { Copy-Item -LiteralPath ([string]$spec.src) (Join-Path $dir 'src.bin') } else { & $curl -s -L --max-time 900 -o (Join-Path $dir 'src.bin') (DriveUrl $spec.src) }
  if ($spec.music -and $spec.music.src) { if (Test-Path -LiteralPath ([string]$spec.music.src)) { Copy-Item -LiteralPath ([string]$spec.music.src) (Join-Path $dir 'music.mp3') } else { & $curl -s -L --max-time 300 -o (Join-Path $dir 'music.mp3') (DriveUrl $spec.music.src) } }
  if ($spec.voice) { if (Test-Path -LiteralPath ([string]$spec.voice)) { Copy-Item -LiteralPath ([string]$spec.voice) (Join-Path $dir 'voice.bin') } else { & $curl -s -L --max-time 900 -o (Join-Path $dir 'voice.bin') (DriveUrl $spec.voice) } }
  $total = Render $spec $dir 0
  Copy-Item (Join-Path $dir 'out.mp4') (Join-Path $root 'spec-test-out.mp4') -Force
  Copy-Item (Join-Path $dir 'job.ass') (Join-Path $root 'spec-test.ass') -Force
  Say ("spec test done: wanted {0:0.0} s, file {1:0.0} MB" -f $total, ((Get-Item (Join-Path $root 'spec-test-out.mp4')).Length / 1MB))
  return
}

$jobsDone = 0
foreach ($st in $studios) {
  while ($jobsDone -lt $MaxJobs) {
    try { $n = Api $st @{ k = $st.key; do = 'next'; can = @('sheet', 'cards', 'play', 'film') } } catch { Say "$($st.name): $($_.Exception.Message)"; break }
    if (-not $n.ok) { Say "$($st.name): refused ($($n.why))"; break }
    if (-not $n.job) { if (-not $Quiet) { Say "$($st.name): nothing waiting" }; break }
    $spec = $n.spec; $dir = Join-Path $work $n.job
    Say "$($st.name): job $($n.job) for post $($spec.post)"; Tools
    try {
      if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
      New-Item -ItemType Directory -Force $dir | Out-Null
      $isRev = [bool]($spec.PSObject.Properties['reveal'] -and $spec.reveal)
      $isStill = [bool]($spec.PSObject.Properties['still'] -and $spec.still)
      $isSheet = [bool]($spec.PSObject.Properties['sheet'] -and $spec.sheet)
      $isCards = [bool]($spec.PSObject.Properties['cards'] -and $spec.cards)
      if ($isCards) { $isStill = $true }
      $isFilm = [bool]($spec.PSObject.Properties['film'] -and $spec.film)
      if ($spec.PSObject.Properties['play'] -and $spec.play) {
        $r = RenderPlay (GetSrc $spec.src) $dir
        if ($r.plays) {
          $d = Api $st @{ k = $st.key; do = 'done'; job = $n.job; plays = $true; secs = $r.len }
          Say ("  preview check: plays in any browser already, no copy needed, kept: {0}" -f $d.ok)
        } else {
          $up = & $curl -s --max-time 900 -X PUT -H 'Content-Type: video/mp4' -T $r.out $n.upload
          $fileId = (($up -join '') | ConvertFrom-Json).id
          if (-not $fileId) { throw ('the upload did not finish: ' + (($up -join '') -replace '\s+', ' ')) }
          $d = Api $st @{ k = $st.key; do = 'done'; job = $n.job; file = $fileId; secs = $r.len }
          Say ("  preview copy done ({0}): {1:0.0} s, {2:0.0} MB, file {3}, kept: {4}" -f $r.why, $r.len, ((Get-Item $r.out).Length / 1MB), $fileId, $d.ok)
        }
        Remove-Item $dir -Recurse -Force; $jobsDone++; continue
      }
      if ($isSheet) {
        $slen = RenderSheet $spec $dir; $sheet = Join-Path $dir 'sheet.jpg'
        $up = & $curl -s --max-time 300 -X PUT -H 'Content-Type: image/jpeg' -T $sheet $n.upload
        $fileId = (($up -join '') | ConvertFrom-Json).id
        if (-not $fileId) { throw ('the upload did not finish: ' + (($up -join '') -replace '\s+', ' ')) }
        $d = Api $st @{ k = $st.key; do = 'done'; job = $n.job; file = $fileId; secs = $slen }
        Say ("  frame sheet done: {0:0.0} s video, {1:0} KB, file {2}, kept: {3}" -f $slen, ((Get-Item $sheet).Length / 1KB), $fileId, $d.ok)
        Remove-Item $dir -Recurse -Force; $jobsDone++; continue
      }
      if ($isFilm) {
        $total = RenderFilm $spec $dir
      } elseif ($isRev) {
        if ($spec.music -and $spec.music.src) { & $curl -s -L --max-time 300 -o (Join-Path $dir 'music.mp3') (DriveUrl $spec.music.src); if ((Get-Item (Join-Path $dir 'music.mp3')).Length -lt 20000) { Remove-Item (Join-Path $dir 'music.mp3') } }
        $total = RenderReveal $spec $dir
      } elseif ($isCards) {
        if ($spec.music -and $spec.music.src) { & $curl -s -L --max-time 300 -o (Join-Path $dir 'music.mp3') (DriveUrl $spec.music.src); if ((Get-Item (Join-Path $dir 'music.mp3')).Length -lt 20000) { Remove-Item (Join-Path $dir 'music.mp3') } }
        if ($spec.voice) { & $curl -s -L --max-time 300 -o (Join-Path $dir 'voice.bin') (DriveUrl $spec.voice); if ((Get-Item (Join-Path $dir 'voice.bin')).Length -lt 5000) { Remove-Item (Join-Path $dir 'voice.bin') } }
        $total = RenderCards $spec $dir
      } elseif ($isStill) {
        if ($spec.music -and $spec.music.src) { & $curl -s -L --max-time 300 -o (Join-Path $dir 'music.mp3') (DriveUrl $spec.music.src); if ((Get-Item (Join-Path $dir 'music.mp3')).Length -lt 20000) { Remove-Item (Join-Path $dir 'music.mp3') } }
        $total = RenderStill $spec $dir
      } else {
      $srcFile = GetSrc $spec.src
      $spec | Add-Member -NotePropertyName srcPath -NotePropertyValue $srcFile -Force
      $probe = & ffprobe -v error -show_entries format=duration -of csv=p=0 $srcFile 2>&1
      $srcLen = 0.0; if (-not [double]::TryParse(([string]($probe | Select-Object -First 1)), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$srcLen) -or $srcLen -le 0) { throw 'the original video would not open' }
      # a part that runs past the end of the original is cut to the original's length
      $fit = @(); foreach ($k in @($spec.keep)) { $ks = [double]$k.trim; $kl = [double]$k.length; if ($ks -ge $srcLen - 0.2) { continue }; if ($ks + $kl -gt $srcLen) { $k.length = [Math]::Round($srcLen - $ks - 0.05, 3) }; $fit += $k }
      if ($fit.Count) { $spec.keep = $fit }
      # FULLCLIP_1 (2026-12-15): a short clip with little talking (salon work, a reveal, a result) keeps its whole real
      # length, even when the plan picked only part of it. Titles move with it, from the plan's timeline to the clip's own.
      if ($srcLen -le 90 -and [string]$spec.look.tight -ne 'always' -and -not $spec.voice -and $null -eq $spec.PSObject.Properties['seekAt']) {
        $nW = 0; foreach ($w in @($spec.words)) { if ($null -ne $w -and @($w).Count -ge 3) { $nW++ } }
        $kSum = 0.0; foreach ($k in @($spec.keep)) { $kSum += [double]$k.length }
        if ($nW / $srcLen -lt 1.2 -and $kSum -lt $srcLen - 0.5) {
          $old = @($spec.keep | Sort-Object { [double]$_.trim })
          $toSrc = { param($x) $acc = 0.0; foreach ($k in $old) { $l = [double]$k.length; if ($x -le $acc + $l) { return [double]$k.trim + ($x - $acc) }; $acc += $l }; return [Math]::Min($srcLen, $x) }
          foreach ($tt in @($spec.titles)) { if ($null -eq $tt) { continue }; if ([double]$tt.s -ge 0.3) { $tt.s = [Math]::Round((& $toSrc ([double]$tt.s)), 3) }; if ($null -ne $tt.PSObject.Properties['e']) { $tt.e = [Math]::Round((& $toSrc ([double]$tt.e)), 3) } }
          $spec.keep = @([pscustomobject]@{ trim = 0.0; length = [Math]::Round($srcLen - 0.05, 3) })
          [void](Say ("    little talking ({0} words in {1:0.#} s): the whole clip is kept, not only {2:0.#} s of it" -f $nW, $srcLen, $kSum))
        }
      }
      if ($spec.music -and $spec.music.src) { & $curl -s -L --max-time 300 -o (Join-Path $dir 'music.mp3') (DriveUrl $spec.music.src); if ((Get-Item (Join-Path $dir 'music.mp3')).Length -lt 20000) { Remove-Item (Join-Path $dir 'music.mp3') } }
      if ($spec.voice) { & $curl -s -L --max-time 900 -o (Join-Path $dir 'voice.bin') (DriveUrl $spec.voice); if ((Get-Item (Join-Path $dir 'voice.bin')).Length -lt 20000) { throw 'the Spanish voice would not download' } }
      $total = Render $spec $dir 0
      }
      $out = Join-Path $dir 'out.mp4'
      if (-not $isRev -and -not $isStill -and -not $isFilm -and (Get-Item $out).Length -gt 44MB) { $bitK = [Math]::Floor((43MB * 8 / $total) / 1000 - 170); Say "  over 44 MB, rendering again at ${bitK}k"; $total = Render $spec $dir $bitK }
      if (-not $isRev -and -not $isStill -and -not $isFilm) { $total = FoundPass $spec $dir $total }
      $olen = 0.0; [void][double]::TryParse(([string](& ffprobe -v error -show_entries format=duration -of csv=p=0 $out | Select-Object -First 1)), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$olen)
      if ([Math]::Abs($olen - $total) -gt 1.5) { throw "the finished video is $olen s, wanted $total s" }
      $up = & $curl -s --max-time 1200 -X PUT -H 'Content-Type: video/mp4' -T $out $n.upload
      $fileId = (($up -join '') | ConvertFrom-Json).id
      if (-not $fileId) { throw ('the upload did not finish: ' + (($up -join '') -replace '\s+', ' ')) }
      $dn = @{ k = $st.key; do = 'done'; job = $n.job; file = $fileId; secs = $olen }; if ($spec.musicOnly) { $dn.mo = $true }
      $d = Api $st $dn
      Say ("  done: {0:0.0} s, {1:0.0} MB, file {2}, swapped onto the post: {3}" -f $olen, ((Get-Item $out).Length / 1MB), $fileId, $d.swapped)
      if (-not $cloud) { Copy-Item $out (Join-Path $root ("last-$($st.name)-post-$($spec.post).mp4")) -Force }
      Remove-Item $dir -Recurse -Force
    } catch {
      $why = [string]$_.Exception.Message; if ($why.Length -gt 280) { $why = $why.Substring(0, 280) }
      Say "  FAILED: $why"
      try { [void](Api $st @{ k = $st.key; do = 'fail'; job = $n.job; why = $why }) } catch {}
    }
    $jobsDone++
  }
}
# XCHAT_1: X messages for studios whose owner turned them on (this PC only; the X Chat kit and the locked key live here)
if ($isWin -and -not $cloud -and -not $SpecFile -and -not $ToolsOnly -and (Test-Path (Join-Path $root 'xchat-worker.py'))) {
  $py = Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312\python.exe'
  if (Test-Path $py) { try { & $py -I (Join-Path $root 'xchat-worker.py') --quiet 2>&1 | Out-Null } catch { Say ('xchat: ' + $_.Exception.Message) } }
}
# heartbeat for the scheduled run: when the free editor last checked the studios
if ($Quiet) { Set-Content -Path (Join-Path $root "last-check.txt") -Value ("{0}  checked {1} studios, {2} jobs done" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $studios.Count, $jobsDone) -Encoding utf8 }
