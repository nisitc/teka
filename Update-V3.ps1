$ErrorActionPreference = 'Stop'

function Run-Checked($Program, [string[]] $Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Program $($Arguments[0]) failed (exit $LASTEXITCODE)."
    }
}

$step = 'Check repository'
Set-Location -LiteralPath $PSScriptRoot
try {
    if ((Run-Checked git @('branch', '--show-current')) -ne 'main') {
        throw 'Switch to main before updating.'
    }
    git rev-parse --quiet --verify MERGE_HEAD *> $null
    if ($LASTEXITCODE -eq 0) {
        throw 'A merge is in progress. Resolve it and run git merge --continue, or run git merge --abort.'
    }
    if (Run-Checked git @('status', '--porcelain')) {
        throw 'Commit or stash local changes before updating.'
    }
    $null = Run-Checked git @('var', 'GIT_COMMITTER_IDENT')
    $env:Path = "$env:USERPROFILE\.cargo\bin;$env:Path"
    $null = Get-Command rustup -ErrorAction Stop
    $toolchain = 'stable-x86_64-pc-windows-msvc'
    Run-Checked rustup @('run', $toolchain, 'rustc', '--version')

    $step = 'Find the latest stable upstream tag'
    $tags = Run-Checked git @('ls-remote', '--tags', '--refs', '--sort=-version:refname', 'upstream', 'refs/tags/v*')
    $release = foreach ($line in $tags) {
        if ($line -match '^([0-9a-f]+)\s+refs/tags/(v\d+\.\d+\.\d+)$') {
            @{ Hash = $Matches[1]; Tag = $Matches[2] }
            break
        }
    }
    if (!$release) { throw 'No stable upstream tag found.' }
    $tag = $release.Tag
    Write-Host "Updating to $tag"
    Run-Checked git @('fetch', '--no-tags', 'upstream', 'tag', $tag)
    if ((Run-Checked git @('rev-parse', "refs/tags/$tag")) -ne $release.Hash) {
        throw "The local tag $tag does not match upstream."
    }

    $step = 'Sync local main with the fork'
    Run-Checked git @('pull', '--ff-only', 'origin', 'main')
    $step = "Merge $tag"
    git merge --no-edit "refs/tags/$tag"
    if ($LASTEXITCODE -ne 0) {
        git status --short
        throw 'Merge stopped. If there are conflicts, resolve them, stage the files and run git merge --continue. Then run this updater again.'
    }

    $step = 'Build release'
    $env:CARGO_TARGET_DIR = Join-Path $PSScriptRoot 'teka\target'
    $manifest = Join-Path $PSScriptRoot 'teka\Cargo.toml'
    Run-Checked rustup @('run', $toolchain, 'cargo', 'build', '--manifest-path', $manifest, '--locked', '--release')
    $step = 'Run release tests'
    Run-Checked rustup @('run', $toolchain, 'cargo', 'test', '--manifest-path', $manifest, '--locked', '--release')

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
    Run-Checked git @('push', 'origin', 'main')
    Write-Host "Done. Built $exe and pushed main."
    exit 0
} catch {
    Write-Host "Stopped during ${step}: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
