<#
.SYNOPSIS
Decode Set-1 keyboard scan-code keylog (rtkbd kernel driver) into text.

.DESCRIPTION
Reads a scan-code keylog and prints decoded text. Default path:
  C:\ProgramData\Runtime\klog.txt

Expected log format (convention for rtkbd.c):
  - Hex bytes separated by whitespace, commas, or semicolons, e.g.
      "2A 23 17 AA 97 A3"  or one per line "0x1E" / "1E".
  - Make codes: 1-byte Set-1 scancode (e.g. 23 = H). Break codes: scancode | 0x80
    (e.g. A3 = H released). Modifier make/break pairs are REQUIRED so shift
    state can be tracked: 2A/AA left shift, 36/B6 right shift, 3A/B8 caps toggle.
  - Extended keys: "E0" prefix byte followed by a scancode, e.g. "E0 48 E0 C8".
    Combined 4-hex tokens starting with E0 (e.g. "E048") are also accepted.
  - Non-hex tokens are ignored. A 4-hex non-E0 token (e.g. "1E30") is split
    into two bytes. Do not prefix lines with numeric timestamps (hex-parsable).

Maps US Set-1 layout. Outputs printable chars; Enter = LF, Tab = tab,
Backspace deletes the previous output char; extended nav keys emit
[UP] [DOWN] [LEFT] [RIGHT] [HOME] [END] [PGUP] [PGDN] [INS] [DEL] [PRTSC].
Caps affects letters only (Caps XOR Shift). Unknown/unmapped codes are skipped.

.PARAMETER Path
Path to klog.txt. Defaults to C:\ProgramData\Runtime\klog.txt.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File parse-klog.ps1
powershell -ExecutionPolicy Bypass -File parse-klog.ps1 -Path .\klog.txt
#>
param(
    [string]$Path = (Join-Path $env:ProgramData 'Runtime\klog.txt')
)

if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    Write-Output "klog not found: $Path"
    return
}

$normal = @{
    0x02 = '1'; 0x03 = '2'; 0x04 = '3'; 0x05 = '4'; 0x06 = '5'; 0x07 = '6'; 0x08 = '7'; 0x09 = '8'; 0x0A = '9'; 0x0B = '0'
    0x0C = '-'; 0x0D = '='; 0x10 = 'q'; 0x11 = 'w'; 0x12 = 'e'; 0x13 = 'r'; 0x14 = 't'; 0x15 = 'y'; 0x16 = 'u'; 0x17 = 'i'
    0x18 = 'o'; 0x19 = 'p'; 0x1A = '['; 0x1B = ']'; 0x1E = 'a'; 0x1F = 's'; 0x20 = 'd'; 0x21 = 'f'; 0x22 = 'g'; 0x23 = 'h'
    0x24 = 'j'; 0x25 = 'k'; 0x26 = 'l'; 0x27 = ';'; 0x28 = "'"; 0x29 = '`'; 0x2B = '\'; 0x2C = 'z'; 0x2D = 'x'; 0x2E = 'c'
    0x2F = 'v'; 0x30 = 'b'; 0x31 = 'n'; 0x32 = 'm'; 0x33 = ','; 0x34 = '.'; 0x35 = '/'
}
$shifted = @{
    0x02 = '!'; 0x03 = '@'; 0x04 = '#'; 0x05 = '$'; 0x06 = '%'; 0x07 = '^'; 0x08 = '&'; 0x09 = '*'; 0x0A = '('; 0x0B = ')'
    0x0C = '_'; 0x0D = '+'; 0x1A = '{'; 0x1B = '}'; 0x27 = ':'; 0x28 = '"'; 0x29 = '~'; 0x2B = '|'; 0x33 = '<'; 0x34 = '>'
    0x35 = '?'
}
$extMap = @{
    0x48 = '[UP]'; 0x50 = '[DOWN]'; 0x4B = '[LEFT]'; 0x4D = '[RIGHT]'
    0x47 = '[HOME]'; 0x4F = '[END]'; 0x49 = '[PGUP]'; 0x51 = '[PGDN]'
    0x52 = '[INS]'; 0x53 = '[DEL]'; 0x37 = '[PRTSC]'
    0x1C = "`n"; 0x35 = '/'
}

$bytes = New-Object System.Collections.Generic.List[byte]
$raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
if ($raw) {
    $clean = $raw -replace '[,;]', ' '
    foreach ($tok in ($clean -split '\s+')) {
        if (-not $tok) { continue }
        $h = $tok -replace '^0[xX]', ''
        if ($h -notmatch '^[0-9A-Fa-f]+$') { continue }
        if ($h.Length -le 2) {
            $bytes.Add([Convert]::ToByte($h, 16))
        } elseif ($h.Length -eq 4) {
            if ($h -match '^[Ee]0') {
                $bytes.Add([byte]0xE0)
                $bytes.Add([Convert]::ToByte($h.Substring(2, 2), 16))
            } else {
                $bytes.Add([Convert]::ToByte($h.Substring(0, 2), 16))
                $bytes.Add([Convert]::ToByte($h.Substring(2, 2), 16))
            }
        }
    }
}

$shiftL = $false
$shiftR = $false
$caps = $false
$ext = $false
$sb = New-Object System.Text.StringBuilder

foreach ($b in $bytes) {
    if ($b -eq 0xE0) { $ext = $true; continue }
    if ($b -eq 0xE1) { $ext = $false; continue }

    $isExt = $ext
    $ext = $false
    $brk = ($b -band 0x80) -ne 0
    $code = $b -band 0x7F

    if ($isExt) {
        if ($brk) { continue }
        if ($code -eq 0x2A -or $code -eq 0x36) { continue }
        if ($extMap.ContainsKey($code)) { [void]$sb.Append($extMap[$code]) }
        continue
    }

    if ($code -eq 0x2A) { $shiftL = -not $brk; continue }
    if ($code -eq 0x36) { $shiftR = -not $brk; continue }
    if ($code -eq 0x3A) { if (-not $brk) { $caps = -not $caps }; continue }
    if ($brk) { continue }

    if ($code -eq 0x0E) {
        if ($sb.Length -gt 0) { [void]$sb.Remove($sb.Length - 1, 1) }
        continue
    }
    if ($code -eq 0x0F) { [void]$sb.Append("`t"); continue }
    if ($code -eq 0x1C) { [void]$sb.Append("`n"); continue }
    if ($code -eq 0x39) { [void]$sb.Append(' '); continue }

    if ($normal.ContainsKey($code)) {
        $ch = $normal[$code]
        $shift = $shiftL -or $shiftR
        if ($ch -match '^[a-z]$') {
            if ($shift -xor $caps) { $ch = $ch.ToUpperInvariant() }
        } elseif ($shift -and $shifted.ContainsKey($code)) {
            $ch = $shifted[$code]
        }
        [void]$sb.Append($ch)
    }
}

Write-Output $sb.ToString()
