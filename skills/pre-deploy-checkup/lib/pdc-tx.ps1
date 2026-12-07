param(
    [Parameter(Position=0)][string]$Verb,
    [string]$RunDir,
    [string]$TargetRoot,
    [string]$ManifestPath,
    [string]$BatchId,
    [int]$Epoch=-1,
    [string[]]$Exclude,
    [string]$Reason,
    [string]$PassId
)

$script:PdcLibRoot=Split-Path -Parent $MyInvocation.MyCommand.Path
. ([System.IO.Path]::Combine($script:PdcLibRoot,'pdc-common.ps1'))
. ([System.IO.Path]::Combine($script:PdcLibRoot,'pdc-journal.ps1'))
. ([System.IO.Path]::Combine($script:PdcLibRoot,'pdc-epoch.ps1'))
. ([System.IO.Path]::Combine($script:PdcLibRoot,'pdc-transaction.ps1'))
. ([System.IO.Path]::Combine($script:PdcLibRoot,'pdc-restore.ps1'))

function Initialize-PdcRun {
    param([string]$TargetRoot,[string]$RunDir,[int]$FreshnessBudget=2,[string[]]$Exclude)
    $target=Get-PdcCanonicalRoot $TargetRoot
    if(-not [System.IO.Directory]::Exists($target)){throw "Target root not found: $target"}
    if([string]::IsNullOrWhiteSpace($RunDir)){$RunDir=[System.IO.Path]::Combine($env:TEMP,"pre-deploy-$([guid]::NewGuid().ToString('N'))")}
    $RunDir=Get-PdcCanonicalRoot $RunDir
    if(Test-PdcPathOverlap -Left $target -Right $RunDir){throw 'Run directory and target root must not overlap'}
    $lock=$null
    try{
        $lock=Enter-PdcRunLock -RunDir $RunDir -TargetRoot $target -InitializeBinding -NoRecovery
        [void][System.IO.Directory]::CreateDirectory($RunDir)
        $runId=(Split-Path -Leaf $RunDir)
        if($runId -like 'pre-deploy-*'){$runId=$runId.Substring(11)}
        $exclusionPolicy=@(ConvertTo-PdcExclusionPolicy $Exclude)
        $state=[ordered]@{run_id=$runId
            target_root=$target
            current_epoch=-1
            created_utc=[DateTime]::UtcNow.ToString('o')
            exclusion_policy=$exclusionPolicy
            freshness_budget=[ordered]@{limit=$FreshnessBudget
                passes=[ordered]@{}}}
        Write-PdcDurableJsonFile -Path ([System.IO.Path]::Combine($RunDir,'run.json')) -Value $state
        try{$git=& git -C $target status --short --untracked-files=all 2>$null
            if($LASTEXITCODE -eq 0){
                [System.IO.File]::WriteAllLines([System.IO.Path]::Combine($RunDir,'dirty-state.txt'),@($git),(New-Object System.Text.UTF8Encoding($false)))
            }}catch{}
        $excluded=@(Get-PdcOutOfScopePaths -TargetRoot $target -Exclude $exclusionPolicy)
        Write-PdcDurableJsonFile -Path ([System.IO.Path]::Combine($RunDir,'excluded-inventory.json')) -Value @{paths=$excluded}
        [void](Add-PdcJournalRecord -RunDir $RunDir -Type 'RUN_START' -Data @{run_id=$runId
                target_root=$target
                freshness_budget=$FreshnessBudget})
        [pscustomobject]@{Status='OK'
            RunId=$runId
            RunDir=$RunDir
            TargetRoot=$target}
    }catch{if($null -ne $lock){Set-PdcLockBindingState $lock 'abandoned' $_.Exception.Message}
        throw}finally{Exit-PdcRunLock $lock}
}

function Get-PdcStatus {param([string]$RunDir) $r=Read-PdcRunState $RunDir
    $j=Get-PdcJournalState $RunDir
    [pscustomobject]@{Status='OK'
        Run=$r
        Records=$j.Records.Count
        Batches=$j.BatchLabels.Keys
        Stacks=$j.Stacks}}

function Invoke-PdcCli {
    param([string]$Verb,[string]$RunDir,[string]$TargetRoot,[string]$ManifestPath,[string]$BatchId,[int]$Epoch=-1,[string[]]$Exclude,[string]$Reason,[string]$PassId)
    switch($Verb){
        'init-run'{Initialize-PdcRun -TargetRoot $TargetRoot -RunDir $RunDir -Exclude $Exclude}
        'new-epoch'{New-PdcEpoch -TargetRoot $TargetRoot -RunDir $RunDir}
        'check-freshness'{if($Epoch -lt 0){$Epoch=[int](Read-PdcRunState $RunDir).current_epoch}
            # F33: the retry budget is per pass; without a pass id every caller shares 'default'.
            if([string]::IsNullOrWhiteSpace($PassId)){$PassId='default'}
            Test-PdcEpochFreshness -RunDir $RunDir -Epoch $Epoch -PassId $PassId}
        'preflight'{Invoke-PdcBatchPreflight -RunDir $RunDir -ManifestPath $ManifestPath}
        'apply'{Invoke-PdcBatchApply -RunDir $RunDir -ManifestPath $ManifestPath}
        'reverse'{Invoke-PdcBatchReverse -RunDir $RunDir -BatchId $BatchId}
        'recover'{Invoke-PdcRecovery -RunDir $RunDir}
        'owned-set'{Get-PdcOwnedChangeSet -RunDir $RunDir}
        'restore'{Invoke-PdcWholeRunRestore -RunDir $RunDir}
        'status'{Get-PdcStatus -RunDir $RunDir}
        'close-run'{Invoke-PdcCloseRun -RunDir $RunDir -Reason $Reason}
        'abandon-binding'{Invoke-PdcAbandonBinding -TargetRoot $TargetRoot -ReplacementRunDir $RunDir -Reason $Reason}
        default{throw "Unknown verb: $Verb"}
    }
}

if($MyInvocation.InvocationName -ne '.'){
    try{
        # F35: `powershell -File` cannot pass an array, so `-Exclude a,b,c` arrives as the one name 'a,b,c' and the
        # run would exclude nothing at all. The CLI takes a comma-separated list; the library takes a real array.
        # An empty element is refused rather than dropped: a list that silently shrinks to nothing would replace
        # the defaults with no exclusions. A name containing a comma cannot be passed through the CLI.
        if($PSBoundParameters.ContainsKey('Exclude')){$names=@(@($Exclude)|ForEach-Object{$_ -split ','})
            if(@($names|Where-Object{[string]::IsNullOrWhiteSpace($_)}).Count -gt 0){throw 'Empty exclusion name in -Exclude'}
            $PSBoundParameters['Exclude']=$names}
        $result=Invoke-PdcCli @PSBoundParameters
        $result|ConvertTo-Json -Depth 30 -Compress
        if(@('STALE','HALTED','PARTIAL','BLOCKED','COMPENSATED','RETRY','REFUSED','RECOVERY_REQUIRED') -contains [string]$result.Status){exit 1}else{exit 0}
    }catch{[Console]::Error.WriteLine($_.Exception.Message)
        [pscustomobject]@{Status='ERROR'
            Message=$_.Exception.Message}|ConvertTo-Json -Compress
        exit 2}
}
