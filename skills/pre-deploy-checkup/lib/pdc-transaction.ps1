function Read-PdcBatchInput {
    param($Manifest,[string]$ManifestPath)
    if($null -ne $Manifest){return $Manifest}
    if([string]::IsNullOrWhiteSpace($ManifestPath)){throw 'A batch manifest is required'}
    Get-Content -Raw -LiteralPath $ManifestPath|ConvertFrom-Json
}

function Get-PdcPreparedBatch {
    param([string]$RunDir,[string]$BatchId,[string]$TransactionId)
    $records=@(Read-PdcJournal $RunDir|Where-Object{
            $_.type -eq 'BATCH_PREPARED' -and ((-not [string]::IsNullOrWhiteSpace($TransactionId) -and $_.transaction_id -eq $TransactionId) -or
                ([string]::IsNullOrWhiteSpace($TransactionId) -and $_.batch_id -eq $BatchId))
        })
    if($records.Count -eq 0){throw "Prepared batch not found: $BatchId$TransactionId"}
    $records[-1]
}

function Assert-PdcBatchLabelUnused {
    param([string]$RunDir,[string]$BatchId)
    if(@(Read-PdcJournal $RunDir|Where-Object{
                $_.type -eq 'BATCH_PREPARED' -and $_.batch_id -eq $BatchId
            }).Count -gt 0){
        throw "batch_id has already been used: $BatchId"
    }
}

function Invoke-PdcBatchPreflight {
    param([string]$RunDir,$Manifest,[string]$ManifestPath,$LockContext,[hashtable]$TestHooks)
    $lock=$null
    try{
        if($null -ne $LockContext){Assert-PdcLockContext $RunDir $LockContext}else{$lock=Enter-PdcRunLock -RunDir $RunDir -TestHooks $TestHooks}
        Assert-PdcRunActive $RunDir
        $batch=Read-PdcBatchInput -Manifest $Manifest -ManifestPath $ManifestPath
        $state=Sync-PdcEpochState $RunDir
        if([string]::IsNullOrWhiteSpace([string]$batch.batch_id)){throw 'batch_id is required'}
        if([string]$batch.batch_id -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'){throw 'batch_id contains unsafe characters'}
        Assert-PdcBatchLabelUnused $RunDir ([string]$batch.batch_id)
        # F36: a batch binds to a built epoch. Without one there is no baseline for ownership or restore, and a
        # batch stamped epoch -1 would otherwise match the initial current_epoch.
        if([int]$state.current_epoch -lt 0){throw 'No epoch built: run new-epoch before any batch'}
        if([int]$batch.epoch -ne [int]$state.current_epoch){throw 'Batch epoch does not match current_epoch'}
        $seen=New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $failures=New-Object System.Collections.ArrayList
        $items=New-Object System.Collections.ArrayList
        foreach($raw in @($batch.items)){
            $op=[string]$raw.op
            if(@('modify','create','delete') -notcontains $op){throw "Invalid operation: $op"}
            if($op -in @('modify','delete') -and [string]::IsNullOrWhiteSpace([string]$raw.preimage_sha256)){throw "preimage_sha256 is required for $op"}
            if($op -in @('modify','create') -and [string]::IsNullOrWhiteSpace([string]$raw.content_file)){throw "content_file is required for $op"}
            $key=ConvertTo-PdcPathKey -TargetRoot ([string]$state.target_root) -Path ([string]$raw.path)
            if(-not $seen.Add($key)){throw "Duplicate batch path: $key"}
            $target=Resolve-PdcTargetPath ([string]$state.target_root) $key
            Assert-PdcNoReparsePath ([string]$state.target_root) $target
            $expectedPost=$null
            if($op -ne 'delete'){if(-not [System.IO.File]::Exists([string]$raw.content_file)){[void]$failures.Add([pscustomobject]@{path=$key
                            reason='content_file_missing'})}else{try{
                                    $expectedPost=Get-PdcSha256 ([string]$raw.content_file)
                                }catch{[void]$failures.Add([pscustomobject]@{path=$key
                                reason='content_file_unreadable'})}}}
            if($op -eq 'create'){
                if([System.IO.File]::Exists($target)-or [System.IO.Directory]::Exists($target)){
                    [void]$failures.Add([pscustomobject]@{path=$key
                            reason='create_target_exists'})}}else{if(-not [System.IO.File]::Exists($target)){[void]$failures.Add([pscustomobject]@{path=$key
                            reason='target_missing'})}else{$actual=Get-PdcSha256 $target
                    if($actual -ne ([string]$raw.preimage_sha256).ToUpperInvariant()){[void]$failures.Add([pscustomobject]@{path=$key
                                reason='preimage_mismatch'
                                actual=$actual})}}}
            [void]$items.Add([pscustomobject]@{finding_id=[string]$raw.finding_id
                    op=$op
                    path=$key
                    target_path=$target
                    preimage_sha256=if($null -eq $raw.preimage_sha256){$null}else{([string]$raw.preimage_sha256).ToUpperInvariant()}
                    content_file=[string]$raw.content_file
                    expected_postimage_sha256=$expectedPost})
        }
        for($i=0;$i -lt $items.Count;$i++){for($j=$i+1;$j -lt $items.Count;$j++){$a=[string]$items[$i].path
                $b=[string]$items[$j].path
                if($a.StartsWith($b+'/',[System.StringComparison]::OrdinalIgnoreCase)-or $b.StartsWith($a+'/',[System.StringComparison]::OrdinalIgnoreCase)){
                    [void]$failures.Add([pscustomobject]@{path="$a,$b"
                            reason='path_prefix_conflict'})}}}
        if($failures.Count -gt 0){[void](Add-PdcJournalRecord -RunDir $RunDir -Type 'BATCH_STALE' -Data @{batch_id=[string]$batch.batch_id
                    epoch=[int]$batch.epoch
                    failures=@($failures)})
            return [pscustomobject]@{Status='STALE'
                BatchId=[string]$batch.batch_id
                Failures=@($failures)
                Items=@($items)}}
        [pscustomobject]@{Status='OK'
            BatchId=[string]$batch.batch_id
            Epoch=[int]$batch.epoch
            RiskClass=[string]$batch.risk_class
            Items=@($items)}
    }finally{if($null -ne $lock){Exit-PdcRunLock $lock}}
}

function Get-PdcEffectiveBackupPath {
    param([string]$RunDir,$Item)
    if($null -ne $Item.final_backup_path -and [System.IO.File]::Exists([string]$Item.final_backup_path)){return [string]$Item.final_backup_path}
    [string]$Item.backup_path
}

function Stop-PdcBatch {
    param([string]$RunDir,[string]$BatchId,[string]$TransactionId,[string]$Reason,[string[]]$Paths)
    if([string]::IsNullOrWhiteSpace($TransactionId)){$TransactionId='__restore__'}
    [void](Add-PdcJournalRecord -RunDir $RunDir -Type 'BATCH_HALTED' -Data @{batch_id=$BatchId
            transaction_id=$TransactionId
            reason=$Reason
            paths=@($Paths)})
    [pscustomobject]@{Status='HALTED'
        BatchId=$BatchId
        TransactionId=$TransactionId
        Reason=$Reason
        Paths=@($Paths)}
}

function Complete-PdcAppliedCleanup {
    param([string]$RunDir,$Prepared)
    $batchId=[string]$Prepared.batch_id
    $tx=[string]$Prepared.transaction_id
    foreach($item in @($Prepared.items)){if($item.op -eq 'create'){continue}
        $source=[string]$item.backup_path
        $dest=[string]$item.final_backup_path
        if(-not [System.IO.File]::Exists($dest)){if(-not [System.IO.File]::Exists($source)){
                return Stop-PdcBatch $RunDir $batchId $tx 'cleanup_backup_missing' @([string]$item.path)
            }
            Copy-PdcFileDurable $source $dest -CreateNew}
        if((Get-PdcSha256 $dest)-ne $item.expected_displaced_sha256){
            return Stop-PdcBatch $RunDir $batchId $tx 'cleanup_backup_validation_mismatch' @([string]$item.path)
        }}
    if($Prepared.backup_in_project -and [System.IO.Directory]::Exists([string]$Prepared.backup_root)){
        [System.IO.Directory]::Delete([string]$Prepared.backup_root,$true)
    }
    [void](Add-PdcJournalRecord $RunDir 'CLEANUP_DONE' @{batch_id=$batchId
            transaction_id=$tx
            recovered=$true})
    [pscustomobject]@{Status='CLEANUP_DONE'
        BatchId=$batchId
        TransactionId=$tx}
}

# Classifies an item that has PATH_MUTATION_INTENT but no PATH_MUTATION_PROVEN from on-disk evidence alone:
# 'done' (the mutation completed), 'not-started' (nothing to undo) or 'ambiguous' (halt; never guess).
function Get-PdcApplyItemState {
    param($Item,[string]$Target,[string]$Stage,[string]$Backup,[string]$StagedFileId)
    # F31: an error is not absence. If any path this decision rests on cannot be established, never guess.
    foreach($probe in @($Target,$Stage,$Backup)){
        if(-not [string]::IsNullOrWhiteSpace($probe)-and (Get-PdcPathPresence $probe)-eq 'unknown'){return 'ambiguous'}
    }
    $targetHash=if([System.IO.File]::Exists($Target)){Get-PdcSha256 $Target}else{$null}
    $backupHash=if([System.IO.File]::Exists($Backup)){Get-PdcSha256 $Backup}else{$null}
    if($Item.op -eq 'create'){
        # A create is NEVER resolved 'done' from disk state (F6 round 7). Identity, link count and stage presence
        # are all reproducible by an external writer (hard-link the target to the stage, then unlink the stage),
        # so without PATH_MUTATION_PROVEN an existing target is preserved and halts. Only the two states that
        # need no undo are resolved: no target at all, or our staged file still at the stage path and the
        # target not being it - a Move vacates the stage path, so the Move provably did not run.
        # No PATH_STAGED: the Move (which follows it) never ran, so any target is foreign; a file at the stage
        # path is unproven and is handled by the caller's F29 rule, never deleted here.
        if([string]::IsNullOrWhiteSpace($StagedFileId)){return 'not-started'}
        $stageIsOurs=[System.IO.File]::Exists($Stage)-and (Get-PdcFileIdentity $Stage)-eq $StagedFileId
        if($null -eq $targetHash){return 'not-started'}
        if($stageIsOurs -and (Get-PdcFileIdentity $Target)-ne $StagedFileId){return 'not-started'}
        return 'ambiguous'
    }
    if($Item.op -eq 'modify'){
        if($null -ne $backupHash){
            if($backupHash -eq $Item.expected_displaced_sha256 -and $targetHash -eq $Item.expected_postimage_sha256 -and
                -not [System.IO.File]::Exists($Stage)){return 'done'}
            return 'ambiguous'
        }
        if($targetHash -eq $Item.preimage_sha256){return 'not-started'}
        return 'ambiguous'
    }
    if($null -eq $targetHash){if($backupHash -eq $Item.expected_displaced_sha256){return 'done'}
        return 'ambiguous'}
    if($targetHash -eq $Item.preimage_sha256 -and $null -eq $backupHash){return 'not-started'}
    'ambiguous'
}

function Invoke-PdcApplyCompensation {
    param([string]$RunDir,$Prepared,[string]$Reason,[string[]]$FailurePaths,[hashtable]$TestHooks)
    $state=Read-PdcRunState $RunDir
    $batchId=[string]$Prepared.batch_id
    $tx=[string]$Prepared.transaction_id
    $attempt="apply-$tx"
    try{
        $records=@(Read-PdcJournal $RunDir)
        $provenRecords=@($records|Where-Object{$_.type -eq 'PATH_MUTATION_PROVEN' -and $_.transaction_id -eq $tx})
        $proven=New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach($record in $provenRecords){[void]$proven.Add([string]$record.mutation_id)}
        $restoredByMutation=@{}
        foreach($record in @($records|Where-Object{
                    $_.type -eq 'PATH_RESTORED' -and $_.transaction_id -eq $tx -and $_.attempt_id -eq $attempt -and $null -ne $_.PSObject.Properties['mutation_id']
                })){
            $restoredByMutation[[string]$record.mutation_id]=$record
        }
        # A crash between a mutation and its PROVEN marker leaves only INTENT: resolve those from evidence, once, durably.
        $intents=@($records|Where-Object{$_.type -eq 'PATH_MUTATION_INTENT' -and $_.transaction_id -eq $tx}|ForEach-Object{[string]$_.mutation_id})
        $resolved=@{}
        foreach($record in @($records|Where-Object{$_.type -eq 'PATH_MUTATION_RESOLVED' -and $_.transaction_id -eq $tx})){
            $resolved[[string]$record.mutation_id]=[string]$record.state
        }
        $stagedIds=@{}
        foreach($record in @($records|Where-Object{$_.type -eq 'PATH_STAGED' -and $_.transaction_id -eq $tx})){
            $stagedIds[[string]$record.mutation_id]=[string]$record.file_id
        }
        for($i=0;$i -lt $Prepared.items.Count;$i++){$item=$Prepared.items[$i]
            $id=[string]$item.mutation_id
            if($proven.Contains($id)-or $intents -notcontains $id){continue}
            $target=Resolve-PdcTargetPath ([string]$state.target_root) ([string]$item.path)
            $stage=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-$tx-$i.new")
            $guard=$null
            try{if(-not(Test-PdcPathGuardHeld -TargetRoot ([string]$state.target_root) -TargetPath $target)){
                    $guard=Enter-PdcPathGuard ([string]$state.target_root) $target
                }
                $itemState=if($resolved.ContainsKey($id)){$resolved[$id]}else{
                    Get-PdcApplyItemState $item $target $stage (Get-PdcEffectiveBackupPath $RunDir $item) ([string]$stagedIds[$id])
                }
                # F32: a journalled 'not-started' describes the disk as it was, not as it is. It is accepted on resume
                # only if the disk still says so (e.g. our stage moved onto the target since reads 'ambiguous').
                if($resolved.ContainsKey($id)-and $itemState -eq 'not-started'-and
                    (Get-PdcApplyItemState $item $target $stage (Get-PdcEffectiveBackupPath $RunDir $item) ([string]$stagedIds[$id]))-ne 'not-started'){
                    $itemState='ambiguous'
                }
                if($itemState -eq 'ambiguous'){
                    if([System.IO.File]::Exists($target)){$actual=Get-PdcSha256 $target
                        [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $target $actual $TestHooks 'compensation')}
                    return Stop-PdcBatch $RunDir $batchId $tx 'compensation_mutation_state_ambiguous' @([string]$item.path)
                }
                if(-not $resolved.ContainsKey($id)){[void](Add-PdcJournalRecord $RunDir 'PATH_MUTATION_RESOLVED' @{batch_id=$batchId
                            transaction_id=$tx
                            mutation_id=$id
                            path=$item.path
                            op=$item.op
                            state=$itemState})}
                # The stage is probed on EVERY attempt, even when the resolution above was read back from the journal:
                # a resumed compensation must not trust a stage's absence it last saw (F31 round 9). Only a proven
                # 'absent' proceeds without action; 'unknown' always halts.
                if($itemState -ne 'done'){
                    Invoke-PdcTestHook $TestHooks 'BeforeCompensationStageProbe' ([pscustomobject]@{Index=$i
                            Target=$target
                            Stage=$stage})
                    $stagePresence=Get-PdcPathPresence $stage
                    $stagedId=[string]$stagedIds[$id]
                    if($stagePresence -eq 'unknown'){
                        return Stop-PdcBatch $RunDir $batchId $tx 'compensation_stage_state_unknown' @([string]$item.path)
                    }
                    # F29: with no PATH_STAGED there is no proof a file at the stage path is ours (INTENT precedes the
                    # stage, and a foreign file may have taken the name). Preserve it and halt; never delete it.
                    if($stagePresence -eq 'present' -and [string]::IsNullOrWhiteSpace($stagedId)){
                        $actual=Get-PdcSha256 $stage
                        [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $stage $actual $TestHooks 'unproven-stage')
                        return Stop-PdcBatch $RunDir $batchId $tx 'compensation_stage_unproven' @([string]$item.path)
                    }
                    # Deletes only through a handle whose identity matches PATH_STAGED - never a file swapped in. A
                    # present stage that is not ours is preserved and halts: compensation never certifies over it.
                    if($stagePresence -eq 'present' -and -not (Remove-PdcOwnedFile $stage $stagedId)){
                        if((Get-PdcPathPresence $stage)-eq 'present'){
                            [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $stage (Get-PdcSha256 $stage) $TestHooks 'foreign-stage')
                        }
                        return Stop-PdcBatch $RunDir $batchId $tx 'compensation_stage_foreign' @([string]$item.path)
                    }
                    # F32 round 11: the target was classified BEFORE the stage probe, so our staged file may have
                    # reached the target in between - moved there (stage now absent) or hard-linked there (stage still
                    # present, and deleting the stage name above leaves the target link). Both keep the file identity:
                    # re-check the target now, after the stage is gone, whichever state the probe found it in, and halt
                    # if it holds our staged file or cannot be established.
                    if(-not [string]::IsNullOrWhiteSpace($stagedId)){
                        $targetPresence=Get-PdcPathPresence $target
                        if($targetPresence -eq 'unknown'){
                            return Stop-PdcBatch $RunDir $batchId $tx 'compensation_mutation_state_ambiguous' @([string]$item.path)
                        }
                        if($targetPresence -eq 'present' -and (Get-PdcFileIdentity $target)-eq $stagedId){
                            [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $target (Get-PdcSha256 $target) $TestHooks 'compensation')
                            return Stop-PdcBatch $RunDir $batchId $tx 'compensation_mutation_state_ambiguous' @([string]$item.path)
                        }
                    }
                }else{[void]$proven.Add($id)}
            }finally{Exit-PdcPathGuard $guard}
        }
        $provenPaths=@($Prepared.items|Where-Object{$proven.Contains([string]$_.mutation_id)}|ForEach-Object{$_.path})
        [void](Add-PdcJournalRecord $RunDir 'BATCH_COMPENSATING' @{batch_id=$batchId
                transaction_id=$tx
                attempt_id=$attempt
                reason=$Reason
                paths=$provenPaths})
        for($i=$Prepared.items.Count-1;$i -ge 0;$i--){$item=$Prepared.items[$i]
            if(-not $proven.Contains([string]$item.mutation_id)){continue}
            $target=Resolve-PdcTargetPath ([string]$state.target_root) ([string]$item.path)
            $backup=Get-PdcEffectiveBackupPath $RunDir $item
            $guard=$null
            try{if(-not(Test-PdcPathGuardHeld -TargetRoot ([string]$state.target_root) -TargetPath $target)){
                    $guard=Enter-PdcPathGuard ([string]$state.target_root) $target
                }
                if($restoredByMutation.ContainsKey([string]$item.mutation_id)){$marker=$restoredByMutation[[string]$item.mutation_id]
                    $matches=if($item.op -eq 'create'){
                        -not [System.IO.File]::Exists($target)
                    }else{$expected=if($null -ne $marker.PSObject.Properties['restored_sha256']){
                            [string]$marker.restored_sha256
                        }else{
                            [string]$item.preimage_sha256
                        }
                        [System.IO.File]::Exists($target)-and (Get-PdcSha256 $target)-eq $expected}
                    if($matches){continue}
                    if([System.IO.File]::Exists($target)){$actual=Get-PdcSha256 $target
                        [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $target $actual $TestHooks 'compensation')}
                    return Stop-PdcBatch $RunDir $batchId $tx 'compensation_restored_state_changed' @([string]$item.path)}
                if($item.op -eq 'create'){
                    if([System.IO.File]::Exists($target)){if((Get-PdcSha256 $target)-ne $item.expected_postimage_sha256){$actual=Get-PdcSha256 $target
                            [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $target $actual $TestHooks 'compensation')
                            return Stop-PdcBatch $RunDir $batchId $tx 'compensation_divergent_proven_mutation' @([string]$item.path)}
                        $displaced=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-compensate-$tx-$i.bak")
                        [void](Add-PdcJournalRecord $RunDir 'COMPENSATION_PATH_INTENT' @{batch_id=$batchId
                                transaction_id=$tx
                                attempt_id=$attempt
                                mutation_id=$item.mutation_id
                                path=$item.path
                                op=$item.op})
                        [System.IO.File]::Move($target,$displaced)
                        if((Get-PdcSha256 $displaced)-ne $item.expected_postimage_sha256){throw "Compensation displaced mismatch: $($item.path)"}
                        [void](Add-PdcJournalRecord $RunDir 'BACKUP_VALIDATED' @{batch_id=$batchId
                                transaction_id=$tx
                                path=$item.path
                                backup_path=$displaced
                                kind='compensation'})
                        [System.IO.File]::Delete($displaced)
                        [void](Add-PdcJournalRecord $RunDir 'PATH_RESTORED' @{batch_id=$batchId
                                transaction_id=$tx
                                attempt_id=$attempt
                                mutation_id=$item.mutation_id
                                path=$item.path
                                op=$item.op})}
                }elseif($item.op -eq 'delete'){
                    if([System.IO.File]::Exists($target)){if((Get-PdcSha256 $target)-ne $item.preimage_sha256){$actual=Get-PdcSha256 $target
                            [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $target $actual $TestHooks 'compensation')
                            return Stop-PdcBatch $RunDir $batchId $tx 'compensation_divergent_proven_mutation' @([string]$item.path)}}elseif([System.IO.File]::Exists($backup)){
                                if((Get-PdcSha256 $backup)-ne $item.expected_displaced_sha256){
                                    throw "Compensation backup mismatch: $($item.path)"
                                }
                        [void](Add-PdcJournalRecord $RunDir 'BACKUP_VALIDATED' @{batch_id=$batchId
                                transaction_id=$tx
                                path=$item.path
                                backup_path=$backup
                                kind='compensation'})
                        [System.IO.File]::Move($backup,$target)
                        if((Get-PdcSha256 $target)-ne $item.preimage_sha256){
                            throw "Compensation verification failed: $($item.path)"
                        }}else{
                            return Stop-PdcBatch $RunDir $batchId $tx 'compensation_evidence_missing' @([string]$item.path)
                        }
                    [void](Add-PdcJournalRecord $RunDir 'PATH_RESTORED' @{batch_id=$batchId
                            transaction_id=$tx
                            attempt_id=$attempt
                            mutation_id=$item.mutation_id
                            restored_sha256=$item.preimage_sha256
                            path=$item.path
                            op=$item.op})
                }else{
                    if(-not [System.IO.File]::Exists($target)){return Stop-PdcBatch $RunDir $batchId $tx 'compensation_target_missing' @([string]$item.path)}
                    $targetHash=Get-PdcSha256 $target
                    if($targetHash -eq $item.preimage_sha256){[void](Add-PdcJournalRecord $RunDir 'PATH_RESTORED' @{batch_id=$batchId
                                transaction_id=$tx
                                attempt_id=$attempt
                                mutation_id=$item.mutation_id
                                restored_sha256=$item.preimage_sha256
                                path=$item.path
                                op=$item.op})
                        continue}
                    if($targetHash -ne $item.expected_postimage_sha256){
                        [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $target $targetHash $TestHooks 'compensation')
                        return Stop-PdcBatch $RunDir $batchId $tx 'compensation_divergent_proven_mutation' @([string]$item.path)}
                    if(-not [System.IO.File]::Exists($backup)-or (Get-PdcSha256 $backup)-ne $item.expected_displaced_sha256){
                        return Stop-PdcBatch $RunDir $batchId $tx 'compensation_backup_mismatch' @([string]$item.path)
                    }
                    $stage=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-compensate-$tx-$i.new")
                    $reverse=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-compensate-$tx-$i.bak")
                    Copy-PdcFileDurable $backup $stage -CreateNew
                    [void](Add-PdcJournalRecord $RunDir 'COMPENSATION_PATH_INTENT' @{batch_id=$batchId
                            transaction_id=$tx
                            attempt_id=$attempt
                            mutation_id=$item.mutation_id
                            path=$item.path
                            op=$item.op})
                    [System.IO.File]::Replace($stage,$target,$reverse,$true)
                    if((Get-PdcSha256 $reverse)-ne $item.expected_postimage_sha256){throw "Compensation displaced mismatch: $($item.path)"}
                    [void](Add-PdcJournalRecord $RunDir 'BACKUP_VALIDATED' @{batch_id=$batchId
                            transaction_id=$tx
                            path=$item.path
                            backup_path=$reverse
                            kind='compensation'})
                    [System.IO.File]::Delete($reverse)
                    if((Get-PdcSha256 $target)-ne $item.preimage_sha256){throw "Compensation verification failed: $($item.path)"}
                    [void](Add-PdcJournalRecord $RunDir 'PATH_RESTORED' @{batch_id=$batchId
                            transaction_id=$tx
                            attempt_id=$attempt
                            mutation_id=$item.mutation_id
                            restored_sha256=$item.preimage_sha256
                            path=$item.path
                            op=$item.op})
                }
            }finally{Exit-PdcPathGuard $guard}
        }
        [void](Add-PdcJournalRecord $RunDir 'BATCH_REVERSED' @{batch_id=$batchId
                transaction_id=$tx
                paths=$provenPaths
                compensation=$true})
        [void](Add-PdcJournalRecord $RunDir 'BATCH_COMPENSATED' @{batch_id=$batchId
                transaction_id=$tx
                attempt_id=$attempt
                reason=$Reason
                paths=$provenPaths
                kept_applied=$false})
        [pscustomobject]@{Status='COMPENSATED'
            BatchId=$batchId
            TransactionId=$tx
            Reason=$Reason
            Paths=@($FailurePaths)}
    }catch{return Stop-PdcBatch $RunDir $batchId $tx ('compensation_failed: '+$_.Exception.Message) $FailurePaths}
}

# Creates an item's stage so that every stage that ever exists on disk is provably ours (F29 round 7).
# CREATE_NEW with no sharing: while the handle is open nothing else can open, replace, rename or delete it.
# PATH_STAGED is journalled with the handle's identity before a byte is written; the bytes are then
# written, flushed and re-hashed through the same handle. On a mismatch the stage is deleted through that
# handle - which can only ever remove this file - and $false is returned.
function New-PdcOwnedStage {
    param([string]$RunDir,[string]$Stage,[string]$ContentFile,[string]$Expected,[hashtable]$Record,[hashtable]$TestHooks)
    $bytes=[System.IO.File]::ReadAllBytes($ContentFile)
    # GENERIC_READ | GENERIC_WRITE | DELETE, share none, CREATE_NEW, FILE_ATTRIBUTE_NORMAL
    $handle=[PdcNativeMethods]::CreateFile($Stage,[uint32]'0xC0010000',0,[IntPtr]::Zero,1,0x80,[IntPtr]::Zero)
    if($handle.IsInvalid){throw (New-Object System.ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))}
    $stream=$null
    $buffer=[IntPtr]::Zero
    try{
        $Record.file_id=Get-PdcHandleIdentity $handle
        [void](Add-PdcJournalRecord $RunDir 'PATH_STAGED' $Record)
        $stream=New-Object System.IO.FileStream($handle,[System.IO.FileAccess]::ReadWrite)
        $stream.Write($bytes,0,$bytes.Length)
        $stream.Flush($true)
        Invoke-PdcTestHook $TestHooks 'AfterStageWritten' ([pscustomobject]@{Stage=$Stage})
        $stream.Position=0
        $readBack=New-Object byte[] $stream.Length
        $offset=0
        while($offset -lt $readBack.Length){$n=$stream.Read($readBack,$offset,$readBack.Length-$offset)
            if($n -le 0){throw "Stage read-back was incomplete: $Stage"}
            $offset+=$n}
        if((Get-PdcByteSha256 $readBack)-eq $Expected){return $true}
        $buffer=[Runtime.InteropServices.Marshal]::AllocHGlobal(4)
        [Runtime.InteropServices.Marshal]::WriteInt32($buffer,1)
        if(-not [PdcNativeMethods]::SetFileInformationByHandle($handle,4,$buffer,4)){
            throw (New-Object System.ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))
        }
        $false
    }finally{if($buffer -ne [IntPtr]::Zero){[Runtime.InteropServices.Marshal]::FreeHGlobal($buffer)}
        if($null -ne $stream){$stream.Dispose()}else{$handle.Dispose()}}
}

function Invoke-PdcBatchApply {
    param([string]$RunDir,$Manifest,[string]$ManifestPath,[hashtable]$TestHooks)
    $lock=$null
    try{
        $lock=Enter-PdcRunLock -RunDir $RunDir -TestHooks $TestHooks
        Assert-PdcRunActive $RunDir
        $pre=Invoke-PdcBatchPreflight -RunDir $RunDir -Manifest $Manifest -ManifestPath $ManifestPath -LockContext $lock -TestHooks $TestHooks
        if($pre.Status -ne 'OK'){return $pre}
        $state=Read-PdcRunState $RunDir
        $rootInfo=Get-PdcBackupRoot ([string]$state.target_root) $RunDir
        $tx=[guid]::NewGuid().ToString('D')
        $batchRoot=[System.IO.Path]::Combine($rootInfo.Path,$tx)
        [void][System.IO.Directory]::CreateDirectory($batchRoot)
        $preparedItems=New-Object System.Collections.ArrayList
        for($i=0;$i -lt $pre.Items.Count;$i++){$item=$pre.Items[$i]
            $backup=[System.IO.Path]::Combine($batchRoot,('{0:D4}.bak' -f $i))
            $final=[System.IO.Path]::Combine($RunDir,'backups',$tx,('{0:D4}.bak' -f $i))
            [void]$preparedItems.Add([ordered]@{finding_id=$item.finding_id
                    path=$item.path
                    op=$item.op
                    mutation_id=[guid]::NewGuid().ToString('D')
                    preimage_sha256=$item.preimage_sha256
                    expected_postimage_sha256=$item.expected_postimage_sha256
                    backup_path=$backup
                    final_backup_path=$final
                    expected_displaced_sha256=$item.preimage_sha256
                    backup_validation='pending'
                    content_file=$item.content_file})}
        [void](Add-PdcJournalRecord $RunDir 'BATCH_PREPARED' @{batch_id=$pre.BatchId
                transaction_id=$tx
                epoch=$pre.Epoch
                risk_class=$pre.RiskClass
                items=@($preparedItems)
                backup_root=$rootInfo.Path
                backup_in_project=$rootInfo.InProject})
        $prepared=Get-PdcPreparedBatch $RunDir $null $tx
        [void](Add-PdcJournalRecord $RunDir 'BATCH_APPLYING' @{batch_id=$pre.BatchId
                transaction_id=$tx
                epoch=$pre.Epoch})
        $written=New-Object System.Collections.ArrayList
        for($i=0;$i -lt $pre.Items.Count;$i++){$item=$pre.Items[$i]
            $pi=$preparedItems[$i]
            $target=$item.target_path
            $guard=$null
            try{
                $guard=Enter-PdcPathGuard ([string]$state.target_root) $target
                Invoke-PdcTestHook $TestHooks 'BeforePathWrite' ([pscustomobject]@{Index=$i
                        Item=$item
                        Prepared=$pi})
                if($item.op -eq 'create'){
                    # INTENT precedes the stage so recovery always knows to clean it (F26); PATH_STAGED records the
                    # stage's file identity, which the Move preserves, so only this file can ever resolve 'done' (F6).
                    $stage=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-$tx-$i.new")
                    [void](Add-PdcJournalRecord $RunDir 'PATH_MUTATION_INTENT' @{batch_id=$pre.BatchId
                            transaction_id=$tx
                            mutation_id=$pi.mutation_id
                            path=$item.path
                            op=$item.op})
                    $staged=New-PdcOwnedStage -RunDir $RunDir -Stage $stage -ContentFile $item.content_file -Expected $item.expected_postimage_sha256 -Record @{
                            batch_id=$pre.BatchId
                            transaction_id=$tx
                            mutation_id=$pi.mutation_id
                            path=$item.path} -TestHooks $TestHooks
                    if(-not $staged){return Invoke-PdcApplyCompensation $RunDir $prepared 'content_file_changed' @($item.path) $TestHooks}
                    Invoke-PdcTestHook $TestHooks 'BeforePathMutation' ([pscustomobject]@{Index=$i
                            Item=$item
                            Target=$target
                            Stage=$stage})
                    [System.IO.File]::Move($stage,$target)
                    Invoke-PdcTestHook $TestHooks 'AfterPathMutation' ([pscustomobject]@{Index=$i
                            Item=$item
                            Target=$target
                            Stage=$stage})
                    [void](Add-PdcJournalRecord $RunDir 'PATH_MUTATION_PROVEN' @{batch_id=$pre.BatchId
                            transaction_id=$tx
                            mutation_id=$pi.mutation_id
                            path=$item.path
                            op=$item.op})
                    # F27: the stage was hashed before the Move; what landed must still be those bytes.
                    $landed=Get-PdcSha256 $target
                    if($landed -ne $item.expected_postimage_sha256){
                        [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $target $landed $TestHooks 'staged-changed')
                        return Stop-PdcBatch $RunDir $pre.BatchId $tx 'staged_content_changed' @($item.path)
                    }
                    Invoke-PdcTestHook $TestHooks 'AfterCreate' ([pscustomobject]@{Index=$i
                            Item=$item
                            Target=$target})
                    [void](Add-PdcJournalRecord $RunDir 'PATH_WRITTEN' @{batch_id=$pre.BatchId
                            transaction_id=$tx
                            path=$item.path
                            op=$item.op})
                }elseif($item.op -eq 'modify'){
                    if(-not [System.IO.File]::Exists($target)-or (Get-PdcSha256 $target)-ne $item.preimage_sha256){
                        return Invoke-PdcApplyCompensation $RunDir $prepared 'immediate_preimage_mismatch' @($item.path) $TestHooks
                    }
                    $stage=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-$tx-$i.new")
                    [void](Add-PdcJournalRecord $RunDir 'PATH_MUTATION_INTENT' @{batch_id=$pre.BatchId
                            transaction_id=$tx
                            mutation_id=$pi.mutation_id
                            path=$item.path
                            op=$item.op})
                    $staged=New-PdcOwnedStage -RunDir $RunDir -Stage $stage -ContentFile $item.content_file -Expected $item.expected_postimage_sha256 -Record @{
                            batch_id=$pre.BatchId
                            transaction_id=$tx
                            mutation_id=$pi.mutation_id
                            path=$item.path} -TestHooks $TestHooks
                    if(-not $staged){return Invoke-PdcApplyCompensation $RunDir $prepared 'content_file_changed' @($item.path) $TestHooks}
                    Invoke-PdcTestHook $TestHooks 'BeforePathMutation' ([pscustomobject]@{Index=$i
                            Item=$item
                            Target=$target
                            Stage=$stage})
                    [System.IO.File]::Replace($stage,$target,$pi.backup_path,$true)
                    Invoke-PdcTestHook $TestHooks 'AfterPathMutation' ([pscustomobject]@{Index=$i
                            Item=$item
                            Target=$target})
                    [void](Add-PdcJournalRecord $RunDir 'PATH_MUTATION_PROVEN' @{batch_id=$pre.BatchId
                            transaction_id=$tx
                            mutation_id=$pi.mutation_id
                            path=$item.path
                            op=$item.op})
                    # F27 (same window as create): the replaced-in bytes must still be the verified stage.
                    $landed=Get-PdcSha256 $target
                    if($landed -ne $item.expected_postimage_sha256){
                        [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $target $landed $TestHooks 'staged-changed')
                        return Stop-PdcBatch $RunDir $pre.BatchId $tx 'staged_content_changed' @($item.path)
                    }
                    $safety=$pi.backup_path+'.preserved'
                    Copy-PdcFileDurable $pi.backup_path $safety -CreateNew
                    Invoke-PdcTestHook $TestHooks 'AfterReplace' ([pscustomobject]@{Index=$i
                            Item=$item
                            Target=$target
                            Backup=$pi.backup_path})
                    if(-not [System.IO.File]::Exists($pi.backup_path)-or (Get-PdcSha256 $pi.backup_path)-ne $pi.expected_displaced_sha256){
                        return Stop-PdcBatch $RunDir $pre.BatchId $tx 'backup_validation_mismatch' @($item.path)
                    }
                    [void](Add-PdcJournalRecord $RunDir 'BACKUP_VALIDATED' @{batch_id=$pre.BatchId
                            transaction_id=$tx
                            path=$item.path
                            backup_path=$pi.backup_path
                            sha256=$pi.expected_displaced_sha256})
                    [void](Add-PdcJournalRecord $RunDir 'PATH_WRITTEN' @{batch_id=$pre.BatchId
                            transaction_id=$tx
                            path=$item.path
                            op=$item.op})
                    [System.IO.File]::Delete($safety)
                }else{
                    if(-not [System.IO.File]::Exists($target)-or (Get-PdcSha256 $target)-ne $item.preimage_sha256){
                        return Invoke-PdcApplyCompensation $RunDir $prepared 'immediate_preimage_mismatch' @($item.path) $TestHooks
                    }
                    Invoke-PdcTestHook $TestHooks 'AfterBackupCopy' ([pscustomobject]@{Index=$i
                            Item=$item
                            Target=$target
                            Backup=$pi.backup_path})
                    [void](Add-PdcJournalRecord $RunDir 'PATH_MUTATION_INTENT' @{batch_id=$pre.BatchId
                            transaction_id=$tx
                            mutation_id=$pi.mutation_id
                            path=$item.path
                            op=$item.op})
                    [System.IO.File]::Move($target,$pi.backup_path)
                    Invoke-PdcTestHook $TestHooks 'AfterPathMutation' ([pscustomobject]@{Index=$i
                            Item=$item
                            Target=$target})
                    [void](Add-PdcJournalRecord $RunDir 'PATH_MUTATION_PROVEN' @{batch_id=$pre.BatchId
                            transaction_id=$tx
                            mutation_id=$pi.mutation_id
                            path=$item.path
                            op=$item.op})
                    $actual=Get-PdcSha256 $pi.backup_path
                    if($actual -ne $pi.expected_displaced_sha256){
                        [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $pi.backup_path $actual $TestHooks 'compensation')
                        [void](Add-PdcJournalRecord $RunDir 'BATCH_COMPENSATING' @{batch_id=$pre.BatchId
                                transaction_id=$tx
                                attempt_id="apply-$tx"
                                reason='delete_displaced_validation_mismatch'
                                paths=@($item.path)})
                        [System.IO.File]::Move($pi.backup_path,$target)
                        [void](Add-PdcJournalRecord $RunDir 'PATH_RESTORED' @{batch_id=$pre.BatchId
                                transaction_id=$tx
                                attempt_id="apply-$tx"
                                mutation_id=$pi.mutation_id
                                restored_sha256=$actual
                                path=$item.path
                                op=$item.op})
                        return Invoke-PdcApplyCompensation $RunDir $prepared 'delete_displaced_validation_mismatch' @($item.path) $TestHooks}
                    [void](Add-PdcJournalRecord $RunDir 'BACKUP_VALIDATED' @{batch_id=$pre.BatchId
                            transaction_id=$tx
                            path=$item.path
                            backup_path=$pi.backup_path
                            sha256=$pi.expected_displaced_sha256})
                    [void](Add-PdcJournalRecord $RunDir 'PATH_WRITTEN' @{batch_id=$pre.BatchId
                            transaction_id=$tx
                            path=$item.path
                            op=$item.op})
                }
            }finally{Exit-PdcPathGuard $guard}
            [void]$written.Add($item.path)
            Invoke-PdcTestHook $TestHooks 'AfterPathWritten' ([pscustomobject]@{Index=$i
                    Item=$item
                    Written=@($written)})
        }
        [void](Add-PdcJournalRecord $RunDir 'BATCH_APPLIED' @{batch_id=$pre.BatchId
                transaction_id=$tx
                epoch=$pre.Epoch
                paths=@($written)})
        if($rootInfo.InProject){$finalRoot=[System.IO.Path]::Combine($RunDir,'backups',$tx)
            [void][System.IO.Directory]::CreateDirectory($finalRoot)
            foreach($sourceBackup in @(Get-ChildItem -LiteralPath $batchRoot -File)){$destBackup=[System.IO.Path]::Combine($finalRoot,$sourceBackup.Name)
                Copy-PdcFileDurable $sourceBackup.FullName $destBackup -CreateNew
                $preparedItem=@($preparedItems|Where-Object{$_.backup_path -eq $sourceBackup.FullName})[0]
                if($null -eq $preparedItem-or (Get-PdcSha256 $destBackup)-ne $preparedItem.expected_displaced_sha256){
                    throw "Backup relocation validation failed: $($sourceBackup.Name)"
                }}
            if([System.IO.Directory]::Exists($rootInfo.Path)){[System.IO.Directory]::Delete($rootInfo.Path,$true)}}
        [void](Add-PdcJournalRecord $RunDir 'CLEANUP_DONE' @{batch_id=$pre.BatchId
                transaction_id=$tx
                backup_in_project=$rootInfo.InProject})
        [pscustomobject]@{Status='APPLIED'
            BatchId=$pre.BatchId
            TransactionId=$tx
            Paths=@($written)
            BackupRoot=$rootInfo.Path
            BackupInProject=$rootInfo.InProject}
    }catch{if($null -ne $prepared -and $_.Exception.Message -notmatch 'interrupted'){
            return Invoke-PdcApplyCompensation $RunDir $prepared ('apply_error: '+$_.Exception.Message) @() $TestHooks
        }
        throw}finally{Exit-PdcRunLock $lock}
}

function Get-PdcBlockingBatches {
    param([string]$RunDir,$Prepared)
    $journal=Get-PdcJournalState $RunDir
    $blocking=New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $tx=[string]$Prepared.transaction_id
    foreach($item in @($Prepared.items)){$key=[string]$item.path
        if(-not $journal.Stacks.ContainsKey($key)){continue}
        $stack=$journal.Stacks[$key]
        for($i=0;$i -lt $stack.Count;$i++){if($stack[$i]-eq $tx -and $i -lt $stack.Count-1){for($j=$i+1;$j -lt $stack.Count;$j++){$blockTx=[string]$stack[$j]
                    [void]$blocking.Add([string]$journal.Batches[$blockTx].Prepared.batch_id)}}}}
    @($blocking|Sort-Object)
}

function Invoke-PdcReverseCompensation {
    param([string]$RunDir,$Prepared,[string]$Reason,[string[]]$FailurePaths,[string]$AttemptId)
    $state=Read-PdcRunState $RunDir
    $batchId=[string]$Prepared.batch_id
    $tx=[string]$Prepared.transaction_id
    try{
        [void](Add-PdcJournalRecord $RunDir 'BATCH_COMPENSATING' @{batch_id=$batchId
                transaction_id=$tx
                attempt_id=$AttemptId
                reason=$Reason
                paths=@($Prepared.items|ForEach-Object{$_.path})})
        $restored=@(Read-PdcJournal $RunDir|Where-Object{
                $_.type -eq 'PATH_RESTORED' -and $_.transaction_id -eq $tx -and $_.attempt_id -eq $AttemptId
            }|ForEach-Object{
                $_.path
            })
        for($i=0;$i -lt $Prepared.items.Count;$i++){$item=$Prepared.items[$i]
            if($restored -notcontains $item.path){continue}
            $target=Resolve-PdcTargetPath ([string]$state.target_root) ([string]$item.path)
            $reverse=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-reverse-$tx-$i.bak")
            $guard=$null
            try{if(-not(Test-PdcPathGuardHeld -TargetRoot ([string]$state.target_root) -TargetPath $target)){
                    $guard=Enter-PdcPathGuard ([string]$state.target_root) $target
                }
                if($item.op -eq 'create'){if(-not [System.IO.File]::Exists($reverse)-or (Get-PdcSha256 $reverse)-ne $item.expected_postimage_sha256){
                        throw "Reverse compensation source mismatch: $($item.path)"
                    }
                    if([System.IO.File]::Exists($target)){throw "Reverse compensation target appeared: $($item.path)"}
                    [System.IO.File]::Move($reverse,$target)}
                elseif($item.op -eq 'delete'){if(-not [System.IO.File]::Exists($target)-or (Get-PdcSha256 $target)-ne $item.preimage_sha256){
                        throw "Reverse compensation target mismatch: $($item.path)"
                    }
                    $displaced=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-rollforward-$tx-$i.bak")
                    [System.IO.File]::Move($target,$displaced)
                    if((Get-PdcSha256 $displaced)-ne $item.preimage_sha256){throw "Reverse compensation displaced mismatch: $($item.path)"}
                    [void](Add-PdcJournalRecord $RunDir 'BACKUP_VALIDATED' @{batch_id=$batchId
                            transaction_id=$tx
                            path=$item.path
                            backup_path=$displaced
                            kind='reverse_compensation'})
                    [System.IO.File]::Delete($displaced)}
                else{if(-not [System.IO.File]::Exists($reverse)-or (Get-PdcSha256 $reverse)-ne $item.expected_postimage_sha256){
                        throw "Reverse compensation source mismatch: $($item.path)"
                    }
                    $stage=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-rollforward-$tx-$i.new")
                    $displaced=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-rollforward-$tx-$i.bak")
                    Copy-PdcFileDurable $reverse $stage -CreateNew
                    [System.IO.File]::Replace($stage,$target,$displaced,$true)
                    if((Get-PdcSha256 $displaced)-ne $item.preimage_sha256){throw "Reverse compensation displaced mismatch: $($item.path)"}
                    [void](Add-PdcJournalRecord $RunDir 'BACKUP_VALIDATED' @{batch_id=$batchId
                            transaction_id=$tx
                            path=$item.path
                            backup_path=$displaced
                            kind='reverse_compensation'})
                    [System.IO.File]::Delete($displaced)}
                if($item.op -ne 'delete'-and (Get-PdcSha256 $target)-ne $item.expected_postimage_sha256){
                    throw "Reverse compensation verification failed: $($item.path)"
                }
            }finally{Exit-PdcPathGuard $guard}
        }
        $paths=@($Prepared.items|ForEach-Object{$_.path})
        [void](Add-PdcJournalRecord $RunDir 'BATCH_COMPENSATED' @{batch_id=$batchId
                transaction_id=$tx
                attempt_id=$AttemptId
                reason=$Reason
                paths=$paths
                kept_applied=$true})
        [void](Add-PdcJournalRecord $RunDir 'BATCH_RETURNED_TO_APPLIED' @{batch_id=$batchId
                transaction_id=$tx
                attempt_id=$AttemptId
                reason=$Reason
                paths=$paths})
        [pscustomobject]@{Status='COMPENSATED'
            BatchId=$batchId
            TransactionId=$tx
            AttemptId=$AttemptId
            Reason=$Reason
            Paths=@($FailurePaths)}
    }catch{return Stop-PdcBatch $RunDir $batchId $tx ('reverse_compensation_failed: '+$_.Exception.Message) $FailurePaths}
}

function Invoke-PdcReversePrepared {
    param([string]$RunDir,$Prepared,[switch]$Resume,[switch]$PartialApply,[hashtable]$TestHooks)
    if($PartialApply){return Invoke-PdcApplyCompensation $RunDir $Prepared 'interrupted_apply' @() $TestHooks}
    $state=Read-PdcRunState $RunDir
    $batchId=[string]$Prepared.batch_id
    $tx=[string]$Prepared.transaction_id
    $blocking=@(Get-PdcBlockingBatches $RunDir $Prepared)
    if($blocking.Count -gt 0){return [pscustomobject]@{Status='BLOCKED'
            BatchId=$batchId
            TransactionId=$tx
            BlockingBatches=$blocking}}
    if($Resume){$attemptRecord=@(Read-PdcJournal $RunDir|Where-Object{$_.type -eq 'BATCH_REVERSING' -and $_.transaction_id -eq $tx}|Select-Object -Last 1)
        if($attemptRecord.Count -eq 0){return Stop-PdcBatch $RunDir $batchId $tx 'reversal_attempt_missing' @()}
        $attempt=[string]$attemptRecord[0].attempt_id}else{$attempt=[guid]::NewGuid().ToString('D')}
    $restored=@(Read-PdcJournal $RunDir|Where-Object{
            $_.type -eq 'PATH_RESTORED' -and $_.transaction_id -eq $tx -and $_.attempt_id -eq $attempt
        }|ForEach-Object{
            $_.path
        })
    $targets=New-Object System.Collections.ArrayList
    for($i=0;$i -lt $Prepared.items.Count;$i++){$item=$Prepared.items[$i]
        $target=Resolve-PdcTargetPath ([string]$state.target_root) ([string]$item.path)
        $backup=Get-PdcEffectiveBackupPath $RunDir $item
        $reverse=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($target),".pdc-reverse-$tx-$i.bak")
        if($restored -contains $item.path){continue}
        $isReversed=if($item.op -eq 'create'){
            -not [System.IO.File]::Exists($target)
        }else{
            [System.IO.File]::Exists($target)-and (Get-PdcSha256 $target)-eq $item.preimage_sha256
        }
        if($Resume -and $isReversed){if([System.IO.File]::Exists($reverse)){if((Get-PdcSha256 $reverse)-ne $item.expected_postimage_sha256){
                    return Stop-PdcBatch $RunDir $batchId $tx 'reverse_displaced_validation_mismatch' @($item.path)
                }
                [void](Add-PdcJournalRecord $RunDir 'BACKUP_VALIDATED' @{batch_id=$batchId
                        transaction_id=$tx
                        path=$item.path
                        backup_path=$reverse
                        kind='reverse'})}
            [void](Add-PdcJournalRecord $RunDir 'PATH_RESTORED' @{batch_id=$batchId
                    transaction_id=$tx
                    attempt_id=$attempt
                    path=$item.path
                    op=$item.op})
            continue}
        [void]$targets.Add([pscustomobject]@{Item=$item
                Target=$target
                Backup=$backup
                Reverse=$reverse
                Index=$i})
    }
    $bad=New-Object System.Collections.ArrayList
    foreach($x in @($targets)){$item=$x.Item
        if($item.op -eq 'delete'){
            if([System.IO.File]::Exists($x.Target)-or -not [System.IO.File]::Exists($x.Backup)-or (Get-PdcSha256 $x.Backup)-ne $item.expected_displaced_sha256){
                [void]$bad.Add($item.path)
            }
        }elseif(-not [System.IO.File]::Exists($x.Target)-or (Get-PdcSha256 $x.Target)-ne $item.expected_postimage_sha256){
            [void]$bad.Add($item.path)
        }}
    $bad=@($bad|Sort-Object -Unique)
    if($bad.Count -gt 0){return Stop-PdcBatch $RunDir $batchId $tx 'reversal_preflight_divergence' $bad}
    if(-not $Resume){[void](Add-PdcJournalRecord $RunDir 'BATCH_REVERSING' @{batch_id=$batchId
                transaction_id=$tx
                attempt_id=$attempt
                paths=@($targets|ForEach-Object{$_.Item.path})})}
    try{foreach($x in @($targets)){$item=$x.Item
            $guard=$null
        try{$guard=Enter-PdcPathGuard ([string]$state.target_root) $x.Target
            Invoke-PdcTestHook $TestHooks 'BeforeReversePathMutation' ([pscustomobject]@{Item=$item
                    Target=$x.Target
                    Backup=$x.Reverse})
            if($item.op -eq 'create'){[System.IO.File]::Move($x.Target,$x.Reverse)
                $actual=Get-PdcSha256 $x.Reverse
                if($actual-ne $item.expected_postimage_sha256){$preserved=$x.Reverse+'.preserved'
                    Copy-PdcFileDurable $x.Reverse $preserved -CreateNew
                    [void](Add-PdcJournalRecord $RunDir 'BATCH_COMPENSATING' @{batch_id=$batchId
                            transaction_id=$tx
                            attempt_id=$attempt
                            reason='reverse_displaced_validation_mismatch'
                            paths=@($item.path)})
                    [System.IO.File]::Move($x.Reverse,$x.Target)
                    Exit-PdcPathGuard $guard
                    $guard=$null
                    return Invoke-PdcReverseCompensation $RunDir $Prepared 'reverse_displaced_validation_mismatch' @($item.path) $attempt}}
            elseif($item.op -eq 'delete'){Copy-PdcFileDurable $x.Backup $x.Target -CreateNew}
            else{$stage=[System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($x.Target),".pdc-reverse-$tx-$($x.Index).new")
                Copy-PdcFileDurable $x.Backup $stage -CreateNew
                [System.IO.File]::Replace($stage,$x.Target,$x.Reverse,$true)
                Invoke-PdcTestHook $TestHooks 'AfterReverseReplace' ([pscustomobject]@{Item=$item
                        Target=$x.Target
                        Backup=$x.Reverse})
                $actual=Get-PdcSha256 $x.Reverse
                if($actual -ne $item.expected_postimage_sha256){
                    # F25: mirror the create branch - preserve the external edit, put it back, return the batch to applied.
                    [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $x.Reverse $actual $TestHooks 'reverse-displaced')
                    $putback=$x.Reverse+'.putback'
                    [System.IO.File]::Replace($x.Reverse,$x.Target,$putback,$true)
                    # The put-back displaces whatever the target holds now; that must be the preimage this reversal wrote.
                    # A second edit landing in between is preserved and halts - never deleted, never certified.
                    $displaced=Get-PdcSha256 $putback
                    if($displaced -ne $item.preimage_sha256){
                        [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $putback $displaced $TestHooks 'reverse-putback')
                        [System.IO.File]::Delete($putback)
                        return Stop-PdcBatch $RunDir $batchId $tx 'reverse_putback_divergence' @($item.path)
                    }
                    [System.IO.File]::Delete($putback)
                    Exit-PdcPathGuard $guard
                    $guard=$null
                    return Invoke-PdcReverseCompensation $RunDir $Prepared 'reverse_displaced_validation_mismatch' @($item.path) $attempt
                }}
            Invoke-PdcTestHook $TestHooks 'AfterReverseMutation' ([pscustomobject]@{Item=$item
                    Target=$x.Target})
            if($item.op -ne 'create'-and (Get-PdcSha256 $x.Target)-ne $item.preimage_sha256){
                # Unexplained target state: do not roll forward over it (F6-class in reverse). Preserve, then halt.
                if([System.IO.File]::Exists($x.Target)){$actual=Get-PdcSha256 $x.Target
                    [void](Save-PdcPreservedPath $RunDir ([string]$item.path) $x.Target $actual $TestHooks 'reverse-unverified')}
                return Stop-PdcBatch $RunDir $batchId $tx 'post_restore_verification_failed' @($item.path)
            }
            if([System.IO.File]::Exists($x.Reverse)){[void](Add-PdcJournalRecord $RunDir 'BACKUP_VALIDATED' @{batch_id=$batchId
                        transaction_id=$tx
                        path=$item.path
                        backup_path=$x.Reverse
                        kind='reverse'})}
            [void](Add-PdcJournalRecord $RunDir 'PATH_RESTORED' @{batch_id=$batchId
                    transaction_id=$tx
                    attempt_id=$attempt
                    path=$item.path
                    op=$item.op})
        }finally{Exit-PdcPathGuard $guard}
    }}catch{if($_.Exception.Message -match 'interrupt'){throw}
        return Invoke-PdcReverseCompensation $RunDir $Prepared ('reverse_error: '+$_.Exception.Message) @() $attempt}
    [void](Add-PdcJournalRecord $RunDir 'BATCH_REVERSED' @{batch_id=$batchId
            transaction_id=$tx
            paths=@($Prepared.items|ForEach-Object{$_.path})})
    foreach($x in @($targets)){if([System.IO.File]::Exists($x.Reverse)){[System.IO.File]::Delete($x.Reverse)}}
    [pscustomobject]@{Status='REVERSED'
        BatchId=$batchId
        TransactionId=$tx
        RebuildEpoch=$true}
}

function Invoke-PdcBatchReverse {
    param([string]$RunDir,[string]$BatchId,[hashtable]$TestHooks,$LockContext)
    $lock=$null
    try{if($null -ne $LockContext){Assert-PdcLockContext $RunDir $LockContext}else{$lock=Enter-PdcRunLock -RunDir $RunDir -TestHooks $TestHooks}
        Assert-PdcRunActive $RunDir
        $prepared=Get-PdcPreparedBatch $RunDir $BatchId $null
        Invoke-PdcReversePrepared $RunDir $prepared -TestHooks $TestHooks}finally{if($null -ne $lock){Exit-PdcRunLock $lock}}
}

function Invoke-PdcRecovery {
    param([string]$RunDir,$LockContext,[hashtable]$TestHooks)
    $lock=$null
    try{
        if($null -ne $LockContext){Assert-PdcLockContext $RunDir $LockContext}else{$lock=Enter-PdcRunLock -RunDir $RunDir -TestHooks $TestHooks}
        $records=@(Read-PdcJournal $RunDir)
        if(@($records|Where-Object{$_.type -eq 'RESTORED'}).Count -gt 0){return [pscustomobject]@{Status='RESTORED'
                Actions=@()}}
        if(@($records|Where-Object{$_.type -eq 'RUN_CLOSED'}).Count -gt 0){return [pscustomobject]@{Status='CLOSED'
                Actions=@()}}
        if($records.Count -gt 0 -and $records[-1].type -eq 'RUN_TERMINATED'){$run=Read-PdcRunState $RunDir
            $root=[string]$run.target_root
            $integrity=Test-PdcEpochMetadataIntegrity $RunDir 0
            if(-not $integrity.Valid){return Stop-PdcRestore $RunDir 'epoch_metadata_integrity_failed' $integrity.Paths}
            $snapshot=ConvertTo-PdcDictionary (Get-PdcEpochManifest $RunDir 0)
            $snapshotDirs=@(Get-PdcEpochTopology $RunDir 0)
            $recoveryExclude=@(Resolve-PdcRunExclusions -RunDir $RunDir -Exclude $null)
            $failed=@(Get-PdcRestoreStateFailures $root $snapshot $snapshotDirs $recoveryExclude)
            if($failed.Count -gt 0){Save-PdcRestoreDrift $RunDir $root $snapshot $TestHooks $recoveryExclude
                return Stop-PdcRestore $RunDir 'restore_terminal_revalidation_failed' $failed}
            # F31: never finalize RESTORED over a stage whose state cannot be established.
            $unknownStages=@(Get-PdcWorkflowStages $RunDir $root|Where-Object{$_.Presence -eq 'unknown'}|ForEach-Object{$_.Path})
            if($unknownStages.Count -gt 0){return Stop-PdcRestore $RunDir 'stage_state_unknown' $unknownStages}
            $preserved=Get-PdcPreservedReport $RunDir
            [void](Add-PdcJournalRecord $RunDir 'RESTORED' @{epoch=0
                    preserved=$preserved})
            $notRestorable=Get-PdcNotRestorableReport $RunDir $root $recoveryExclude
            return [pscustomobject]@{Status='RESTORED'
                Preserved=$preserved
                NotRestorable=$notRestorable.Paths
                NotRestorableDetails=$notRestorable.Details
                Terminated=$true}}
        $pendingRestore=@($records|Where-Object{
                $_.type -eq 'RESTORE_PREPARED'
            }).Count -gt 0 -and @($records|Where-Object{
                $_.type -in @('RESTORED','RESTORE_HALTED')
            }).Count -eq 0
        if(@($records|Where-Object{$_.type -eq 'RESTORE_HALTED'}).Count -gt 0){return [pscustomobject]@{Status='HALTED'
                Actions=@()
                Reason='restore_halted'}}
        if($pendingRestore){$context=if($null -ne $LockContext){$LockContext}else{$lock}
            return Invoke-PdcWholeRunRestore -RunDir $RunDir -Resume -LockContext $context -TestHooks $TestHooks}
        $result=New-Object System.Collections.ArrayList
        $journal=Get-PdcJournalState $RunDir
        foreach($entry in $journal.Batches.GetEnumerator()){$status=[string]$entry.Value.Status
            if($status -in @('BATCH_APPLYING','PATH_MUTATION_INTENT','PATH_MUTATION_PROVEN','PATH_WRITTEN','BACKUP_VALIDATED','BATCH_COMPENSATING')){
                [void]$result.Add((Invoke-PdcApplyCompensation $RunDir $entry.Value.Prepared 'interrupted_apply' @() $TestHooks))
            }elseif($status -eq 'PATH_RESTORED'){$lastRestore=@($records|Where-Object{
                        $_.type -eq 'PATH_RESTORED' -and $_.transaction_id -eq $entry.Key
                    }|Select-Object -Last 1)
                if($lastRestore.Count -gt 0 -and [string]$lastRestore[0].attempt_id -like 'apply-*'){
                    [void]$result.Add((Invoke-PdcApplyCompensation $RunDir $entry.Value.Prepared 'interrupted_apply' @() $TestHooks))
                }else{
                    [void]$result.Add((Invoke-PdcReversePrepared $RunDir $entry.Value.Prepared -Resume -TestHooks $TestHooks))
                }}elseif($status -eq 'BATCH_REVERSING'){
                    [void]$result.Add((Invoke-PdcReversePrepared $RunDir $entry.Value.Prepared -Resume -TestHooks $TestHooks))
                }elseif($status -eq 'BATCH_APPLIED'){
                    [void]$result.Add((Complete-PdcAppliedCleanup $RunDir $entry.Value.Prepared))
                }elseif($status -eq 'BATCH_HALTED'){[void]$result.Add([pscustomobject]@{Status='HALTED'
                        BatchId=$entry.Value.Prepared.batch_id
                        TransactionId=$entry.Key})}}
        $overall=if(@($result|Where-Object{$_.Status -eq 'HALTED'}).Count -gt 0){'HALTED'}else{'RECOVERED'}
        [pscustomobject]@{Status=$overall
            Actions=@($result)}
    }finally{if($null -ne $lock){Exit-PdcRunLock $lock}}
}

function Get-PdcOwnedChangeSet {
    param([string]$RunDir)
    $run=Read-PdcRunState $RunDir
    # F34: a closed run's answer is the snapshot it journalled at close. Recomputing against the live tree could
    # credit a later run's content to it, and this function takes no binding lock.
    $closeRecord=@(Read-PdcJournal $RunDir|Where-Object{$_.type -eq 'RUN_CLOSED'})
    if($closeRecord.Count -gt 0){$snapshot=$closeRecord[0].owned_change_set
        return [pscustomobject]@{Owned=@($snapshot.Owned)
            Total=@($snapshot.Total)
            TotalMinusOwned=@($snapshot.TotalMinusOwned)
            Closed=$true}}
    # F36: a run that never built an epoch has no baseline, and nothing to own: a batch binds to an existing
    # epoch, so no transaction can exist. Anything else is a corrupt run and must not read as an empty change set.
    if([int]$run.current_epoch -lt 0){
        if(@(Get-PdcTransactionStates @(Read-PdcJournal $RunDir)).Count -gt 0){throw 'Run has transactions but no epoch'}
        return [pscustomobject]@{Owned=@()
            Total=@()
            TotalMinusOwned=@()
            Baseline=$false}}
    $journal=Get-PdcJournalState $RunDir
    $owned=New-Object System.Collections.ArrayList
    foreach($entry in $journal.Stacks.GetEnumerator()){if($entry.Value.Count -eq 0){continue}
        $tx=[string]$entry.Value[$entry.Value.Count-1]
        $prepared=$journal.Batches[$tx].Prepared
        $item=@($prepared.items|Where-Object{$_.path -eq $entry.Key})[0]
        $target=Resolve-PdcTargetPath ([string]$run.target_root) $entry.Key
        $matches=if($item.op -eq 'delete'){
            -not [System.IO.File]::Exists($target)
        }else{
            [System.IO.File]::Exists($target)-and (Get-PdcSha256 $target)-eq $item.expected_postimage_sha256
        }
        if($matches){[void]$owned.Add($entry.Key)}}
    $base=ConvertTo-PdcDictionary (Get-PdcEpochManifest $RunDir 0)
    # F34: compare under the policy epoch-0 was built with, not the defaults.
    $live=Get-PdcManifest ([string]$run.target_root) -Exclude @(Resolve-PdcRunExclusions -RunDir $RunDir -Exclude $null)
    $total=New-Object System.Collections.ArrayList
    foreach($k in $base.Keys){if(-not $live.Contains($k)-or $live[$k].sha256-ne $base[$k].sha256){[void]$total.Add($k)}}
    foreach($k in $live.Keys){if(-not $base.ContainsKey($k)){[void]$total.Add($k)}}
    $total=@($total|Sort-Object -Unique)
    $owned=@($owned|Sort-Object -Unique)
    [pscustomobject]@{Owned=$owned
        Total=$total
        TotalMinusOwned=@($total|Where-Object{$owned -notcontains $_})}
}

# F34: every name the library ever creates in a target begins '.pdc-'. Walks the whole tree regardless of the
# exclusion policy (those names are excluded from every manifest, so nothing else would ever see them) and never
# descends through a reparse point.
function Get-PdcTransactionArtifacts {
    param([string]$TargetRoot)
    $root=Get-PdcCanonicalRoot $TargetRoot
    $queue=New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($root)
    $hits=New-Object System.Collections.ArrayList
    while($queue.Count -gt 0){$dir=$queue.Dequeue()
        foreach($entry in @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction Stop)){
            if($entry.Name -like '.pdc-*'){[void]$hits.Add(($entry.FullName.Substring($root.Length).TrimStart('\','/') -replace '\\','/'))
                continue}
            if($entry.PSIsContainer -and ($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0){$queue.Enqueue($entry.FullName)}
        }}
    @($hits|Sort-Object)
}

# F34: absence proven the abandon-binding way - the parent lists successfully and does not contain the name.
function Test-PdcPositivelyAbsent {
    param([string]$Path)
    $parent=[System.IO.Path]::GetDirectoryName($Path)
    if([string]::IsNullOrWhiteSpace($parent)-or -not [System.IO.Directory]::Exists($parent)){return $false}
    try{$names=@([System.IO.Directory]::EnumerateFileSystemEntries($parent)|ForEach-Object{[System.IO.Path]::GetFileName($_)})}catch{return $false}
    -not ($names -contains [System.IO.Path]::GetFileName($Path))
}

# F34: directories that are in scope, absent from epoch-0's topology, and positively empty. Reported at close,
# never refused: an empty directory carries no content into a later run.
function Get-PdcResidualDirectories {
    param([string]$RunDir,[string]$TargetRoot)
    # F36: with no epoch the workflow never staged or created anything, so no directory can be its residue.
    if([int](Read-PdcRunState $RunDir).current_epoch -lt 0){return @()}
    $exclude=@(Resolve-PdcRunExclusions -RunDir $RunDir -Exclude $null)
    $start=@(Get-PdcEpochTopology -RunDir $RunDir -Epoch 0)
    $result=New-Object System.Collections.ArrayList
    foreach($dir in @(Get-PdcScopeDirectories -TargetRoot $TargetRoot -Exclude $exclude)){
        if($start -contains $dir){continue}
        $full=Resolve-PdcTargetPath $TargetRoot $dir
        try{$entries=@([System.IO.Directory]::EnumerateFileSystemEntries($full))}catch{continue}
        if($entries.Count -eq 0){[void]$result.Add($dir)}}
    @($result|Sort-Object)
}

# F34: ends a quiescent run and makes its binding terminal, so the next run takes the target without
# abandon-binding. Never modifies the target: it refuses rather than recovering, reversing, or deleting.
function Invoke-PdcCloseRun {
    param([string]$RunDir,[string]$Reason)
    if([string]::IsNullOrWhiteSpace($Reason)){throw 'A close reason is required'}
    $refuse={param($why,$items)[pscustomobject]@{Status='REFUSED'
            Reason=$why
            Items=@($items)}}
    $lock=$null
    $result=$null
    try{
        try{$lock=Enter-PdcRunLock -RunDir $RunDir -RequireQuiescent}catch{
            if($_.Exception.Message -like 'run_not_quiescent*'){return (& $refuse 'run_not_quiescent' @($_.Exception.Message))}
            throw}
        $records=@(Read-PdcJournal $RunDir)
        $types=@($records|ForEach-Object{[string]$_.type})
        $run=Read-PdcRunState $RunDir
        $root=[string]$run.target_root
        if($types -contains 'RUN_CLOSED'){$close=@($records|Where-Object{$_.type -eq 'RUN_CLOSED'})[0]
            $result=[pscustomobject]@{Status='CLOSED'
                AlreadyClosed=$true
                OwnedChangeSet=$close.owned_change_set
                ResidualDirectories=@($close.residual_directories)}}
        elseif($types -contains 'RESTORED'){$result=[pscustomobject]@{Status='ALREADY_TERMINAL'}}
        elseif($types -contains 'RESTORE_PREPARED'){$result=& $refuse 'restore_incomplete' @()}
        else{
            $states=@(Get-PdcTransactionStates $records)
            $open=@($states|Where-Object{-not (Test-PdcTransactionTerminal $_)}|ForEach-Object{"$($_.batch_id) ($($_.transaction_id)): $($_.state)"})
            if($open.Count -gt 0){$result=& $refuse 'batch_not_terminal' $open}
            else{
                $artifacts=@(Get-PdcTransactionArtifacts $root)
                $unknown=@(Get-PdcWorkflowStages $RunDir $root|Where-Object{$_.Presence -eq 'unknown'}|ForEach-Object{$_.Path})
                if($artifacts.Count -gt 0){$result=& $refuse 'artifacts_present' $artifacts}
                elseif($unknown.Count -gt 0){$result=& $refuse 'stage_state_unknown' $unknown}
                else{
                    $journal=Get-PdcJournalState $RunDir
                    $diverged=New-Object System.Collections.ArrayList
                    foreach($entry in $journal.Stacks.GetEnumerator()){if($entry.Value.Count -eq 0){continue}
                        $tx=[string]$entry.Value[$entry.Value.Count-1]
                        $item=@($journal.Batches[$tx].Prepared.items|Where-Object{$_.path -eq $entry.Key})[0]
                        $target=Resolve-PdcTargetPath $root $entry.Key
                        if($item.op -eq 'delete'){if(-not (Test-PdcPositivelyAbsent $target)){[void]$diverged.Add("$($entry.Key): expected absent (delete), not proven absent")}}
                        else{$presence=Get-PdcPathPresence $target
                            if($presence -ne 'present'){[void]$diverged.Add("$($entry.Key): expected postimage, path $presence")}
                            else{$hash=$null
                                try{$hash=Get-PdcSha256 $target}catch{}
                                if($hash -ne [string]$item.expected_postimage_sha256){[void]$diverged.Add("$($entry.Key): content differs from the applied postimage")}}}}
                    if($diverged.Count -gt 0){$result=& $refuse 'owned_state_diverged' @($diverged)}
                    else{
                        $owned=Get-PdcOwnedChangeSet $RunDir
                        $residual=@(Get-PdcResidualDirectories $RunDir $root)
                        $snapshot=[ordered]@{Owned=@($owned.Owned)
                            Total=@($owned.Total)
                            TotalMinusOwned=@($owned.TotalMinusOwned)}
                        $batches=@($states|ForEach-Object{[pscustomobject][ordered]@{batch_id=$_.batch_id
                                    transaction_id=$_.transaction_id
                                    state=$_.state}})
                        [void](Add-PdcJournalRecord -RunDir $RunDir -Type 'RUN_CLOSED' -Data @{reason=$Reason
                                owned_change_set=$snapshot
                                batches=$batches
                                residual_directories=$residual})
                        $result=[pscustomobject]@{Status='CLOSED'
                            AlreadyClosed=$false
                            OwnedChangeSet=[pscustomobject]$snapshot
                            ResidualDirectories=$residual}}}}}
    }finally{if($null -ne $lock){Exit-PdcRunLock $lock}}
    if($result.Status -in @('CLOSED','ALREADY_TERMINAL')){
        # Report the binding state actually written by the lock exit, not the one intended.
        $path=Get-PdcTargetLockPath -RunDir $RunDir
        $binding=$null
        try{$binding=[System.IO.File]::ReadAllText($path)|ConvertFrom-Json}catch{}
        $state=if($null -ne $binding){[string]$binding.binding_state}else{'unreadable'}
        $result|Add-Member NoteProperty BindingPath $path
        $result|Add-Member NoteProperty BindingState $state
        if($state -ne 'terminal'){$result|Add-Member NoteProperty Reason 'binding_not_terminal'
            $result.Status='PARTIAL'}}
    $result
}
