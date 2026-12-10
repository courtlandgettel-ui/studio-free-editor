# The free editor's worker. Asks each studio for its next video job, renders it with ffmpeg
# (cuts, one header line above the head, captions, music), saves the finished video straight
# into that studio's Drive video folder through the upload link the studio hands over, and
# reports back. Costs nothing to run. Studios and their worker keys are in studios.json
# beside this file. Run:  powershell -ExecutionPolicy Bypass -File render-worker.ps1
param([int]$MaxJobs = 10, [string]$SpecFile = "", [switch]$Quiet, [switch]$ToolsOnly)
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
$FONT = if ($isWin) { @{ head = 'Comic Sans MS'; cap = 'Segoe UI Black'; box = 'Arial Black'; serif = 'Georgia'; clean = 'Segoe UI Semibold' } } else { @{ head = 'Comic Neue'; cap = 'Montserrat Black'; box = 'Montserrat ExtraBold'; serif = 'DejaVu Serif'; clean = 'Montserrat SemiBold' } }
# the cloud log is public: studios are numbered there, never named
if ($cloud) { for ($si = 0; $si -lt @($studios).Count; $si++) { $studios[$si].name = 'studio ' + ($si + 1) } }
$toolsReady = $isWin
function Tools {
  if ($script:toolsReady) { return }
  & sudo apt-get update -qq 2>&1 | Out-Null
  # one package at a time: a font that is missing must never stop ffmpeg from installing
  foreach ($pk in 'ffmpeg', 'fonts-comic-neue', 'fonts-montserrat', 'fonts-dejavu-core') { & sudo apt-get install -y -qq $pk 2>&1 | Out-Null }
  if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) { throw 'ffmpeg would not install on the cloud machine' }
  $script:toolsReady = $true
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
        if ($w.w -match '^(u+h*m*|u+m+|e+r+m*|a+h+|h+m+|m+)[,.]?$') { $skipped = $true; $pw = $w.e; continue }
        $mid = ($w.s + $w.e) / 2; $z = 1
        if ($open -and $mid -ge $open[0] -and $mid -lt $open[1]) { $z = -1 }
        elseif ($useOnly -and $only.Count) { $z = 0; for ($oi = 0; $oi -lt $only.Count; $oi++) { if ($mid -ge $only[$oi][0] -and $mid -lt $only[$oi][1]) { $z = $oi + 2; break } } }
        $gap = if ($run) { $w.s - $run.last } else { 0 }
        if ($run -and ($z -ne $run.z -or $gap -gt 0.4 -or ($skipped -and $gap -gt 0.15))) {
          $run.e = [Math]::Min($ke, [Math]::Min($run.last + 0.15, [Math]::Max($run.last, $w.s - 0.02))); $raw += $run; $prevEnd = $run.e; $run = $null
        }
        if ($z -eq 0) { $pw = $w.e; $skipped = $false; continue }
        if (-not $run) { $run = [pscustomobject]@{ s = [Math]::Max($prevEnd, [Math]::Max($ks, [Math]::Max($w.s - 0.1, [Math]::Min($w.s, $pw)))); e = 0.0; last = 0.0; w = @(); z = $z } }
        $run.w += $w; $run.last = $w.e; $skipped = $false; $pw = $w.e
      }
      if ($run) { $run.e = [Math]::Min($ke, $run.last + 0.2); $raw += $run }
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
function Render($spec, $dir, $bitK) {
  if (-not @($spec.keep).Count) { throw 'the job has no video parts' }
  SeekSpec $spec
  $P = PlanEdit $spec
  $total = $P.total
  MakeAss $spec (Join-Path $dir 'job.ass') $total $P
  $ci = [Globalization.CultureInfo]::InvariantCulture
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
  if (@($P.zoom).Count) {
    $z = (@($P.zoom | ForEach-Object { 'between(t,' + ([double]$_[0]).ToString('0.###', $ci) + ',' + ([double]$_[1] - 0.001).ToString('0.###', $ci) + ')' }) -join '+')
    [void]$g.Append("[$cur]scale=w='2*trunc(540*(1+0.08*(${z})))':h='2*trunc(960*(1+0.08*(${z})))':eval=frame,crop=1080:1920:(iw-1080)/2:(ih-1920)*0.3[vz];")
    $cur = 'vz'
  }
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
  [void]$g.Append("[$cur]ass=job.ass" + $(if ($isWin) { ":fontsdir='C\:/Windows/Fonts'" } else { '' }) + ",format=yuv420p[v];")
  $hasMusic = Test-Path (Join-Path $dir 'music.mp3')
  $mIn = $off + $bIn.Count
  if ($hasMusic) {
    # G_1: the music sits fuller in the gaps and drops under the voice by itself
    $vol = ([Math]::Max(0.06, [Math]::Min(0.3, (Num $spec.music.volume 0.3) * 0.6))).ToString('0.###', $ci)
    [void]$g.Append("[${mIn}:a]volume=${vol}[m];[ac]asplit=2[av][sc];[m][sc]sidechaincompress=threshold=0.05:ratio=3:attack=15:release=350[md];[av][md]amix=inputs=2:duration=first:normalize=0[a]")
  } else { [void]$g.Append('[ac]anull[a]') }
  [IO.File]::WriteAllText((Join-Path $dir 'filter.txt'), $g.ToString(), $utf8)
  $srcIn = if ($spec.PSObject.Properties['srcPath'] -and $spec.srcPath) { [string]$spec.srcPath } else { 'src.bin' }
  $a = @('-y', '-v', 'error')
  if ([double]$spec.seekAt -gt 0) { $a += @('-ss', ([double]$spec.seekAt).ToString('0.###', $ci), '-t', ([double]$spec.seekLen).ToString('0.###', $ci)) }
  $a += @('-i', $srcIn)
  if ($hasVoice) { $a += @('-i', 'voice.bin') }
  foreach ($bf in $bIn) { $a += @('-i', $bf) }
  if ($hasMusic) { $a += @('-stream_loop', '-1', '-i', 'music.mp3') }
  $a += @((FcOpt), 'filter.txt', '-map', '[v]', '-map', '[a]', '-c:v', 'libx264', '-preset', 'slow')
  if ($bitK) { $a += @('-b:v', "${bitK}k", '-maxrate', "${bitK}k", '-bufsize', "$($bitK * 2)k") } else { $a += @('-crf', '17', '-maxrate', '6500k', '-bufsize', '13000k') }
  $a += @('-c:a', 'aac', '-b:a', '160k', '-shortest', '-movflags', '+faststart', 'out.mp4')
  Push-Location $dir
  try { $err = & ffmpeg @a 2>&1; if ($LASTEXITCODE -ne 0) { throw ('ffmpeg: ' + (($err | Out-String).Trim() -replace '\s+', ' ')) } }
  finally { Pop-Location }
  return $total
}

if ($ToolsOnly) { Tools; return }
if ($SpecFile) {
  # test on this machine only: render one job from a saved spec, contact no studio
  $spec = Get-Content $SpecFile -Raw -Encoding UTF8 | ConvertFrom-Json; Tools
  $dir = Join-Path $work 'spec-test'
  if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
  New-Item -ItemType Directory -Force $dir | Out-Null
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
    try { $n = Api $st @{ k = $st.key; do = 'next' } } catch { Say "$($st.name): $($_.Exception.Message)"; break }
    if (-not $n.ok) { Say "$($st.name): refused ($($n.why))"; break }
    if (-not $n.job) { if (-not $Quiet) { Say "$($st.name): nothing waiting" }; break }
    $spec = $n.spec; $dir = Join-Path $work $n.job
    Say "$($st.name): job $($n.job) for post $($spec.post)"; Tools
    try {
      if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
      New-Item -ItemType Directory -Force $dir | Out-Null
      $srcFile = GetSrc $spec.src
      $spec | Add-Member -NotePropertyName srcPath -NotePropertyValue $srcFile -Force
      $probe = & ffprobe -v error -show_entries format=duration -of csv=p=0 $srcFile 2>&1
      $srcLen = 0.0; if (-not [double]::TryParse(([string]($probe | Select-Object -First 1)), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$srcLen) -or $srcLen -le 0) { throw 'the original video would not open' }
      # a part that runs past the end of the original is cut to the original's length
      $fit = @(); foreach ($k in @($spec.keep)) { $ks = [double]$k.trim; $kl = [double]$k.length; if ($ks -ge $srcLen - 0.2) { continue }; if ($ks + $kl -gt $srcLen) { $k.length = [Math]::Round($srcLen - $ks - 0.05, 3) }; $fit += $k }
      if ($fit.Count) { $spec.keep = $fit }
      if ($spec.music -and $spec.music.src) { & $curl -s -L --max-time 300 -o (Join-Path $dir 'music.mp3') (DriveUrl $spec.music.src); if ((Get-Item (Join-Path $dir 'music.mp3')).Length -lt 20000) { Remove-Item (Join-Path $dir 'music.mp3') } }
      if ($spec.voice) { & $curl -s -L --max-time 900 -o (Join-Path $dir 'voice.bin') (DriveUrl $spec.voice); if ((Get-Item (Join-Path $dir 'voice.bin')).Length -lt 20000) { throw 'the Spanish voice would not download' } }
      $total = Render $spec $dir 0
      $out = Join-Path $dir 'out.mp4'
      if ((Get-Item $out).Length -gt 44MB) { $bitK = [Math]::Floor((43MB * 8 / $total) / 1000 - 170); Say "  over 44 MB, rendering again at ${bitK}k"; $total = Render $spec $dir $bitK }
      $olen = 0.0; [void][double]::TryParse(([string](& ffprobe -v error -show_entries format=duration -of csv=p=0 $out | Select-Object -First 1)), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$olen)
      if ([Math]::Abs($olen - $total) -gt 1.5) { throw "the finished video is $olen s, wanted $total s" }
      $up = & $curl -s --max-time 1200 -X PUT -H 'Content-Type: video/mp4' -T $out $n.upload
      $fileId = (($up -join '') | ConvertFrom-Json).id
      if (-not $fileId) { throw ('the upload did not finish: ' + (($up -join '') -replace '\s+', ' ')) }
      $d = Api $st @{ k = $st.key; do = 'done'; job = $n.job; file = $fileId; secs = $olen }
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
# heartbeat for the scheduled run: when the free editor last checked the studios
if ($Quiet) { Set-Content -Path (Join-Path $root "last-check.txt") -Value ("{0}  checked {1} studios, {2} jobs done" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $studios.Count, $jobsDone) -Encoding utf8 }
