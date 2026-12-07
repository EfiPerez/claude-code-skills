function Get-PdcOutOfScopePaths {
    param([string]$TargetRoot,[string[]]$Exclude)
    if($null -eq $Exclude){$Exclude=@(Get-PdcDefaultExclusions)}
    $root=Get-PdcCanonicalRoot $TargetRoot
    $result=New-Object System.Collections.ArrayList
    foreach($file in @(Get-ChildItem -LiteralPath $root -Recurse -Force -File -ErrorAction Stop)){
        $rel=$file.FullName.Substring($root.Length).TrimStart('\','/')
        $parts=@($rel -split '[\\/]')
        $outside=$false
        if($parts.Count -gt 1){foreach($part in $parts[0..($parts.Count-2)]){if(Test-PdcExcludedName -Name $part -Exclude $Exclude){$outside=$true}}}
        if($outside){[void]$result.Add(($rel -replace '\\','/'))}}
    @($result|Sort-Object -Unique)
}

# Every apply stage this run's journal says could exist and still does, with the identity PATH_STAGED
# recorded for it (blank when none). Stages are excluded from every manifest, so without this a stage left
# by a halted batch would survive a reported RESTORED unseen (F31).
function Get-PdcWorkflowStages {
    param([string]$RunDir,[string]$Root)
    $records=@(Read-PdcJournal $RunDir)
    $ids=@{}
    foreach($record in @($records|Where-Object{$_.type -eq 'PATH_STAGED'})){$ids[[string]$record.mutation_id]=[string]$record.file_id}
    $rootCanonical=Get-PdcCanonicalRoot $Root
    foreach($prepared in @($records|Where-Object{$_.type -eq 'BATCH_PREPARED'})){$tx=[string]$prepared.transaction_id
        $items=@($prepared.items)
        for($i=0;$i -lt $items.Count;$i++){$item=$items[$i]
            if($item.op -eq 'delete'){continue}
            $target=Resolve-PdcTargetPath $Root ([string]$item.path)
            $stage=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-$tx-$i.new")
            $presence=Get-PdcPathPresence $stage
            if($presence -eq 'absent'){continue}
            [pscustomobject]@{Path=($stage.Substring($rootCanonical.Length).TrimStart('\','/') -replace '\\','/')
                FullPath=$stage
                FileId=[string]$ids[[string]$item.mutation_id]
                Presence=$presence}}}
}

function Get-PdcNotRestorableReport {
    param([string]$RunDir,[string]$TargetRoot,[string[]]$Exclude)
    $start=@()
    $inventory=[System.IO.Path]::Combine($RunDir,'excluded-inventory.json')
    if([System.IO.File]::Exists($inventory)){$start=@((Get-Content -Raw -LiteralPath $inventory|ConvertFrom-Json).paths)}
    $current=@(Get-PdcOutOfScopePaths $TargetRoot $Exclude)
    $stages=@(Get-PdcWorkflowStages $RunDir $TargetRoot|ForEach-Object{$_.Path})
    $all=@(@($start)+@($current)+@($stages)|Sort-Object -Unique)
    $details=foreach($path in $all){[pscustomobject]@{path=$path
            status=if($stages -contains $path){'unproven_stage_left_in_place'}elseif($current -contains $path){'present'}else{'missing'}}}
    [pscustomobject]@{Paths=$all
        Details=@($details)}
}

function Stop-PdcRestore {
    param([string]$RunDir,[string]$Reason,[string[]]$Paths)
    if(@(Read-PdcJournal $RunDir|Where-Object{$_.type -eq 'RESTORE_HALTED'}).Count -eq 0){[void](Add-PdcJournalRecord $RunDir 'RESTORE_HALTED' @{reason=$Reason
                paths=@($Paths)})}
    [pscustomobject]@{Status='HALTED'
        Reason=$Reason
        Paths=@($Paths)}
}

function Save-PdcPreservedPath {
    param([string]$RunDir,[string]$Path,[string]$Source,[string]$Sha256,[hashtable]$TestHooks,[string]$Prefix='current')
    $existing=@(Read-PdcJournal $RunDir|Where-Object{$_.type -eq 'PATH_PRESERVED' -and $_.path -eq $Path -and $_.sha256 -eq $Sha256})
    foreach($record in $existing){
        if([System.IO.File]::Exists([string]$record.preserved_path)-and (Get-PdcSha256 ([string]$record.preserved_path))-eq $Sha256){
            return [string]$record.preserved_path
        }
    }
    $dest=[System.IO.Path]::Combine($RunDir,'preserved-edits',$Prefix,$Path.Replace('/',[System.IO.Path]::DirectorySeparatorChar))
    if([System.IO.File]::Exists($dest)){
        $dest=[System.IO.Path]::Combine($RunDir,'preserved-edits',"$Prefix-$([guid]::NewGuid().ToString('N'))",$Path.Replace('/',
            [System.IO.Path]::DirectorySeparatorChar))
    }
    Copy-PdcFileDurable $Source $dest -CreateNew
    if((Get-PdcSha256 $dest)-ne $Sha256){throw "Preserved copy validation failed: $Path"}
    [void](Add-PdcJournalRecord $RunDir 'PATH_PRESERVED' @{path=$Path
            sha256=$Sha256
            preserved_path=$dest})
    Invoke-PdcTestHook $TestHooks 'AfterPathPreserved' ([pscustomobject]@{Path=$Path
            PreservedPath=$dest
            Sha256=$Sha256})
    $dest
}

function Get-PdcPreservedReport {
    param([string]$RunDir)
    @((Read-PdcJournal $RunDir|Where-Object{$_.type -eq 'PATH_PRESERVED'}|ForEach-Object{$_.path})|Sort-Object -Unique)
}

function Test-PdcSnapshotSources {
    param([string]$RunDir,$Snapshot)
    $bad=New-Object System.Collections.ArrayList
    foreach($key in $Snapshot.Keys){$source=[System.IO.Path]::Combine($RunDir,'epochs','epoch-0','files',$key.Replace('/',
        [System.IO.Path]::DirectorySeparatorChar))
        if(-not [System.IO.File]::Exists($source)-or (Get-PdcSha256 $source)-ne $Snapshot[$key].sha256){[void]$bad.Add($key)}}
    @($bad)
}

function Complete-PdcRestoreDisplacement {
    param([string]$RunDir,$Record,[string]$SnapshotHash,[hashtable]$TestHooks)
    $backup=[string]$Record.backup_path
    $target=[string]$Record.target_path
    $path=[string]$Record.path
    $operation=[string]$Record.operation_id
    $records=@(Read-PdcJournal $RunDir)
    if(@($records|Where-Object{$_.type -eq 'RESTORE_PATH_CLEANED' -and $_.operation_id -eq $operation}).Count -gt 0){return [pscustomobject]@{Status='OK'}}
    $hasBackup=-not [string]::IsNullOrWhiteSpace($backup) -and [System.IO.File]::Exists($backup)
    $verified=@($records|Where-Object{$_.type -eq 'RESTORE_PATH_VERIFIED' -and $_.operation_id -eq $operation}).Count -gt 0
    # F1: with no backup and no VERIFIED record, a destination still in its pre-mutation state means the
    # crash came before the mutation. Close the operation; the later passes redo it under a new operation id.
    if(-not $hasBackup -and -not $verified){$expectedDisplaced=[string]$Record.expected_displaced_sha256
        $notStarted=if([string]::IsNullOrWhiteSpace($expectedDisplaced)){
            -not [System.IO.File]::Exists($target)
        }else{
            [System.IO.File]::Exists($target)-and (Get-PdcSha256 $target)-eq $expectedDisplaced
        }
        if($notStarted){[void](Add-PdcJournalRecord $RunDir 'RESTORE_PATH_CLEANED' @{operation_id=$operation
                    path=$path
                    outcome='not_started'})
            return [pscustomobject]@{Status='NOT_STARTED'}}
    }
    if($hasBackup){
        $actual=Get-PdcSha256 $backup
        if([string]::IsNullOrWhiteSpace($SnapshotHash)-or $actual -ne $SnapshotHash){
            [void](Save-PdcPreservedPath $RunDir $path $backup $actual $TestHooks 'late-displaced')
        }
        if($actual-ne [string]$Record.expected_displaced_sha256){return Stop-PdcRestore $RunDir 'restore_displaced_validation_mismatch' @($path)}
        if(@($records|Where-Object{
                    $_.type -eq 'BACKUP_VALIDATED' -and $_.operation_id -eq $operation
                }).Count -eq 0){[void](Add-PdcJournalRecord $RunDir 'BACKUP_VALIDATED' @{batch_id='__restore__'
                    transaction_id='__restore__'
                    operation_id=$operation
                    path=$path
                    backup_path=$backup
                    sha256=$actual})}
    }elseif(-not [string]::IsNullOrWhiteSpace($backup)-and -not $verified){
        # A missing backup after RESTORE_PATH_VERIFIED is finished cleanup (deleted just before CLEANED); only
        # without that record is it genuinely unexplained.
        return Stop-PdcRestore $RunDir 'restore_displacement_backup_missing' @($path)
    }
    $destinationValid=if($Record.type -eq 'RESTORE_PATH_DELETING'){
        -not [System.IO.File]::Exists($target)-and -not [System.IO.Directory]::Exists($target)
    }else{
        [System.IO.File]::Exists($target)-and (Get-PdcSha256 $target)-eq $SnapshotHash
    }
    if(-not $destinationValid){return Stop-PdcRestore $RunDir 'restore_destination_validation_failed' @($path)}
    if(-not $verified){[void](Add-PdcJournalRecord $RunDir 'RESTORE_PATH_VERIFIED' @{batch_id='__restore__'
                transaction_id='__restore__'
                operation_id=$operation
                path=$path
                snapshot_sha256=$SnapshotHash})}
    if($hasBackup){[System.IO.File]::Delete($backup)}
    [void](Add-PdcJournalRecord $RunDir 'RESTORE_PATH_CLEANED' @{operation_id=$operation
            path=$path})
    [pscustomobject]@{Status='OK'}
}

function Invoke-PdcRestoreFileDelete {
    param([string]$RunDir,[string]$Root,[string]$Path,[hashtable]$TestHooks)
    $target=Resolve-PdcTargetPath $Root $Path
    if(-not [System.IO.File]::Exists($target)){return [pscustomobject]@{Status='OK'}}
    $guard=$null
    try{$guard=Enter-PdcPathGuard $Root $target
        $expected=Get-PdcSha256 $target
        $backup=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-restore-delete-$([guid]::NewGuid().ToString('N')).bak")
        $operation=[guid]::NewGuid().ToString('D')
        $record=Add-PdcJournalRecord $RunDir 'RESTORE_PATH_DELETING' @{batch_id='__restore__'
            transaction_id='__restore__'
            operation_id=$operation
            path=$Path
            target_path=$target
            backup_path=$backup
            expected_displaced_sha256=$expected
            snapshot_sha256=$null}
        [System.IO.File]::Move($target,$backup)
        Complete-PdcRestoreDisplacement $RunDir $record $null $TestHooks
    }finally{Exit-PdcPathGuard $guard}
}

function Get-PdcRestoreStateFailures {
    param([string]$Root,$Snapshot,[string[]]$SnapshotDirectories,[string[]]$Exclude)
    $final=Get-PdcManifest $Root $Exclude
    $finalDirs=@(Get-PdcScopeDirectories $Root $Exclude)
    $failed=New-Object System.Collections.ArrayList
    foreach($key in $Snapshot.Keys){if(-not $final.Contains($key)-or $final[$key].sha256-ne $Snapshot[$key].sha256){[void]$failed.Add($key)}}
    foreach($key in $final.Keys){if(-not $Snapshot.ContainsKey($key)){[void]$failed.Add($key)}}
    foreach($dir in $SnapshotDirectories){if($finalDirs -notcontains $dir){[void]$failed.Add($dir)}}
    foreach($dir in $finalDirs){if($SnapshotDirectories -notcontains $dir){[void]$failed.Add($dir)}}
    @($failed|Sort-Object -Unique)
}

function Save-PdcRestoreDrift {
    param([string]$RunDir,[string]$Root,$Snapshot,[hashtable]$TestHooks,[string[]]$Exclude)
    $live=Get-PdcManifest $Root $Exclude
    foreach($key in $live.Keys){$snapshotHash=if($Snapshot.ContainsKey($key)){[string]$Snapshot[$key].sha256}else{$null}
        if([string]::IsNullOrWhiteSpace($snapshotHash)-or $live[$key].sha256 -ne $snapshotHash){$target=Resolve-PdcTargetPath $Root $key
            [void](Save-PdcPreservedPath $RunDir $key $target ([string]$live[$key].sha256) $TestHooks 'terminal-drift')}}
}

function Invoke-PdcWholeRunRestore {
    param([string]$RunDir,[switch]$Resume,$LockContext,[hashtable]$TestHooks,[string[]]$Exclude)
    $lock=$null
    try{
        if($null -ne $LockContext){Assert-PdcLockContext $RunDir $LockContext}else{$lock=Enter-PdcRunLock -RunDir $RunDir -TestHooks $TestHooks}
        if(-not $Resume){Assert-PdcRunActive $RunDir}
        $Exclude=@(Resolve-PdcRunExclusions -RunDir $RunDir -Exclude $Exclude)
        $integrity=Test-PdcEpochMetadataIntegrity $RunDir 0
        if(-not $integrity.Valid){[void](Add-PdcJournalRecord $RunDir 'EPOCH_METADATA_INVALID' @{epoch=0
                    paths=$integrity.Paths})
            return [pscustomobject]@{Status='HALTED'
                Reason='epoch_metadata_integrity_failed'
                Paths=$integrity.Paths}}
        $run=Read-PdcRunState $RunDir
        $root=[string]$run.target_root
        $snapshot=ConvertTo-PdcDictionary (Get-PdcEpochManifest $RunDir 0)
        $snapshotDirs=@(Get-PdcEpochTopology $RunDir 0)
        $journal=Get-PdcJournalState $RunDir
        $prepared=@($journal.Records|Where-Object{$_.type -eq 'RESTORE_PREPARED'})
        if($Resume -and $prepared.Count -gt 0){$plan=@($prepared[-1].items)
            $snapshotDirs=@($prepared[-1].directories)}else{$live=Get-PdcManifest $root $Exclude
            $keys=New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            foreach($k in $snapshot.Keys){[void]$keys.Add($k)}
            foreach($k in $live.Keys){[void]$keys.Add($k)}
            $plan=New-Object System.Collections.ArrayList
            foreach($k in $keys){$current=if($live.Contains($k)){$live[$k].sha256}else{$null}
                $snap=if($snapshot.ContainsKey($k)){$snapshot[$k].sha256}else{$null}
                $stack=if($journal.Stacks.ContainsKey($k)){@($journal.Stacks[$k])}else{@()}
                [void]$plan.Add([ordered]@{path=$k
                        action=if($snapshot.ContainsKey($k)){'replace'}else{'delete'}
                        current_sha256=$current
                        snapshot_sha256=$snap
                        active_transactions=$stack})}
            [void](Add-PdcJournalRecord $RunDir 'RESTORE_PREPARED' @{epoch=0
                    items=@($plan)
                    directories=$snapshotDirs})
            Invoke-PdcTestHook $TestHooks 'AfterRestorePrepared' ([pscustomobject]@{Plan=@($plan)})}
        $badSources=@(Test-PdcSnapshotSources $RunDir $snapshot)
        if($badSources.Count -gt 0){return Stop-PdcRestore $RunDir 'snapshot_source_validation_failed' $badSources}
        $liveNow=Get-PdcManifest $root $Exclude
        $planKeys=New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach($item in @($plan)){[void]$planKeys.Add([string]$item.path)}
        $extended=New-Object System.Collections.ArrayList
        foreach($key in $liveNow.Keys){if(-not $planKeys.Contains($key)){$new=[pscustomobject]@{path=$key
                    action='delete'
                    current_sha256=$liveNow[$key].sha256
                    snapshot_sha256=$null
                    active_transactions=@()}
                $plan+=@($new)
                [void]$extended.Add($new)}}
        if($extended.Count -gt 0){[void](Add-PdcJournalRecord $RunDir 'RESTORE_SCOPE_EXTENDED' @{items=@($extended)})}
        foreach($item in @($plan)){$target=Resolve-PdcTargetPath $root ([string]$item.path)
            if([System.IO.File]::Exists($target)){$current=Get-PdcSha256 $target
                if($current-ne [string]$item.snapshot_sha256){[void](Save-PdcPreservedPath $RunDir ([string]$item.path) $target $current $TestHooks)}}}
        $preserved=Get-PdcPreservedReport $RunDir
        [void](Add-PdcJournalRecord $RunDir 'PRESERVE_COMPLETE' @{paths=$preserved})
        $pending=@(Read-PdcJournal $RunDir|Where-Object{$_.type -in @('RESTORE_PATH_APPLYING','RESTORE_PATH_DELETING')})
        foreach($record in $pending){$cleaned=@(Read-PdcJournal $RunDir|Where-Object{
                    $_.type -eq 'RESTORE_PATH_CLEANED' -and $_.operation_id -eq $record.operation_id
                }).Count -gt 0
            if(-not $cleaned){$done=Complete-PdcRestoreDisplacement $RunDir $record ([string]$record.snapshot_sha256) $TestHooks
                if($done.Status-eq 'HALTED'){return $done}}}
        $liveFiles=Get-PdcManifest $root $Exclude
        $extra=@($liveFiles.Keys|Where-Object{-not $snapshot.ContainsKey($_)}|Sort-Object {($_ -split '/').Count} -Descending)
        foreach($path in $extra){$deleted=Invoke-PdcRestoreFileDelete $RunDir $root $path $TestHooks
            if($deleted.Status-eq 'HALTED'){return $deleted}}
        $liveDirs=@(Get-PdcScopeDirectories $root $Exclude)
        foreach($dir in @($liveDirs|Where-Object{
                    $snapshotDirs -notcontains $_
                }|Sort-Object {
                    ($_ -split '/').Count
                } -Descending)){$full=Resolve-PdcTargetPath $root $dir
            if([System.IO.Directory]::Exists($full)){if(@(Get-ChildItem -LiteralPath $full -Force).Count -gt 0){
                    return Stop-PdcRestore $RunDir 'topology_conflict_not_empty' @($dir)
                }
                $operation=[guid]::NewGuid().ToString('D')
                [void](Add-PdcJournalRecord $RunDir 'RESTORE_DIRECTORY_DELETING' @{operation_id=$operation
                        path=$dir})
                Remove-PdcGuardedDirectory -TargetRoot $root -Path $full -TestHooks $TestHooks}}
        foreach($dir in @($snapshotDirs|Sort-Object @{Expression={($_ -split '/').Count}},@{Expression={$_}})){$full=Resolve-PdcTargetPath $root $dir
            if([System.IO.File]::Exists($full)){return Stop-PdcRestore $RunDir 'topology_file_conflict' @($dir)}
            if(-not [System.IO.Directory]::Exists($full)){$operation=[guid]::NewGuid().ToString('D')
                [void](Add-PdcJournalRecord $RunDir 'RESTORE_DIRECTORY_CREATING' @{operation_id=$operation
                        path=$dir})
                New-PdcGuardedDirectory -TargetRoot $root -Path $full -TestHooks $TestHooks}}
        foreach($item in @($plan|Where-Object{
                    $_.action -eq 'replace'
                }|Sort-Object @{Expression={
                        ($_.path -split '/').Count
                    }},@{Expression={
                        $_.path
                    }})){$path=[string]$item.path
            $target=Resolve-PdcTargetPath $root $path
            $source=[System.IO.Path]::Combine($RunDir,'epochs','epoch-0','files',$path.Replace('/',[System.IO.Path]::DirectorySeparatorChar))
            $expected=[string]$item.snapshot_sha256
            if((Get-PdcSha256 $source)-ne $expected){return Stop-PdcRestore $RunDir 'snapshot_source_validation_failed' @($path)}
            if([System.IO.File]::Exists($target)-and (Get-PdcSha256 $target)-eq $expected){continue}
            $guard=$null
            try{$guard=Enter-PdcPathGuard $root $target
                $stage=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-restore-$([guid]::NewGuid().ToString('N')).new")
                Copy-PdcFileDurable $source $stage -CreateNew
                if((Get-PdcSha256 $stage)-ne $expected){return Stop-PdcRestore $RunDir 'snapshot_stage_validation_failed' @($path)}
                Invoke-PdcTestHook $TestHooks 'BeforeRestoreDisplacement' ([pscustomobject]@{Path=$path
                        Target=$target
                        Stage=$stage})
                if([System.IO.File]::Exists($target)){$before=Get-PdcSha256 $target
                    $backup=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-restore-$([guid]::NewGuid().ToString('N')).bak")
                    $operation=[guid]::NewGuid().ToString('D')
                    $record=Add-PdcJournalRecord $RunDir 'RESTORE_PATH_APPLYING' @{batch_id='__restore__'
                        transaction_id='__restore__'
                        operation_id=$operation
                        path=$path
                        target_path=$target
                        backup_path=$backup
                        expected_displaced_sha256=$before
                        snapshot_sha256=$expected}
                    [System.IO.File]::Replace($stage,$target,$backup,$true)
                    $done=Complete-PdcRestoreDisplacement $RunDir $record $expected $TestHooks
                    if($done.Status-eq 'HALTED'){return $done}}
                else{$operation=[guid]::NewGuid().ToString('D')
                    $record=Add-PdcJournalRecord $RunDir 'RESTORE_PATH_APPLYING' @{batch_id='__restore__'
                        transaction_id='__restore__'
                        operation_id=$operation
                        path=$path
                        target_path=$target
                        backup_path=''
                        expected_displaced_sha256=''
                        snapshot_sha256=$expected}
                    [System.IO.File]::Move($stage,$target)
                    $done=Complete-PdcRestoreDisplacement $RunDir $record $expected $TestHooks
                    if($done.Status-eq 'HALTED'){return $done}}
            }finally{Exit-PdcPathGuard $guard}
        }
        # F31: remove every apply stage provably ours (through an identity-checked handle); preserve any other,
        # which Get-PdcNotRestorableReport then reports as left in place rather than letting RESTORED hide it.
        $leftovers=@(Get-PdcWorkflowStages $RunDir $root)
        $unknownStages=@($leftovers|Where-Object{$_.Presence -eq 'unknown'}|ForEach-Object{$_.Path})
        if($unknownStages.Count -gt 0){return Stop-PdcRestore $RunDir 'stage_state_unknown' $unknownStages}
        foreach($leftover in $leftovers){
            if(-not (Remove-PdcOwnedFile $leftover.FullPath $leftover.FileId)-and (Get-PdcPathPresence $leftover.FullPath)-eq 'present'){
                [void](Save-PdcPreservedPath $RunDir $leftover.Path $leftover.FullPath (Get-PdcSha256 $leftover.FullPath) $TestHooks 'unproven-stage')
            }}
        Invoke-PdcTestHook $TestHooks 'BeforeRestoreFinalVerification' ([pscustomobject]@{TargetRoot=$root})
        $failed=@(Get-PdcRestoreStateFailures $root $snapshot $snapshotDirs $Exclude)
        if($failed.Count -gt 0){return Stop-PdcRestore $RunDir 'restore_post_verification_failed' $failed}
        $active=Get-PdcJournalState $RunDir
        foreach($entry in @($active.Batches.GetEnumerator())){$tx=[string]$entry.Key
            $paths=New-Object System.Collections.ArrayList
            foreach($stack in $active.Stacks.GetEnumerator()){if($stack.Value -contains $tx){[void]$paths.Add($stack.Key)}}
            if($paths.Count -gt 0){[void](Add-PdcJournalRecord $RunDir 'BATCH_REVERSED_BY_RESTORE' @{batch_id=[string]$entry.Value.Prepared.batch_id
                        transaction_id=$tx
                        paths=@($paths)})
                Invoke-PdcTestHook $TestHooks 'AfterRestoreBatchUnwind' ([pscustomobject]@{BatchId=[string]$entry.Value.Prepared.batch_id
                        TransactionId=$tx
                        Paths=@($paths)})}}
        if(@(Read-PdcJournal $RunDir|Where-Object{
                    $_.type -eq 'EPOCHS_INVALIDATED'
                }).Count -eq 0){[void](Add-PdcJournalRecord $RunDir 'EPOCHS_INVALIDATED' @{epochs='all'
                    gate_state='invalidated'
                    verdict_state='invalidated'
                    finding_state='invalidated'})}
        $terminalFailed=@(Get-PdcRestoreStateFailures $root $snapshot $snapshotDirs $Exclude)
        if($terminalFailed.Count -gt 0){Save-PdcRestoreDrift $RunDir $root $snapshot $TestHooks $Exclude
            return Stop-PdcRestore $RunDir 'restore_terminal_revalidation_failed' $terminalFailed}
        [void](Add-PdcJournalRecord $RunDir 'RUN_TERMINATED' @{reason='restore'})
        Invoke-PdcTestHook $TestHooks 'AfterRunTerminated' ([pscustomobject]@{RunDir=$RunDir})
        $preserved=Get-PdcPreservedReport $RunDir
        [void](Add-PdcJournalRecord $RunDir 'RESTORED' @{epoch=0
                preserved=$preserved})
        $notRestorable=Get-PdcNotRestorableReport $RunDir $root $Exclude
        [pscustomobject]@{Status='RESTORED'
            Preserved=$preserved
            NotRestorable=$notRestorable.Paths
            NotRestorableDetails=$notRestorable.Details
            Terminated=$true}
    }catch{if($_.Exception.Message -match 'interrupt'){throw}
        try{
            if(@(Read-PdcJournal $RunDir|Where-Object{
                        $_.type -eq 'RESTORE_PREPARED'
                    }).Count -gt 0){
                return Stop-PdcRestore $RunDir ('restore_error: '+$_.Exception.Message) @()
            }
        }catch{}
        throw}finally{if($null -ne $lock){Exit-PdcRunLock $lock}}
}
