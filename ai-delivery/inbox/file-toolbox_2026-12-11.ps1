<#
    file-toolbox.ps1
    One small window holding the three file tools:

      1. Convert OGG  - every .ogg / .oga in a folder becomes .mp3 or .m4a
                        (needs ffmpeg; originals never touched)
      2. Strip Track Numbers - removes leading track numbers from audio
                        file names, shows the plan, asks before renaming,
                        never overwrites (collisions get " (2)", " (3)"...)
      3. Library Link Check - reads a text file of web addresses, one per
                        line, checks each ONCE, and writes results to
                        library-link-results.csv as it goes, so stopping
                        mid-run loses nothing. Skip / Max let you work in
                        chunks, same as the original script.

    Run it the same way as the other scripts:
        .\file-toolbox_2026-12-11.ps1
    Plain ASCII throughout, on purpose.
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------------------------------------------------------- helpers
$script:LogBox = $null
function Log([string]$text) {
    $script:LogBox.AppendText($text + [Environment]::NewLine)
    [System.Windows.Forms.Application]::DoEvents()
}

# ------------------------------------------------------------- tool 1: convert
function Convert-OggFiles([string]$folder, [string]$format, [bool]$recurse) {
    if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) {
        Log "ffmpeg was not found on this machine, and the converter needs it."
        Log "Install it with:  winget install Gyan.FFmpeg"
        Log "Then close this window, reopen PowerShell, and run the toolbox again."
        return
    }
    if ($recurse) {
        $files = Get-ChildItem -Path $folder -File -Recurse | Where-Object { $_.Extension -in '.ogg', '.oga' }
    } else {
        $files = Get-ChildItem -Path $folder -File | Where-Object { $_.Extension -in '.ogg', '.oga' }
    }
    if (-not $files) { Log "No .ogg files found in $folder."; return }

    $done = 0; $skipped = 0; $failed = 0
    foreach ($f in $files) {
        $out = [System.IO.Path]::ChangeExtension($f.FullName, $format)
        if (Test-Path $out) { Log "Skip (already converted): $($f.Name)"; $skipped++; continue }
        if ($format -eq 'mp3') {
            $ffArgs = @('-hide_banner', '-loglevel', 'error', '-i', $f.FullName, '-vn', '-codec:a', 'libmp3lame', '-q:a', '2', $out)
        } else {
            $ffArgs = @('-hide_banner', '-loglevel', 'error', '-i', $f.FullName, '-vn', '-codec:a', 'aac', '-b:a', '192k', $out)
        }
        & ffmpeg @ffArgs
        if ($LASTEXITCODE -eq 0 -and (Test-Path $out)) {
            Log "Converted: $($f.Name)  ->  $([System.IO.Path]::GetFileName($out))"; $done++
        } else {
            Log "FAILED: $($f.Name)"; if (Test-Path $out) { Remove-Item $out -Force }; $failed++
        }
        [System.Windows.Forms.Application]::DoEvents()
    }
    Log "Convert done. Converted: $done   Skipped: $skipped   Failed: $failed"
}

# ------------------------------------------------- tool 2: strip track numbers
function Get-StripPlan([string]$folder, [bool]$recurse) {
    $audioExts = '.mp3', '.m4a', '.ogg', '.oga', '.flac', '.wav', '.aac', '.wma'
    if ($recurse) {
        $files = Get-ChildItem -Path $folder -File -Recurse | Where-Object { $_.Extension.ToLower() -in $audioExts }
    } else {
        $files = Get-ChildItem -Path $folder -File | Where-Object { $_.Extension.ToLower() -in $audioExts }
    }
    $plan = @()
    $taken = @{}
    foreach ($f in ($files | Sort-Object Name)) {
        $newBase = ($f.BaseName -replace '^\d{1,3}[\s.\-]+', '').Trim()
        if ($newBase -eq '' -or $newBase -eq $f.BaseName) { continue }
        $candidate = $newBase + $f.Extension
        $n = 2
        while ($taken.ContainsKey($candidate.ToLower()) -or
               ((Test-Path (Join-Path $f.DirectoryName $candidate)) -and $candidate -ne $f.Name)) {
            $candidate = "$newBase ($n)" + $f.Extension
            $n++
        }
        $taken[$candidate.ToLower()] = $true
        $plan += [PSCustomObject]@{ File = $f; NewName = $candidate }
    }
    return $plan
}

function Strip-TrackNumbers([string]$folder, [bool]$recurse) {
    $plan = Get-StripPlan $folder $recurse
    if (-not $plan) { Log "No audio files with leading track numbers found in $folder."; return }
    Log "Plan - $($plan.Count) file(s) to rename:"
    foreach ($p in $plan) { Log "  $($p.File.Name)  ->  $($p.NewName)" }
    $answer = [System.Windows.Forms.MessageBox]::Show(
        "Rename these $($plan.Count) file(s)? The full plan is in the log.",
        "Strip Track Numbers", 'YesNo', 'Question')
    if ($answer -ne 'Yes') { Log "Cancelled. Nothing was renamed."; return }
    $done = 0; $failed = 0
    foreach ($p in $plan) {
        try {
            Rename-Item -LiteralPath $p.File.FullName -NewName $p.NewName -ErrorAction Stop
            Log "Renamed: $($p.File.Name)  ->  $($p.NewName)"; $done++
        } catch {
            Log "FAILED: $($p.File.Name) - $($_.Exception.Message)"; $failed++
        }
        [System.Windows.Forms.Application]::DoEvents()
    }
    Log "Strip done. Renamed: $done   Failed: $failed"
}

# ------------------------------------------------------ tool 3: link check
function Check-Links([string]$listFile, [int]$skip, [int]$max) {
    if (-not (Test-Path $listFile)) { Log "List file not found: $listFile"; return }
    $urls = Get-Content $listFile | ForEach-Object { $_.Trim() } |
            Where-Object { $_ -ne '' -and -not $_.StartsWith('#') }
    if ($skip -gt 0) { $urls = $urls | Select-Object -Skip $skip }
    if ($max -gt 0)  { $urls = $urls | Select-Object -First $max }
    if (-not $urls) { Log "Nothing to check after Skip/Max."; return }

    $csvPath = Join-Path (Split-Path $listFile -Parent) 'library-link-results.csv'
    Log "Checking $($urls.Count) address(es), one request each. Results: $csvPath"

    $counts = @{ Fine = 0; Walled = 0; ServerError = 0; Dead = 0 }
    foreach ($url in $urls) {
        $code = 0; $result = 'Dead'
        try {
            $resp = Invoke-WebRequest -Uri $url -Method Head -TimeoutSec 15 `
                        -MaximumRedirection 5 -UseBasicParsing -ErrorAction Stop
            $code = [int]$resp.StatusCode
            $result = 'Fine'
        } catch {
            if ($_.Exception.Response) {
                $code = [int]$_.Exception.Response.StatusCode
                if ($code -eq 401 -or $code -eq 403) { $result = 'Walled' }
                elseif ($code -eq 405) { $result = 'Fine' }        # method refused = answered, alive
                elseif ($code -eq 404 -or $code -eq 410) { $result = 'Dead' }
                elseif ($code -ge 500) { $result = 'ServerError' }
                elseif ($code -ge 400) { $result = 'Walled' }
                else { $result = 'Fine' }
            } else {
                $code = 0; $result = 'Dead'                        # no answer at all
            }
        }
        $counts[$result]++
        Log "$result ($code)  $url"
        $row = [PSCustomObject]@{ Url = $url; Result = $result; Code = $code }
        if (Test-Path $csvPath) {
            $row | Export-Csv $csvPath -NoTypeInformation -Append
        } else {
            $row | Export-Csv $csvPath -NoTypeInformation
        }
        [System.Windows.Forms.Application]::DoEvents()
    }
    Log "Link check done. Fine: $($counts.Fine)   Walled: $($counts.Walled)   Server errors: $($counts.ServerError)   Dead: $($counts.Dead)"
}

# ---------------------------------------------------------------- the form
$form = New-Object System.Windows.Forms.Form
$form.Text = 'File Toolbox'
$form.Size = New-Object System.Drawing.Size(760, 700)
$form.StartPosition = 'CenterScreen'

$lblFolder = New-Object System.Windows.Forms.Label
$lblFolder.Text = 'Folder:'
$lblFolder.Location = New-Object System.Drawing.Point(12, 14)
$lblFolder.AutoSize = $true
$form.Controls.Add($lblFolder)

$txtFolder = New-Object System.Windows.Forms.TextBox
$txtFolder.Location = New-Object System.Drawing.Point(60, 11)
$txtFolder.Size = New-Object System.Drawing.Size(580, 23)
$txtFolder.Text = (Get-Location).Path
$form.Controls.Add($txtFolder)

$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = 'Browse...'
$btnBrowse.Location = New-Object System.Drawing.Point(648, 9)
$btnBrowse.Size = New-Object System.Drawing.Size(84, 27)
$form.Controls.Add($btnBrowse)

# --- convert group
$grpConvert = New-Object System.Windows.Forms.GroupBox
$grpConvert.Text = '1. Convert OGG to MP3 or M4A (uses the folder above)'
$grpConvert.Location = New-Object System.Drawing.Point(12, 48)
$grpConvert.Size = New-Object System.Drawing.Size(720, 64)
$form.Controls.Add($grpConvert)

$radMp3 = New-Object System.Windows.Forms.RadioButton
$radMp3.Text = 'MP3'
$radMp3.Location = New-Object System.Drawing.Point(14, 26)
$radMp3.AutoSize = $true
$radMp3.Checked = $true
$grpConvert.Controls.Add($radMp3)

$radM4a = New-Object System.Windows.Forms.RadioButton
$radM4a.Text = 'M4A'
$radM4a.Location = New-Object System.Drawing.Point(74, 26)
$radM4a.AutoSize = $true
$grpConvert.Controls.Add($radM4a)

$chkConvRecurse = New-Object System.Windows.Forms.CheckBox
$chkConvRecurse.Text = 'Include subfolders'
$chkConvRecurse.Location = New-Object System.Drawing.Point(140, 26)
$chkConvRecurse.AutoSize = $true
$grpConvert.Controls.Add($chkConvRecurse)

$btnConvert = New-Object System.Windows.Forms.Button
$btnConvert.Text = 'Convert'
$btnConvert.Location = New-Object System.Drawing.Point(600, 20)
$btnConvert.Size = New-Object System.Drawing.Size(104, 30)
$grpConvert.Controls.Add($btnConvert)

# --- strip group
$grpStrip = New-Object System.Windows.Forms.GroupBox
$grpStrip.Text = '2. Strip Track Numbers from audio file names (uses the folder above)'
$grpStrip.Location = New-Object System.Drawing.Point(12, 122)
$grpStrip.Size = New-Object System.Drawing.Size(720, 64)
$form.Controls.Add($grpStrip)

$chkStripRecurse = New-Object System.Windows.Forms.CheckBox
$chkStripRecurse.Text = 'Include subfolders'
$chkStripRecurse.Location = New-Object System.Drawing.Point(14, 26)
$chkStripRecurse.AutoSize = $true
$grpStrip.Controls.Add($chkStripRecurse)

$lblStripNote = New-Object System.Windows.Forms.Label
$lblStripNote.Text = 'Shows the plan in the log, then asks before renaming. Nothing is overwritten.'
$lblStripNote.Location = New-Object System.Drawing.Point(150, 27)
$lblStripNote.AutoSize = $true
$grpStrip.Controls.Add($lblStripNote)

$btnStrip = New-Object System.Windows.Forms.Button
$btnStrip.Text = 'Strip Numbers'
$btnStrip.Location = New-Object System.Drawing.Point(600, 20)
$btnStrip.Size = New-Object System.Drawing.Size(104, 30)
$grpStrip.Controls.Add($btnStrip)

# --- link check group
$grpLinks = New-Object System.Windows.Forms.GroupBox
$grpLinks.Text = '3. Library Link Check (one request per address, results saved as it goes)'
$grpLinks.Location = New-Object System.Drawing.Point(12, 196)
$grpLinks.Size = New-Object System.Drawing.Size(720, 96)
$form.Controls.Add($grpLinks)

$lblList = New-Object System.Windows.Forms.Label
$lblList.Text = 'List file:'
$lblList.Location = New-Object System.Drawing.Point(14, 28)
$lblList.AutoSize = $true
$grpLinks.Controls.Add($lblList)

$txtList = New-Object System.Windows.Forms.TextBox
$txtList.Location = New-Object System.Drawing.Point(70, 25)
$txtList.Size = New-Object System.Drawing.Size(440, 23)
$grpLinks.Controls.Add($txtList)

$btnListBrowse = New-Object System.Windows.Forms.Button
$btnListBrowse.Text = 'Browse...'
$btnListBrowse.Location = New-Object System.Drawing.Point(518, 23)
$btnListBrowse.Size = New-Object System.Drawing.Size(84, 27)
$grpLinks.Controls.Add($btnListBrowse)

$lblSkip = New-Object System.Windows.Forms.Label
$lblSkip.Text = 'Skip:'
$lblSkip.Location = New-Object System.Drawing.Point(14, 62)
$lblSkip.AutoSize = $true
$grpLinks.Controls.Add($lblSkip)

$numSkip = New-Object System.Windows.Forms.NumericUpDown
$numSkip.Location = New-Object System.Drawing.Point(52, 59)
$numSkip.Size = New-Object System.Drawing.Size(70, 23)
$numSkip.Maximum = 100000
$grpLinks.Controls.Add($numSkip)

$lblMax = New-Object System.Windows.Forms.Label
$lblMax.Text = 'Max (0 = all):'
$lblMax.Location = New-Object System.Drawing.Point(140, 62)
$lblMax.AutoSize = $true
$grpLinks.Controls.Add($lblMax)

$numMax = New-Object System.Windows.Forms.NumericUpDown
$numMax.Location = New-Object System.Drawing.Point(224, 59)
$numMax.Size = New-Object System.Drawing.Size(70, 23)
$numMax.Maximum = 100000
$grpLinks.Controls.Add($numMax)

$btnLinks = New-Object System.Windows.Forms.Button
$btnLinks.Text = 'Check Links'
$btnLinks.Location = New-Object System.Drawing.Point(600, 55)
$btnLinks.Size = New-Object System.Drawing.Size(104, 30)
$grpLinks.Controls.Add($btnLinks)

# --- log
$lblLog = New-Object System.Windows.Forms.Label
$lblLog.Text = 'Log:'
$lblLog.Location = New-Object System.Drawing.Point(12, 304)
$lblLog.AutoSize = $true
$form.Controls.Add($lblLog)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Location = New-Object System.Drawing.Point(12, 326)
$txtLog.Size = New-Object System.Drawing.Size(720, 290)
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtLog.Anchor = 'Top, Bottom, Left, Right'
$form.Controls.Add($txtLog)
$script:LogBox = $txtLog

$btnClear = New-Object System.Windows.Forms.Button
$btnClear.Text = 'Clear Log'
$btnClear.Location = New-Object System.Drawing.Point(648, 622)
$btnClear.Size = New-Object System.Drawing.Size(84, 27)
$btnClear.Anchor = 'Bottom, Right'
$form.Controls.Add($btnClear)

# ---------------------------------------------------------------- wiring
$btnBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    if ($dlg.ShowDialog() -eq 'OK') { $txtFolder.Text = $dlg.SelectedPath }
})
$btnListBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = 'Text files (*.txt)|*.txt|All files (*.*)|*.*'
    if ($dlg.ShowDialog() -eq 'OK') { $txtList.Text = $dlg.FileName }
})
$btnConvert.Add_Click({
    $fmt = 'mp3'; if ($radM4a.Checked) { $fmt = 'm4a' }
    Log "--- Convert OGG to $($fmt.ToUpper()) in $($txtFolder.Text) ---"
    Convert-OggFiles $txtFolder.Text $fmt $chkConvRecurse.Checked
})
$btnStrip.Add_Click({
    Log "--- Strip track numbers in $($txtFolder.Text) ---"
    Strip-TrackNumbers $txtFolder.Text $chkStripRecurse.Checked
})
$btnLinks.Add_Click({
    Log "--- Link check on $($txtList.Text) ---"
    Check-Links $txtList.Text ([int]$numSkip.Value) ([int]$numMax.Value)
})
$btnClear.Add_Click({ $txtLog.Clear() })

Log "File Toolbox ready. Pick a folder, then run a tool."
[void]$form.ShowDialog()
