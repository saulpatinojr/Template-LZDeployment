#Requires -Version 7.0
<#
.SYNOPSIS
    Action pinning policy for BOTH workflow trees.
.DESCRIPTION
    A workflow action must be pinned to a full commit SHA, so nobody can change
    what runs by moving a tag. This check reads every `uses:` line in
    .github/workflows/ (the live workflows) and in
    factory/templates/.github/workflows/ (the ones a generated repository gets)
    and fails when:

      1. an action is not on the approved list below;
      2. a reference is not a full 40-character commit SHA;
      3. the live workflows use two different SHAs for one action;
      4. a template uses a different SHA from the live workflows.

    The live workflows ARE the record of the current SHA. Until 2026-12-23 this
    file kept a second copy of every SHA, and Dependabot (which only edits
    workflows) failed this check on every update until someone copied the new
    SHA here by hand (#149). The review step is the pull request itself.

    Rule 4 stays strict on purpose: the templates once fell a whole action
    generation behind without anything failing (corpus-live-reconciliation
    plan, finding (b)). Dependabot cannot read *.tmpl files, so when it moves an
    action the templates also use, copy the new line into the template.
.PARAMETER Root
    Repository root to check. Only the tests pass this.
.NOTES
    Local composite actions (./...) and docker:// references are exempt.
#>
param([string]$Root)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ── Approved actions ─────────────────────────────────────────────────────────
# Names only. Adding one is a reviewed decision; its SHA lives in the workflow.
$APPROVED_ACTIONS = @(
    'actions/checkout'
    'actions/configure-pages'
    'actions/dependency-review-action'
    'actions/deploy-pages'
    'actions/download-artifact'
    'actions/github-script'
    'actions/upload-artifact'
    'actions/upload-pages-artifact'
    'azure/login'
    'hashicorp/setup-terraform'
    'terraform-linters/setup-tflint'
    'trufflesecurity/trufflehog'
)
# ─────────────────────────────────────────────────────────────────────────────

$repo = if ($Root) { (Resolve-Path $Root).Path } else { (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path }
$trees = [ordered]@{
    live     = Join-Path $repo '.github/workflows'
    template = Join-Path $repo 'factory/templates/.github/workflows'
}
$findings = [System.Collections.Generic.List[object]]::new()
$references = [System.Collections.Generic.List[object]]::new()

function Add-Finding($At, [string]$Problem, [string]$Fix) {
    $findings.Add([pscustomobject]@{
        file = $At.file; line = $At.line; reference = $At.reference; problem = $Problem; fix = $Fix
    })
}

foreach ($tree in $trees.Keys) {
    foreach ($file in @(Get-ChildItem $trees[$tree] -Recurse -File -Include *.yml,*.yaml,*.tmpl)) {
        $lineNumber = 0
        foreach ($line in @(Get-Content $file.FullName)) {
            $lineNumber++
            if ($line -notmatch '^\s*(-\s*)?uses:\s*[''"]?(?<reference>[^\s#''"]+)') { continue }
            $reference = $Matches.reference
            if ($reference.StartsWith('./') -or $reference.StartsWith('docker://')) { continue }

            $at = [pscustomobject]@{
                tree = $tree
                file = $file.FullName.Substring($repo.Length).TrimStart('\', '/')
                line = $lineNumber; reference = $reference; action = ''; sha = ''
            }
            if ($reference -notmatch '^(?<action>[^@]+)@(?<ref>.+)$') {
                Add-Finding $at 'Unparseable action reference' 'write it as <action>@<full commit SHA>'
                continue
            }
            $at.action = $Matches.action
            $at.sha = $Matches.ref

            if ($at.action -cnotin $APPROVED_ACTIONS) {
                Add-Finding $at 'Action is not on the approved list' "review it, then add '$($at.action)' to `$APPROVED_ACTIONS in factory/ci/Test-ActionPins.ps1"
                continue
            }
            if ($at.sha -cnotmatch '^[0-9a-f]{40}$') {
                Add-Finding $at 'Not pinned to a full commit SHA' "git ls-remote --tags https://github.com/$($at.action)"
                continue
            }
            $references.Add($at)
        }
    }
}

# One SHA per action. The live workflows say which; templates follow.
foreach ($group in @($references | Group-Object action)) {
    $live = @($group.Group | Where-Object tree -eq 'live')
    $current = if ($live.Count -gt 0) { $live } else { @($group.Group) }
    $shas = @($current.sha | Sort-Object -Unique)
    if ($shas.Count -gt 1) {
        foreach ($at in $current) { Add-Finding $at 'One action, two SHAs' 'use the same SHA in every workflow' }
        continue
    }
    foreach ($at in @($group.Group | Where-Object { $_.sha -cne $shas[0] })) {
        Add-Finding $at 'Template is behind the live workflows' "$($at.action)@$($shas[0])"
    }
}

if ($findings.Count -gt 0) {
    $findings | Format-List | Out-String | Write-Host
    throw 'Action references that break the pinning policy detected.'
}
Write-Host ("Action pinning policy passed: {0} references, {1} actions, one SHA each." -f
    $references.Count, @($references | Group-Object action).Count)
