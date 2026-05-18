param(
    [string]$CsvPath = "github-import/issues/issues.csv",
    [string]$Repo = $env:GITHUB_REPOSITORY,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
$script:IssueCache = @{}

function Ensure-GhCli {
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
        throw "GitHub CLI (gh) is not installed."
    }
}

function Ensure-Repo {
    if ([string]::IsNullOrWhiteSpace($Repo)) {
        throw "Repo is empty. Set GITHUB_REPOSITORY or pass -Repo owner/repo."
    }
}

function Ensure-File {
    if (-not (Test-Path -LiteralPath $CsvPath)) {
        throw "CSV file not found: $CsvPath"
    }
}

function Normalize-Label {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }

    $normalized = $Value.Trim().ToLower()
    $normalized = $normalized -replace '\s+', '-'
    $normalized = $normalized -replace '[^a-z0-9\-_א-ת]', ''
    return $normalized
}

function Ensure-Labels {
    param(
        [string]$RepoName,
        [string[]]$Labels
    )

    foreach ($label in ($Labels | Where-Object { $_ } | Select-Object -Unique)) {
        & gh label create $label --repo $RepoName --color "BFDADC" --force | Out-Null
    }
}

function Load-IssueCache {
    param([string]$RepoName)

    $script:IssueCache = @{}
    $issues = & gh issue list --repo $RepoName --state all --limit 1000 --json number,title | ConvertFrom-Json
    foreach ($issue in $issues) {
        $script:IssueCache[$issue.title] = $issue.number
    }
}

function Get-ExistingIssueNumber {
    param(
        [string]$RepoName,
        [string]$Title
    )

    if (-not $script:IssueCache.Count) {
        Load-IssueCache -RepoName $RepoName
    }

    if ($script:IssueCache.ContainsKey($Title)) {
        return $script:IssueCache[$Title]
    }

    return $null
}

function Get-IssueBody {
    param(
        [string]$RepoName,
        [int]$IssueNumber
    )

    $issue = & gh api "repos/$RepoName/issues/$IssueNumber" --method GET | ConvertFrom-Json
    return [string]$issue.body
}

function Set-IssueBody {
    param(
        [string]$RepoName,
        [int]$IssueNumber,
        [string]$Body
    )

    if ($DryRun) {
        Write-Host "DRY RUN -> Would update body for issue #$IssueNumber"
        return
    }

    $payload = @{ body = $Body } | ConvertTo-Json -Compress
    $tempJson = [System.IO.Path]::GetTempFileName()

    try {
        Set-Content -LiteralPath $tempJson -Value $payload -Encoding UTF8
        & gh api "repos/$RepoName/issues/$IssueNumber" --method PATCH --input $tempJson | Out-Null
    }
    finally {
        Remove-Item -LiteralPath $tempJson -ErrorAction SilentlyContinue
    }
}

function Remove-ManagedChildrenSection {
    param([string]$Body)

    if ([string]::IsNullOrWhiteSpace($Body)) { return "" }

    $clean = [regex]::Replace(
        $Body,
        '(?s)\r?\n?<!-- SIDEKICK:CHILDREN:START -->.*?<!-- SIDEKICK:CHILDREN:END -->\r?\n?',
        "`n"
    )

    return $clean.Trim()
}

function Update-ManagedChildrenSection {
    param(
        [string]$RepoName,
        [int]$ParentIssueNumber,
        [string]$SectionTitle,
        [int[]]$ChildIssueNumbers
    )

    $existingBody = Get-IssueBody -RepoName $RepoName -IssueNumber $ParentIssueNumber
    $baseBody = Remove-ManagedChildrenSection -Body $existingBody

    $uniqueChildren = @($ChildIssueNumbers | Where-Object { $_ } | Select-Object -Unique)

    if ($uniqueChildren.Count -eq 0) {
        Set-IssueBody -RepoName $RepoName -IssueNumber $ParentIssueNumber -Body $baseBody
        return
    }

    $childLines = $uniqueChildren | ForEach-Object { "- [ ] #$_" }

    $managedBlock = @"
<!-- SIDEKICK:CHILDREN:START -->
## $SectionTitle
$($childLines -join "`n")
<!-- SIDEKICK:CHILDREN:END -->
"@

    if ([string]::IsNullOrWhiteSpace($baseBody)) {
        $newBody = $managedBlock.Trim()
    }
    else {
        $newBody = ($baseBody.TrimEnd() + "`n`n" + $managedBlock.Trim()).Trim()
    }

    Set-IssueBody -RepoName $RepoName -IssueNumber $ParentIssueNumber -Body $newBody
}

function Create-IssueIfMissing {
    param(
        [string]$RepoName,
        [string]$Title,
        [string]$Body,
        [string[]]$Labels
    )

    $existingIssueNumber = Get-ExistingIssueNumber -RepoName $RepoName -Title $Title
    if ($existingIssueNumber) {
        Write-Host "Skipped existing issue #$existingIssueNumber - $Title"
        return $existingIssueNumber
    }

    if ($DryRun) {
        Write-Host "DRY RUN -> Would create issue: $Title"
        return $null
    }

    Ensure-Labels -RepoName $RepoName -Labels $Labels

    $tempBodyFile = [System.IO.Path]::GetTempFileName()
    try {
        Set-Content -LiteralPath $tempBodyFile -Value $Body -Encoding UTF8

        $args = @(
            "issue", "create",
            "--repo", $RepoName,
            "--title", $Title,
            "--body-file", $tempBodyFile
        )

        foreach ($label in ($Labels | Where-Object { $_ } | Select-Object -Unique)) {
            $args += @("--label", $label)
        }

        $createdIssueUrl = & gh @args
        Write-Host "Created: $createdIssueUrl"

        $createdNumber = [int]($createdIssueUrl.Trim().Split("/")[-1])
        $script:IssueCache[$Title] = $createdNumber
        return $createdNumber
    }
    finally {
        Remove-Item -LiteralPath $tempBodyFile -ErrorAction SilentlyContinue
    }
}

Ensure-GhCli
Ensure-Repo
Ensure-File
Load-IssueCache -RepoName $Repo

$rows = Import-Csv -LiteralPath $CsvPath -Encoding UTF8

if (-not $rows -or $rows.Count -eq 0) {
    throw "CSV is empty: $CsvPath"
}

$epicMap = @{}
$featureMap = @{}
$epicToFeatureNumbers = @{}
$featureToStoryNumbers = @{}

foreach ($row in $rows) {
    $epic = "$($row.Epic)".Trim()
    if ([string]::IsNullOrWhiteSpace($epic)) { continue }

    $epicTitle = "EPIC: $epic"

    if (-not $epicMap.ContainsKey($epicTitle)) {
        $epicBody = @"
Imported from CSV

## Type
Epic

## Epic
$epic
"@

        $epicLabels = @("epic", "epic:" + (Normalize-Label $epic))
        $epicNumber = Create-IssueIfMissing -RepoName $Repo -Title $epicTitle -Body $epicBody -Labels $epicLabels
        $epicMap[$epicTitle] = $epicNumber
    }

    if (-not $epicToFeatureNumbers.ContainsKey($epicTitle)) {
        $epicToFeatureNumbers[$epicTitle] = New-Object System.Collections.ArrayList
    }
}

foreach ($row in $rows) {
    $epic = "$($row.Epic)".Trim()
    $feature = "$($row.Feature)".Trim()
    if ([string]::IsNullOrWhiteSpace($feature)) { continue }

    $featureKey = "$epic||$feature"
    $featureTitle = if ([string]::IsNullOrWhiteSpace($epic)) {
        "FEATURE: $feature"
    } else {
        "FEATURE: $epic / $feature"
    }

    if (-not $featureMap.ContainsKey($featureKey)) {
        $epicTitle = if ([string]::IsNullOrWhiteSpace($epic)) { $null } else { "EPIC: $epic" }
        $epicNumber = if ($epicTitle -and $epicMap.ContainsKey($epicTitle)) { $epicMap[$epicTitle] } else { $null }

        $featureBody = @"
Imported from CSV

## Type
Feature

## Epic
$epic

## Parent Issue
$(if ($epicNumber) { "#$epicNumber" } else { "" })

## Feature
$feature
"@

        $featureLabels = @("feature", "feature:" + (Normalize-Label $feature))
        if (-not [string]::IsNullOrWhiteSpace($epic)) {
            $featureLabels += "epic:" + (Normalize-Label $epic)
        }

        $featureNumber = Create-IssueIfMissing -RepoName $Repo -Title $featureTitle -Body $featureBody -Labels $featureLabels
        $featureMap[$featureKey] = $featureNumber

        if ($epicTitle -and $epicToFeatureNumbers.ContainsKey($epicTitle) -and $featureNumber) {
            [void]$epicToFeatureNumbers[$epicTitle].Add($featureNumber)
        }
    }

    if (-not $featureToStoryNumbers.ContainsKey($featureKey)) {
        $featureToStoryNumbers[$featureKey] = New-Object System.Collections.ArrayList
    }
}

foreach ($row in $rows) {
    $epic = "$($row.Epic)".Trim()
    $release = "$($row.Release)".Trim()
    $feature = "$($row.Feature)".Trim()
    $storyTitleRaw = "$($row.'User Story title')".Trim()
    $tshirtSize = "$($row.'T-Shirt size')".Trim()

    if ([string]::IsNullOrWhiteSpace($storyTitleRaw)) {
        Write-Warning "Skipped row with empty User Story title."
        continue
    }

    $featureKey = "$epic||$feature"
    $featureTitle = if ([string]::IsNullOrWhiteSpace($epic)) {
        "FEATURE: $feature"
    } else {
        "FEATURE: $epic / $feature"
    }

    $storyTitle = if (-not [string]::IsNullOrWhiteSpace($feature)) {
        "STORY: $feature / $storyTitleRaw"
    }
    elseif (-not [string]::IsNullOrWhiteSpace($epic)) {
        "STORY: $epic / $storyTitleRaw"
    }
    else {
        "STORY: $storyTitleRaw"
    }

    $featureNumber = if ($featureMap.ContainsKey($featureKey)) { $featureMap[$featureKey] } else { $null }

    $labels = @("story")

    if (-not [string]::IsNullOrWhiteSpace($release)) {
        $labels += "release:" + (Normalize-Label $release)
    }

    if (-not [string]::IsNullOrWhiteSpace($tshirtSize)) {
        $labels += "size:" + (Normalize-Label $tshirtSize)
    }

    if (-not [string]::IsNullOrWhiteSpace($epic)) {
        $labels += "epic:" + (Normalize-Label $epic)
    }

    if (-not [string]::IsNullOrWhiteSpace($feature)) {
        $labels += "feature:" + (Normalize-Label $feature)
    }

    $storyBody = @"
Imported from CSV

## Type
User Story

## Epic
$epic

## Feature
$feature

## Parent Issue
$(if ($featureNumber) { "#$featureNumber" } else { "" })

## Release
$release

## T-Shirt size
$tshirtSize

## Original title
$storyTitleRaw
"@

    $storyNumber = Create-IssueIfMissing -RepoName $Repo -Title $storyTitle -Body $storyBody -Labels $labels

    if ($featureToStoryNumbers.ContainsKey($featureKey) -and $storyNumber) {
        [void]$featureToStoryNumbers[$featureKey].Add($storyNumber)
    }
}

foreach ($epicTitle in $epicToFeatureNumbers.Keys) {
    $epicNumber = $epicMap[$epicTitle]
    $children = @($epicToFeatureNumbers[$epicTitle] | Select-Object -Unique)

    if ($epicNumber) {
        Update-ManagedChildrenSection `
            -RepoName $Repo `
            -ParentIssueNumber $epicNumber `
            -SectionTitle "Features" `
            -ChildIssueNumbers $children
    }
}

foreach ($featureKey in $featureToStoryNumbers.Keys) {
    $featureNumber = $featureMap[$featureKey]
    $children = @($featureToStoryNumbers[$featureKey] | Select-Object -Unique)

    if ($featureNumber) {
        Update-ManagedChildrenSection `
            -RepoName $Repo `
            -ParentIssueNumber $featureNumber `
            -SectionTitle "User Stories" `
            -ChildIssueNumbers $children
    }
}

Write-Host "Import completed successfully."
