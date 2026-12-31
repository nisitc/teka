$ErrorActionPreference = 'Stop'

function Find-Git {
    $command = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }

    $roots = @(
        (Get-ItemProperty 'HKCU:\SOFTWARE\GitForWindows' -ErrorAction SilentlyContinue).InstallPath
        (Get-ItemProperty 'HKLM:\SOFTWARE\GitForWindows' -ErrorAction SilentlyContinue).InstallPath
        "$env:LOCALAPPDATA\Programs\Git"
        "$env:ProgramFiles\Git"
        "${env:ProgramFiles(x86)}\Git"
    )
    foreach ($root in $roots) {
        if (!$root) { continue }
        $candidate = Join-Path $root 'cmd\git.exe'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    throw 'Git for Windows was not found. Install it from https://git-scm.com/download/win and run the updater again.'
}

function Run-Checked($Program, [string[]] $Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Program $($Arguments[0]) failed (exit $LASTEXITCODE)."
    }
}

function Get-UpstreamTags {
    # Windows PowerShell can turn native stderr into a terminating error.
    # Keep Git's diagnostics in the transcript and decide by its exit code.
    $ErrorActionPreference = 'Continue'
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        Write-Host "Checking upstream tags (attempt $attempt/3)"
        $options = @('-c', 'http.lowSpeedLimit=1024', '-c', 'http.lowSpeedTime=30')
        if ($attempt -gt 1) { $options += @('-c', 'http.version=HTTP/1.1') }
        $result = & $gitExe @options ls-remote --tags --refs --sort=-version:refname upstream 'refs/tags/v*' 2>&1
        $code = $LASTEXITCODE
        foreach ($line in $result) {
            if ($line -is [System.Management.Automation.ErrorRecord] -or $code -ne 0) {
                Write-Host ([string]$line)
            }
        }
        if ($code -eq 0) {
            return ($result | Where-Object { $_ -is [string] })
        }
        Write-Host "Git ls-remote exited with code $code."
        if ($attempt -lt 3) { Start-Sleep -Seconds (3 * $attempt) }
    }
    throw 'Could not read upstream tags after 3 attempts. See the Git errors above or in the update log.'
}

function Get-UpstreamRelease([string] $Tag, [string[]] $RemoteTags) {
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        Write-Host "Downloading $Tag from upstream (attempt $attempt/3)"
        $options = @('-c', 'http.lowSpeedLimit=1024', '-c', 'http.lowSpeedTime=90')
        if ($attempt -gt 1) { $options += @('-c', 'http.version=HTTP/1.1') }
        & $gitExe @options fetch --progress --no-tags upstream tag $Tag
        if ($LASTEXITCODE -eq 0) { return }
        if ($attempt -eq 1) {
            # Smaller transfers preserve completed downloads if a later pack disconnects.
            $base = & $gitExe describe --tags --abbrev=0 --match 'v[0-9]*' HEAD 2>$null
            $intermediate = @()
            foreach ($line in $RemoteTags) {
                if ($line -notmatch '\s+refs/tags/(v\d+\.\d+\.\d+)$') { continue }
                $version = $Matches[1]
                if ($version -eq $base) { break }
                if ($version -ne $Tag) { $intermediate += $version }
            }
            if ($base -and $version -eq $base) {
                [array]::Reverse($intermediate)
                foreach ($checkpoint in $intermediate) {
                    Write-Host "Fetching intermediate tag $checkpoint"
                    & $gitExe @options fetch --progress --no-tags upstream tag $checkpoint
                    if ($LASTEXITCODE -ne 0) { break }
                }
            }
        }
        if ($attempt -lt 3) {
            Write-Host 'Fetch failed. Retrying with HTTP/1.1...'
            Start-Sleep -Seconds (3 * $attempt)
        }
    }
    throw "Could not fetch $Tag after 3 attempts. Check the Git errors above and run the updater again."
}

function Invoke-CargoStage([string] $Action, [string] $Label) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    Write-Host "[$Label] Starting at $(Get-Date -Format HH:mm:ss)"
    $arguments = @('run', $toolchain, 'cargo', $Action, '--manifest-path', ('"{0}"' -f $manifest))
    $arguments += @('--locked', '--release')
    $process = Start-Process -FilePath 'rustup.exe' -ArgumentList $arguments -NoNewWindow -PassThru
    $previous = @{}
    $null = $process.Handle
    try {
        while (!$process.WaitForExit(10000)) {
            # Count only this rustup process and its descendants, including rustc and the test runner.
            $activity = 'CPU data unavailable'
            try {
                $children = Get-CimInstance Win32_Process -Property ProcessId,ParentProcessId,Name,KernelModeTime,UserModeTime |
                    Group-Object ParentProcessId -AsHashTable -AsString
                $pending = [Collections.Generic.Queue[int]]::new()
                $pending.Enqueue($process.Id)
                $current = @{}
                $seconds = 0.0
                $names = while ($pending.Count) {
                    $parent = $pending.Dequeue()
                    foreach ($child in $children["$parent"]) {
                        if ($current.ContainsKey($child.ProcessId)) { continue }
                        $pending.Enqueue($child.ProcessId)
                        $cpu = ($child.KernelModeTime + $child.UserModeTime) / 1e7
                        $current[$child.ProcessId] = $cpu
                        $seconds += [Math]::Max(0.0, $cpu - $previous[$child.ProcessId])
                        $child.Name
                    }
                }
                $previous = $current
                $workers = ($names | Sort-Object -Unique) -join ', '
                $activity = 'CPU +{0:N2}s  {1}' -f $seconds, $workers
            } catch {
                # Monitoring is optional on hosts without CIM.
            }
            Write-Host ("[$Label] Elapsed {0:hh\:mm\:ss}  {1}" -f $timer.Elapsed, $activity)
        }
        if ($process.ExitCode -ne 0) { throw "cargo $Action failed (exit $($process.ExitCode))." }
    } finally {
        Write-Host ("[$Label] Time used {0:hh\:mm\:ss}" -f $timer.Elapsed)
        $process.Dispose()
    }
}

$total = [Diagnostics.Stopwatch]::StartNew()
$step = 'Start update'
$logPath = Join-Path $env:LOCALAPPDATA 'Teka-V3-update.log'
$transcribing = $false
try {
    Start-Transcript -LiteralPath $logPath | Out-Null
    $transcribing = $true
    Write-Host "Update log: $logPath"
    Set-Location -LiteralPath $PSScriptRoot
    $step = 'Find Git for Windows'
    $gitExe = Find-Git
    $step = 'Check repository'
    if ((Run-Checked $gitExe @('branch', '--show-current')) -ne 'main') {
        throw 'Switch to main before updating.'
    }
    & $gitExe rev-parse --quiet --verify MERGE_HEAD *> $null
    if ($LASTEXITCODE -eq 0) {
        throw 'A merge is in progress. Resolve it and run git merge --continue, or run git merge --abort.'
    }
    if (Run-Checked $gitExe @('status', '--porcelain')) {
        throw 'Commit or stash local changes before updating.'
    }
    $null = Run-Checked $gitExe @('var', 'GIT_COMMITTER_IDENT')
    $env:Path = "$env:USERPROFILE\.cargo\bin;$env:Path"
    $null = Get-Command rustup -ErrorAction Stop
    $toolchain = 'stable-x86_64-pc-windows-msvc'
    Run-Checked rustup @('run', $toolchain, 'rustc', '--version')

    $step = 'Find the latest stable upstream tag'
    $tags = Get-UpstreamTags
    $release = foreach ($line in $tags) {
        if ($line -match '^([0-9a-f]+)\s+refs/tags/(v\d+\.\d+\.\d+)$') {
            @{ Hash = $Matches[1]; Tag = $Matches[2] }
            break
        }
    }
    if (!$release) { throw 'No stable upstream tag found.' }
    $tag = $release.Tag
    Write-Host "Updating to $tag"
    $step = "Fetch $tag from upstream"
    Get-UpstreamRelease $tag $tags
    if ((Run-Checked $gitExe @('rev-parse', "refs/tags/$tag")) -ne $release.Hash) {
        throw "The local tag $tag does not match upstream."
    }

    $step = 'Sync local main with the fork'
    Run-Checked $gitExe @('pull', '--ff-only', 'origin', 'main')
    $step = "Merge $tag"
    & $gitExe merge --no-edit "refs/tags/$tag"
    if ($LASTEXITCODE -ne 0) {
        & $gitExe status --short
        throw 'Merge stopped. If there are conflicts, resolve them, stage the files and run git merge --continue. Then run this updater again.'
    }

    $step = 'Build release'
    Write-Host "$step. The first build of a new version can take several minutes."
    $env:CARGO_TARGET_DIR = Join-Path $PSScriptRoot 'teka\target'
    $manifest = Join-Path $PSScriptRoot 'teka\Cargo.toml'
    $env:CARGO_TERM_PROGRESS_WHEN = 'always'
    $env:CARGO_TERM_PROGRESS_WIDTH = '80'
    Invoke-CargoStage build '1/2 Build'
    $step = 'Run release tests'
    Write-Host "$step. Compiling the test executable can take several more minutes."
    Invoke-CargoStage test '2/2 Test'

    $step = 'Replace Teka-Thai-v3.exe'
    $exe = Join-Path $PSScriptRoot 'Teka-Thai-v3.exe'
    $built = Join-Path $env:CARGO_TARGET_DIR 'release\Teka.exe'
    $running = Get-Process Teka-Thai-v3 -ErrorAction SilentlyContinue | Where-Object Path -eq $exe
    if ($running) {
        Write-Host 'Closing the running copy of Teka so it can save its settings.'
        Start-Process -FilePath $exe -ArgumentList '--quit' -Wait -WindowStyle Hidden
        foreach ($process in $running) {
            if (!$process.WaitForExit(15000)) {
                throw 'Teka is still running. Close it and run the updater again.'
            }
        }
    }
    $staged = Join-Path $PSScriptRoot ("Teka-update-" + [guid]::NewGuid().ToString('N') + '.exe')
    Copy-Item -LiteralPath $built -Destination $staged
    if (Test-Path -LiteralPath $exe) {
        $backup = "$staged.bak"
        [IO.File]::Replace($staged, $exe, $backup)
        Remove-Item -LiteralPath $backup
    } else {
        [IO.File]::Move($staged, $exe)
    }

    $step = 'Push tested merge to GitHub'
    Run-Checked $gitExe @('push', 'origin', 'main')
    Write-Host "Done. Built $exe and pushed main."
    exit 0
} catch {
    Write-Host "Stopped during ${step}: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
} finally {
    Write-Host ('Total update time {0:hh\:mm\:ss}' -f $total.Elapsed)
    if ($transcribing) { Stop-Transcript | Out-Null }
}
