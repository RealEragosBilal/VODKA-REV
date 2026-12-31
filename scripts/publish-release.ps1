[CmdletBinding()]
param(
    [string]$NotesFile,
    [string]$Dist,
    [switch]$CheckAssets,
    [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
$repository = 'RealEragosBilal/VODKA-REV'

function Get-ReleaseAssetPaths([string]$Directory) {
    $sums = Join-Path $Directory 'SHA256SUMS.txt'
    if (-not (Test-Path -LiteralPath $sums -PathType Leaf)) {
        throw "Missing SHA256SUMS.txt in '$Directory'."
    }

    $lines = @(Get-Content -LiteralPath $sums)
    $assets = @()
    foreach ($name in 'vodka-win64.zip', 'VODKAREV-Setup.exe', 'vodka-linux-x86_64.tar.gz') {
        $escaped = [regex]::Escape($name)
        $entries = @($lines | Where-Object { $_ -match "^\s*([0-9a-fA-F]{64})\s+\*?$escaped\s*$" })
        $path = Join-Path $Directory $name
        $exists = Test-Path -LiteralPath $path -PathType Leaf

        # A Linux archive is optional for Windows-only releases. Ignore stale
        # files without a manifest entry so they can never be uploaded by accident.
        if ($name -eq 'vodka-linux-x86_64.tar.gz' -and $entries.Count -eq 0) {
            continue
        }
        # Portable-only builds intentionally omit the NSIS installer.
        if ($name -eq 'VODKAREV-Setup.exe' -and $entries.Count -eq 0 -and -not $exists) {
            continue
        }
        if ($entries.Count -ne 1) {
            throw "Expected one SHA256SUMS.txt entry for $name."
        }
        if (-not $exists) { throw "Missing $path" }

        $match = [regex]::Match($entries[0], '^\s*([0-9a-fA-F]{64})\s+')
        $expected = $match.Groups[1].Value
        $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        if ($actual -ine $expected) {
            throw "SHA256SUMS.txt does not match $name."
        }
        $assets += $path
    }

    $assets += $sums
    return $assets
}

if ($CheckAssets) {
    if (-not $Dist) { throw 'Pass -Dist when using -CheckAssets.' }
    $directory = (Resolve-Path -LiteralPath $Dist).ProviderPath
    Get-ReleaseAssetPaths $directory | ForEach-Object { Split-Path -Leaf $_ }
    return
}

if ($SkipBuild -and -not $Dist) {
    throw 'Pass -Dist when using -SkipBuild.'
}

$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Push-Location -LiteralPath $repo
try {
    $status = @(& git status --porcelain)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect the Git working tree.' }
    if ($status.Count -gt 0) {
        throw 'Commit and push all changes before publishing a release.'
    }

    $head = (& git rev-parse HEAD).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'Could not determine the current Git commit.' }
    $remoteLine = @(& git ls-remote origin refs/heads/main)
    if ($LASTEXITCODE -ne 0 -or $remoteLine.Count -eq 0) {
        throw 'Push the main branch to the VODKA-REV GitHub repository before publishing.'
    }
    $remoteHead = $remoteLine[0].Split()[0]
    if ($remoteHead -ne $head) {
        throw 'The local commit is not the latest commit on origin/main. Push it before publishing.'
    }

    $manifest = Get-Content -LiteralPath (Join-Path $repo 'launcher/src-tauri/Cargo.toml') -Raw
    $match = [regex]::Match($manifest, '(?m)^version\s*=\s*"([^"]+)"\s*$')
    if (-not $match.Success) { throw 'Could not read the launcher version.' }
    $version = $match.Groups[1].Value
    $tag = "v$version"

    if (-not $env:GH_TOKEN -and -not $env:GITHUB_TOKEN) {
        throw 'Set GH_TOKEN using a Jenkins Secret Text credential before publishing.'
    }
    & gh auth status --hostname github.com
    if ($LASTEXITCODE -ne 0) { throw 'GitHub CLI authentication failed.' }

    $existingReleases = @(& gh release list --repo $repository --limit 100 --json tagName --jq '.[].tagName')
    if ($LASTEXITCODE -ne 0) { throw 'Could not list GitHub releases.' }
    if ($existingReleases -contains $tag) {
        throw "GitHub release $tag already exists."
    }

    $existingTag = @(& git ls-remote --tags origin "refs/tags/$tag")
    if ($LASTEXITCODE -ne 0) { throw "Could not check whether Git tag $tag exists." }
    if ($existingTag.Count -gt 0) {
        throw "Git tag $tag already exists. Choose a new project version before publishing."
    }

    if (-not $SkipBuild) {
        & (Join-Path $repo 'scripts/build-release.ps1')
        if ($LASTEXITCODE -ne 0) { throw 'The VODKA-REV release build failed.' }
    }

    $directoryPath = if ($Dist) { $Dist } else { Join-Path $repo 'dist' }
    $directory = (Resolve-Path -LiteralPath $directoryPath).ProviderPath
    $assets = @(Get-ReleaseAssetPaths $directory)

    $statusAfterBuild = @(& git status --porcelain)
    if ($LASTEXITCODE -ne 0 -or $statusAfterBuild.Count -gt 0) {
        throw 'The build changed tracked files. Review them before publishing.'
    }

    $ghArgs = @('release', 'create', $tag, '--repo', $repository, '--target', $head) + $assets + @('--title', "VODKA-REV $tag")
    if ($NotesFile) {
        $ghArgs += @('--notes-file', (Resolve-Path -LiteralPath $NotesFile).Path)
    } else {
        $ghArgs += '--generate-notes'
    }

    & gh @ghArgs
    if ($LASTEXITCODE -ne 0) { throw "Could not publish GitHub release $tag." }
} finally {
    Pop-Location
}
