$script:PdcHeldTargetLocks=@{}

function Get-PdcJournalTypes {
    @('RUN_START','EPOCH_BUILT','EPOCH_METADATA_INVALID','LOCK_STALE_TAKEOVER','BATCH_PREPARED','BATCH_STALE','BATCH_APPLYING',
        'PATH_MUTATION_INTENT','PATH_MUTATION_PROVEN','PATH_MUTATION_RESOLVED','PATH_STAGED','PATH_WRITTEN','BACKUP_VALIDATED','BATCH_APPLIED','BATCH_COMPENSATING',
        'COMPENSATION_PATH_INTENT','BATCH_COMPENSATED','BATCH_RETURNED_TO_APPLIED','BATCH_REVERSING','PATH_RESTORED','BATCH_REVERSED',
        'BATCH_HALTED','CLEANUP_DONE','RESTORE_PREPARED','RESTORE_SCOPE_EXTENDED','RESTORE_DIRECTORY_DELETING','RESTORE_DIRECTORY_CREATING',
        'RESTORE_PATH_DELETING','RESTORE_PATH_APPLYING','RESTORE_PATH_VERIFIED','RESTORE_PATH_CLEANED','PATH_PRESERVED',
        'PRESERVE_COMPLETE','BATCH_REVERSED_BY_RESTORE','EPOCHS_INVALIDATED','RESTORE_HALTED','RUN_TERMINATED','RESTORED','RUN_CLOSED')
}

# F34: the transaction-scoped records that move a transaction's state, shared by the validator and close-run so
# both derive exactly the same state for every transaction.
function Get-PdcTransactionStateTypes {
    # Every transaction-scoped record counts: PATH_STAGED, PATH_MUTATION_RESOLVED and COMPENSATION_PATH_INTENT
    # only ever occur mid-flight, so a journal whose last record for a transaction is one of them is not terminal.
    @('BATCH_APPLYING','PATH_MUTATION_INTENT','PATH_STAGED','PATH_MUTATION_PROVEN','PATH_MUTATION_RESOLVED','PATH_WRITTEN',
        'BACKUP_VALIDATED','BATCH_APPLIED','CLEANUP_DONE','BATCH_COMPENSATING','COMPENSATION_PATH_INTENT','BATCH_COMPENSATED',
        'BATCH_RETURNED_TO_APPLIED','BATCH_REVERSING','PATH_RESTORED','BATCH_REVERSED','BATCH_HALTED')
}

function Get-PdcTransactionStates {
    param([object[]]$Records)
    $stateTypes=@(Get-PdcTransactionStateTypes)
    $order=New-Object System.Collections.ArrayList
    $states=New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach($record in @($Records)){$type=[string]$record.type
        if($type -eq 'BATCH_PREPARED'){$tx=[string]$record.transaction_id
            $states[$tx]=[pscustomobject]@{batch_id=[string]$record.batch_id
                transaction_id=$tx
                state='BATCH_PREPARED'
                kept_applied=$false}
            [void]$order.Add($tx)
            continue}
        if($null -eq $record.PSObject.Properties['transaction_id']){continue}
        $tx=[string]$record.transaction_id
        if(-not $states.ContainsKey($tx)){continue}
        if($type -eq 'BATCH_REVERSED_BY_RESTORE'){$states[$tx].state=$type
            continue}
        if($stateTypes -contains $type){$states[$tx].state=$type
            if($type -eq 'BATCH_COMPENSATED'){$states[$tx].kept_applied=($null -ne $record.PSObject.Properties['kept_applied'] -and [bool]$record.kept_applied)}}
    }
    @($order|ForEach-Object{$states[$_]})
}

# F34: a transaction is terminal when nothing of it is left in flight. A terminal state alone does not prove the
# target matches the journal; close-run also inventories artifacts and verifies owned state.
function Test-PdcTransactionTerminal {
    param($State)
    $s=[string]$State.state
    $s -in @('CLEANUP_DONE','BATCH_RETURNED_TO_APPLIED','BATCH_REVERSED') -or ($s -eq 'BATCH_COMPENSATED' -and -not [bool]$State.kept_applied)
}

function Get-PdcRequiredJournalFields {
    param([string]$Type)
    switch($Type){
        'RUN_START'{@('run_id','target_root')}
        'EPOCH_BUILT'{@('epoch','file_count','directory_count','manifest_sha256','topology_sha256')}
        'EPOCH_METADATA_INVALID'{@('epoch','paths')}
        'LOCK_STALE_TAKEOVER'{@('pid','owner_run_dir')}
        'BATCH_PREPARED'{@('batch_id','transaction_id','epoch','items')}
        'BATCH_STALE'{@('batch_id','failures')}
        'BATCH_APPLYING'{@('batch_id','transaction_id')}
        'PATH_MUTATION_INTENT'{@('batch_id','transaction_id','mutation_id','path','op')}
        'PATH_MUTATION_PROVEN'{@('batch_id','transaction_id','mutation_id','path','op')}
        'PATH_MUTATION_RESOLVED'{@('batch_id','transaction_id','mutation_id','path','op','state')}
        'PATH_STAGED'{@('batch_id','transaction_id','mutation_id','path','file_id')}
        'PATH_WRITTEN'{@('batch_id','transaction_id','path','op')}
        'BACKUP_VALIDATED'{@('batch_id','transaction_id','path','backup_path')}
        'BATCH_APPLIED'{@('batch_id','transaction_id','paths')}
        'BATCH_COMPENSATING'{@('batch_id','transaction_id','attempt_id','reason')}
        'COMPENSATION_PATH_INTENT'{@('batch_id','transaction_id','attempt_id','mutation_id','path','op')}
        'BATCH_COMPENSATED'{@('batch_id','transaction_id','attempt_id','reason')}
        'BATCH_RETURNED_TO_APPLIED'{@('batch_id','transaction_id','attempt_id','reason','paths')}
        'BATCH_REVERSING'{@('batch_id','transaction_id','attempt_id','paths')}
        'PATH_RESTORED'{@('batch_id','transaction_id','attempt_id','path','op')}
        'BATCH_REVERSED'{@('batch_id','transaction_id','paths')}
        'BATCH_HALTED'{@('batch_id','transaction_id','reason','paths')}
        'CLEANUP_DONE'{@('batch_id','transaction_id')}
        'RESTORE_PREPARED'{@('epoch','items')}
        'RESTORE_SCOPE_EXTENDED'{@('items')}
        'RESTORE_DIRECTORY_DELETING'{@('operation_id','path')}
        'RESTORE_DIRECTORY_CREATING'{@('operation_id','path')}
        'RESTORE_PATH_DELETING'{@('batch_id','transaction_id','operation_id','path','backup_path','expected_displaced_sha256')}
        'RESTORE_PATH_APPLYING'{@('batch_id','transaction_id','operation_id','path','backup_path','expected_displaced_sha256')}
        'RESTORE_PATH_VERIFIED'{@('batch_id','transaction_id','operation_id','path','snapshot_sha256')}
        'RESTORE_PATH_CLEANED'{@('operation_id','path')}
        'PATH_PRESERVED'{@('path','sha256','preserved_path')}
        'PRESERVE_COMPLETE'{@('paths')}
        'BATCH_REVERSED_BY_RESTORE'{@('batch_id','transaction_id','paths')}
        'EPOCHS_INVALIDATED'{@('epochs')}
        'RESTORE_HALTED'{@('reason','paths')}
        'RUN_TERMINATED'{@('reason')}
        'RESTORED'{@('epoch','preserved')}
        'RUN_CLOSED'{@('reason','owned_change_set','batches','residual_directories')}
        default{@()}
    }
}

function Get-PdcJournalRecordHash {
    param($Record)
    $ordered=[ordered]@{}
    foreach($property in $Record.PSObject.Properties){if($property.Name -ne 'record_hash'){$ordered[$property.Name]=$property.Value}}
    Get-PdcStringSha256 ($ordered|ConvertTo-Json -Depth 40 -Compress)
}

function Assert-PdcJournalRecords {
    param([object[]]$Records)
    $known=@(Get-PdcJournalTypes)
    $previous=''
    $seenRun=$false
    $terminated=$false
    $restored=$false
    $transactions=New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $labels=New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $restoreOpen=$false
    $invalidated=$false
    $closed=$false
    $keptApplied=New-Object 'System.Collections.Generic.Dictionary[string,bool]' ([System.StringComparer]::OrdinalIgnoreCase)
    for($i=0;$i -lt $Records.Count;$i++){
        $record=$Records[$i]
        $line=$i+1
        $type=[string]$record.type
        if($known -notcontains $type){throw "Journal event type corruption at line $line"}
        foreach($field in @('seq','ts','type','prev_hash','record_hash')){
            if($null -eq $record.PSObject.Properties[$field]){
                throw "Journal schema corruption at line ${line}: missing $field"
            }
        }
        foreach($field in @(Get-PdcRequiredJournalFields $type)){
            if($null -eq $record.PSObject.Properties[$field]){
                throw "Journal schema corruption at line ${line}: missing $field"
            }
        }
        if([int]$record.seq -ne $line){throw "Journal sequence corruption at line $line"}
        if([string]$record.prev_hash -ne $previous){throw "Journal hash-chain corruption at line $line"}
        if([string]$record.record_hash -ne (Get-PdcJournalRecordHash $record)){throw "Journal record checksum corruption at line $line"}
        if($restored){throw "Journal transition corruption after RESTORED at line $line"}
        if($closed){throw "Journal transition corruption after RUN_CLOSED at line $line"}
        if($terminated -and $type -notin @('PATH_PRESERVED','RESTORE_HALTED','RESTORED')){
            throw "Journal transition corruption after RUN_TERMINATED at line $line"
        }
        if($type -eq 'RUN_START'){if($seenRun -or $line -ne 1){throw "Journal RUN_START transition corruption at line $line"}
            $seenRun=$true}elseif(-not $seenRun){throw 'Journal does not begin with RUN_START'}
        if($type -eq 'BATCH_PREPARED'){
            $tx=[string]$record.transaction_id
            if($transactions.ContainsKey($tx)-or -not $labels.Add([string]$record.batch_id)){throw "Journal duplicate transaction identity at line $line"}
            $transactions[$tx]='BATCH_PREPARED'
        }elseif($null -ne $record.PSObject.Properties['transaction_id'] -and $type -notmatch '^RESTORE_PATH_'){
            $tx=[string]$record.transaction_id
            if($type -eq 'BATCH_REVERSED_BY_RESTORE'){
                if(-not $transactions.ContainsKey($tx)-or -not $restoreOpen){throw "Journal restore unwind transition corruption at line $line"}
                $transactions[$tx]=$type
            }elseif($tx -ne '__restore__'){
                if(-not $transactions.ContainsKey($tx)){throw "Journal transaction join corruption at line $line"}
                $current=$transactions[$tx]
                if($type -eq 'BATCH_APPLYING' -and $current -ne 'BATCH_PREPARED'){throw "Journal apply transition corruption at line $line"}
                if($type -eq 'BATCH_APPLIED' -and $current -notin @('BATCH_APPLYING','PATH_MUTATION_INTENT','PATH_MUTATION_PROVEN',
                    'PATH_WRITTEN','BACKUP_VALIDATED')){
                    throw "Journal applied transition corruption at line $line"
                }
                if($type -eq 'CLEANUP_DONE' -and $current -ne 'BATCH_APPLIED'){throw "Journal cleanup transition corruption at line $line"}
                if($type -eq 'BATCH_REVERSING' -and $current -notin @('BATCH_APPLIED','CLEANUP_DONE','BATCH_RETURNED_TO_APPLIED')){
                    throw "Journal reversal transition corruption at line $line"
                }
                if($type -eq 'BATCH_COMPENSATING' -and $current -notin @('BATCH_APPLYING','PATH_MUTATION_INTENT','PATH_MUTATION_PROVEN',
                    'PATH_WRITTEN','BACKUP_VALIDATED','BATCH_COMPENSATING','PATH_RESTORED','BATCH_REVERSING')){
                    throw "Journal compensation transition corruption at line $line"
                }
                if($type -eq 'BATCH_COMPENSATED' -and $current -notin @('BATCH_COMPENSATING','PATH_RESTORED','BACKUP_VALIDATED','BATCH_REVERSED')){
                    throw "Journal compensated transition corruption at line $line"
                }
                # F34: only a compensation that kept the batch applied may return it to applied.
                if($type -eq 'BATCH_RETURNED_TO_APPLIED' -and ($current -ne 'BATCH_COMPENSATED' -or -not ($keptApplied.ContainsKey($tx) -and $keptApplied[$tx]))){
                    throw "Journal return-to-applied transition corruption at line $line"
                }
                if($type -eq 'BATCH_COMPENSATED'){$keptApplied[$tx]=($null -ne $record.PSObject.Properties['kept_applied'] -and [bool]$record.kept_applied)}
                if($type -eq 'BATCH_REVERSED' -and $current -notin @('BATCH_REVERSING','PATH_RESTORED','BACKUP_VALIDATED','BATCH_COMPENSATING')){
                    throw "Journal reversed transition corruption at line $line"
                }
                if($type -in @('BATCH_APPLYING','PATH_MUTATION_INTENT','PATH_MUTATION_PROVEN','PATH_WRITTEN','BACKUP_VALIDATED',
                    'BATCH_APPLIED','CLEANUP_DONE','BATCH_COMPENSATING','BATCH_COMPENSATED','BATCH_RETURNED_TO_APPLIED',
                    'BATCH_REVERSING','PATH_RESTORED','BATCH_REVERSED','BATCH_HALTED')){
                    $transactions[$tx]=$type
                }
            }
        }
        if($type -eq 'RESTORE_PREPARED'){$restoreOpen=$true}
        if($type -in @('RESTORE_SCOPE_EXTENDED','RESTORE_DIRECTORY_DELETING','RESTORE_DIRECTORY_CREATING','RESTORE_PATH_DELETING',
            'RESTORE_PATH_APPLYING','RESTORE_PATH_VERIFIED','RESTORE_PATH_CLEANED','PRESERVE_COMPLETE','EPOCHS_INVALIDATED',
            'RESTORE_HALTED','RUN_TERMINATED','RESTORED') -and -not $restoreOpen){
            throw "Journal restore transition corruption at line $line"
        }
        if($type -eq 'EPOCHS_INVALIDATED'){$invalidated=$true}
        if($type -eq 'RUN_TERMINATED'){if(-not $invalidated){throw "RUN_TERMINATED before EPOCHS_INVALIDATED at line $line"}
            $terminated=$true}
        if($type -eq 'RESTORED'){if(-not $terminated){throw "RESTORED before RUN_TERMINATED at line $line"}
            $restored=$true}
        # F34: a close marker is valid only over a run with no restore and every transaction terminal, and its
        # batches payload must state exactly the derived states - a hand-written marker cannot end a live run.
        if($type -eq 'RUN_CLOSED'){
            if($restoreOpen -or $terminated){throw "Journal RUN_CLOSED transition corruption at line $line"}
            $derived=@(if($i -gt 0){Get-PdcTransactionStates @($Records[0..($i-1)])})
            foreach($state in $derived){if(-not (Test-PdcTransactionTerminal $state)){throw "Journal RUN_CLOSED over non-terminal transaction at line $line"}}
            $claimed=@($record.batches)
            if($claimed.Count -ne $derived.Count){throw "Journal RUN_CLOSED batches payload corruption at line $line"}
            for($k=0;$k -lt $derived.Count;$k++){$c=$claimed[$k]
                if($null -eq $c -or [string]$c.transaction_id -ne $derived[$k].transaction_id -or [string]$c.batch_id -ne $derived[$k].batch_id -or
                    [string]$c.state -ne $derived[$k].state){throw "Journal RUN_CLOSED batches payload corruption at line $line"}}
            $closed=$true}
        $previous=[string]$record.record_hash
    }
}

function Read-PdcJournal {
    param([Parameter(Mandatory=$true)][string]$RunDir)
    $path=[System.IO.Path]::Combine($RunDir,'journal.jsonl')
    if(-not [System.IO.File]::Exists($path)){return @()}
    $bytes=$null
    for($attempt=0;$attempt -lt 20;$attempt++){try{$bytes=[System.IO.File]::ReadAllBytes($path)
            break}catch{if($attempt -eq 19){throw}
            Start-Sleep -Milliseconds 10}}
    if($bytes.Length -eq 0){return @()}
    $endsLf=$bytes[$bytes.Length-1] -eq 10
    if(-not $endsLf){$lastLf=-1
        for($i=$bytes.Length-1;$i -ge 0;$i--){if($bytes[$i]-eq 10){$lastLf=$i
                break}}
        if($lastLf -lt 0){return @()}
        $complete=New-Object byte[] ($lastLf+1)
        [Array]::Copy($bytes,0,$complete,0,$lastLf+1)
        $bytes=$complete}
    $text=(New-Object System.Text.UTF8Encoding($false,$true)).GetString($bytes)
    $lines=@($text -split "`n",-1)
    $records=New-Object System.Collections.ArrayList
    for($i=0;$i -lt $lines.Count-1;$i++){$line=$lines[$i].TrimEnd("`r")
        if([string]::IsNullOrWhiteSpace($line)){throw "Journal corruption at line $($i+1)"}
        try{$record=$line|ConvertFrom-Json -ErrorAction Stop}catch{throw "Journal corruption at line $($i+1): $($_.Exception.Message)"}
        [void]$records.Add($record)}
    Assert-PdcJournalRecords @($records)
    @($records)
}

function Get-PdcCanonicalTargetIdentity {
    param([string]$TargetRoot)
    $root=Get-PdcCanonicalRoot $TargetRoot
    $handle=[PdcNativeMethods]::CreateFile($root,0,7,[IntPtr]::Zero,3,0x02000000,[IntPtr]::Zero)
    if($handle.IsInvalid){throw (New-Object System.ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))}
    try{(Get-PdcCanonicalRoot (Get-PdcFinalHandlePath $handle)).ToUpperInvariant()}finally{$handle.Dispose()}
}

function Get-PdcTargetLockPath {
    param([string]$RunDir,[string]$TargetRoot)
    if([string]::IsNullOrWhiteSpace($TargetRoot)){$TargetRoot=[string](Read-PdcRunState $RunDir).target_root}
    $identity=Get-PdcCanonicalTargetIdentity $TargetRoot
    $registry=[System.IO.Path]::Combine($env:TEMP,'pdc-target-locks')
    [void][System.IO.Directory]::CreateDirectory($registry)
    [System.IO.Path]::Combine($registry,((Get-PdcStringSha256 $identity)+'.lock'))
}

function Test-PdcTargetLockHeld {
    param([string]$RunDir)
    if(-not(Test-Path -LiteralPath ([System.IO.Path]::Combine($RunDir,'run.json')))){return $false}
    $path=Get-PdcTargetLockPath $RunDir
    $canonical=Get-PdcCanonicalRoot $RunDir
    $script:PdcHeldTargetLocks.ContainsKey($path) -and $script:PdcHeldTargetLocks[$path].RunDir.Equals($canonical,[System.StringComparison]::OrdinalIgnoreCase)
}

function Assert-PdcLockContext {
    param([string]$RunDir,$LockContext)
    if($null -eq $LockContext){throw 'An internal target-lock context is required'}
    $canonical=Get-PdcCanonicalRoot $RunDir
    if(-not $LockContext.RunDir.Equals($canonical,[System.StringComparison]::OrdinalIgnoreCase)){throw "Target-lock context does not authorize run: $canonical"}
    if(-not $script:PdcHeldTargetLocks.ContainsKey([string]$LockContext.Path)-or -not [object]::ReferenceEquals($script:PdcHeldTargetLocks[[string]$LockContext.Path],
        $LockContext)){
        throw 'Target-lock context is not currently held'
    }
    $expected=Get-PdcTargetLockPath -RunDir $RunDir
    if(-not ([string]$LockContext.Path).Equals($expected,[System.StringComparison]::OrdinalIgnoreCase)){
        throw 'Target-lock context belongs to a different target'
    }
}

function Repair-PdcJournalTail {
    param([string]$Path)
    if(-not [System.IO.File]::Exists($Path)){return}
    $existing=[System.IO.File]::ReadAllBytes($Path)
    if($existing.Length -gt 0 -and $existing[$existing.Length-1] -ne 10){$lastLf=-1
        for($i=$existing.Length-1;$i -ge 0;$i--){if($existing[$i]-eq 10){$lastLf=$i
                break}}
        $repair=[System.IO.File]::Open($Path,[System.IO.FileMode]::Open,[System.IO.FileAccess]::Write,[System.IO.FileShare]::None)
        try{$repair.SetLength($lastLf+1)
            $repair.Flush($true)}finally{$repair.Dispose()}}
}

function Add-PdcJournalRecord {
    param([string]$RunDir,[string]$Type,[hashtable]$Data)
    $lock=$null
    try{
        if(-not(Test-PdcTargetLockHeld $RunDir)){$lock=Enter-PdcRunLock -RunDir $RunDir}
        if((Get-PdcJournalTypes) -notcontains $Type){throw "Unknown journal event type: $Type"}
        $path=[System.IO.Path]::Combine($RunDir,'journal.jsonl')
        Repair-PdcJournalTail $path
        $records=@(Read-PdcJournal $RunDir)
        $previous=if($records.Count -eq 0){''}else{[string]$records[-1].record_hash}
        $record=[ordered]@{seq=$records.Count+1
            ts=[DateTime]::UtcNow.ToString('o')
            type=$Type
            prev_hash=$previous}
        if($null -ne $Data){foreach($key in @($Data.Keys|Sort-Object)){$record[$key]=$Data[$key]}}
        $record['record_hash']=Get-PdcJournalRecordHash ([pscustomobject]$record)
        $candidate=New-Object System.Collections.ArrayList
        foreach($existing in $records){[void]$candidate.Add($existing)}
        [void]$candidate.Add([pscustomobject]$record)
        Assert-PdcJournalRecords @($candidate)
        $line=($record|ConvertTo-Json -Depth 40 -Compress)+"`n"
        $bytes=(New-Object System.Text.UTF8Encoding($false)).GetBytes($line)
        $stream=[System.IO.File]::Open($path,[System.IO.FileMode]::Append,[System.IO.FileAccess]::Write,[System.IO.FileShare]::Read)
        try{$stream.Write($bytes,0,$bytes.Length)
            $stream.Flush($true)}finally{$stream.Dispose()}
        [pscustomobject]$record
    }finally{if($null -ne $lock){Exit-PdcRunLock $lock}}
}

function Assert-PdcRunActive {
    param([string]$RunDir)
    $records=@(Read-PdcJournal $RunDir)
    if(@($records|Where-Object{$_.type -eq 'RUN_CLOSED'}).Count -gt 0){throw 'Run is closed'}
    if(@($records|Where-Object{
                $_.type -in @('EPOCHS_INVALIDATED','RUN_TERMINATED','RESTORED')
            }).Count -gt 0){
        throw 'Run is restored, invalidated, or terminated'
    }
}

function Get-PdcJournalState {
    param([string]$RunDir)
    $records=@(Read-PdcJournal $RunDir)
    $batches=New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::OrdinalIgnoreCase)
    $labels=New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $stacks=New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach($r in $records){
        if($r.type -eq 'BATCH_PREPARED'){$tx=[string]$r.transaction_id
            $batches[$tx]=[pscustomobject]@{Prepared=$r
                Status='BATCH_PREPARED'}
            $labels[[string]$r.batch_id]=$tx}
        $tx=[string]$r.transaction_id
        if(-not [string]::IsNullOrWhiteSpace($tx)-and $batches.ContainsKey($tx)-and $r.type -in @('BATCH_APPLYING','PATH_MUTATION_INTENT',
            'PATH_MUTATION_PROVEN','PATH_WRITTEN','BACKUP_VALIDATED','BATCH_APPLIED','CLEANUP_DONE','BATCH_COMPENSATING',
            'PATH_RESTORED','BATCH_COMPENSATED','BATCH_RETURNED_TO_APPLIED','BATCH_REVERSING','BATCH_REVERSED','BATCH_HALTED',
            'BATCH_REVERSED_BY_RESTORE')){
            $batches[$tx].Status=[string]$r.type
        }
        if($r.type -eq 'BATCH_APPLIED'){$prepared=$batches[$tx].Prepared
            foreach($item in @($prepared.items)){$key=[string]$item.path
                if(-not $stacks.ContainsKey($key)){$stacks[$key]=New-Object System.Collections.ArrayList}
                [void]$stacks[$key].Add($tx)}}
        elseif($r.type -in @('BATCH_REVERSED','BATCH_COMPENSATED','BATCH_REVERSED_BY_RESTORE') -and -not ($r.type -eq 'BATCH_COMPENSATED' -and
            [bool]$r.kept_applied)){$paths=if($null -ne $r.paths){
                @($r.paths)
            }elseif($batches.ContainsKey($tx)){
                @($batches[$tx].Prepared.items|ForEach-Object{
                        $_.path
                    })
            }else{
                @()
            }
            foreach($key in $paths){
                if($stacks.ContainsKey([string]$key)){
                    for($i=$stacks[[string]$key].Count-1;$i -ge 0;$i--){
                        if($stacks[[string]$key][$i]-eq $tx){
                            $stacks[[string]$key].RemoveAt($i)
                            break}}}}}
    }
    [pscustomobject]@{Records=$records
        Batches=$batches
        BatchLabels=$labels
        Stacks=$stacks}
}

function Read-PdcLockMetadataStream {
    param($Stream)
    $Stream.Position=0
    $bytes=New-Object byte[] $Stream.Length
    if($bytes.Length -gt 0){$read=$Stream.Read($bytes,0,$bytes.Length)
        if($read -ne $bytes.Length){throw 'Target binding metadata read was incomplete'}}
    if($bytes.Length -eq 0){throw 'Target binding metadata is incomplete; refusing takeover'}
    try{
        (New-Object System.Text.UTF8Encoding($false,$true)).GetString($bytes)|ConvertFrom-Json -ErrorAction Stop
    }catch{
        throw 'Target binding metadata is incomplete; refusing takeover'
    }
}

function Write-PdcLockMetadata {
    param($Stream,[string]$RunDir,[string]$TargetRoot,[string]$BindingState='active',[int]$OperationPid=$PID,[string]$RecoveryError='',
        [System.Collections.IDictionary]$Extra)
    $metadata=[ordered]@{version=1
        run_dir=(Get-PdcCanonicalRoot $RunDir)
        target_root=(Get-PdcCanonicalRoot $TargetRoot)
        binding_state=$BindingState
        operation_pid=$OperationPid
        operation_started_utc=if($OperationPid -gt 0){[DateTime]::UtcNow.ToString('o')}else{$null}
        recovery_error=$RecoveryError}
    if($null -ne $Extra){foreach($key in @($Extra.Keys)){$metadata[[string]$key]=$Extra[$key]}}
    $bytes=(New-Object System.Text.UTF8Encoding($false)).GetBytes(($metadata|ConvertTo-Json -Compress))
    $Stream.Position=0
    $Stream.SetLength(0)
    $Stream.Write($bytes,0,$bytes.Length)
    $Stream.Flush($true)
    [pscustomobject]$metadata
}

# F34: a run has ended once it is RESTORED or RUN_CLOSED; its binding is then terminal and transferable.
function Test-PdcBindingRunEnded {
    param([string]$RunDir)
    if(-not [System.IO.File]::Exists([System.IO.Path]::Combine($RunDir,'journal.jsonl'))){return $false}
    try{@(Read-PdcJournal $RunDir|Where-Object{$_.type -in @('RESTORED','RUN_CLOSED')}).Count -gt 0}catch{$false}
}

function Set-PdcLockBindingState {
    param($Lock,[string]$State,[string]$RecoveryError='')
    if($null -eq $Lock){return}
    $Lock.Metadata=Write-PdcLockMetadata -Stream $Lock.Stream -RunDir $Lock.RunDir -TargetRoot $Lock.TargetRoot -BindingState $State -OperationPid $PID -RecoveryError $RecoveryError
}

function Enter-PdcRunLock {
    param([string]$RunDir,[string]$TargetRoot,[hashtable]$TestHooks,[switch]$InitializeBinding,[switch]$NoRecovery,[switch]$RequireQuiescent)
    if([string]::IsNullOrWhiteSpace($TargetRoot)){$TargetRoot=[string](Read-PdcRunState $RunDir).target_root}
    $path=Get-PdcTargetLockPath -RunDir $RunDir -TargetRoot $TargetRoot
    $runCanonical=Get-PdcCanonicalRoot $RunDir
    if($script:PdcHeldTargetLocks.ContainsKey($path)){throw "Target lock is already held by this process for $($script:PdcHeldTargetLocks[$path].RunDir)"}
    $stream=$null
    $taken=$false
    $created=$false
    $previous=$null
    $lock=$null
    try{
        try{$stream=[System.IO.File]::Open($path,[System.IO.FileMode]::CreateNew,[System.IO.FileAccess]::ReadWrite,[System.IO.FileShare]::Read)
            $created=$true}catch [System.IO.IOException]{
            try{$stream=[System.IO.File]::Open($path,[System.IO.FileMode]::Open,[System.IO.FileAccess]::ReadWrite,[System.IO.FileShare]::Read)}catch{
                $raw=$null
                try{$raw=[System.IO.File]::ReadAllText($path)}catch{throw 'Target binding metadata cannot be read; refusing acquisition'}
                try{$busy=$raw|ConvertFrom-Json -ErrorAction Stop}catch{throw 'Target binding metadata is incomplete; refusing acquisition'}
                $busyRun=if($null -ne $busy.PSObject.Properties['run_dir']){[string]$busy.run_dir}else{'unknown'}
                $busyPid=if($null -ne $busy.PSObject.Properties['operation_pid']){
                    [int]$busy.operation_pid
                }elseif($null -ne $busy.PSObject.Properties['pid']){
                    [int]$busy.pid
                }else{
                    0
                }
                if($busyPid -gt 0 -and $null -ne (Get-Process -Id $busyPid -ErrorAction SilentlyContinue)){
                    throw "Target operation lock is held by live PID $busyPid for run $busyRun"
                }
                throw "Target binding acquisition was claimed by another contender for run $busyRun"
            }
            $previous=Read-PdcLockMetadataStream $stream
            foreach($field in @('run_dir','target_root','binding_state')){
                if($null -eq $previous.PSObject.Properties[$field]-or [string]::IsNullOrWhiteSpace([string]$previous.$field)){
                    throw 'Target binding metadata is incomplete; refusing acquisition'
                }
            }
            if(-not (Get-PdcCanonicalTargetIdentity ([string]$previous.target_root)).Equals((Get-PdcCanonicalTargetIdentity $TargetRoot),
                [System.StringComparison]::OrdinalIgnoreCase)){
                throw 'Target binding identity metadata does not match the requested target'
            }
            $owner=Get-PdcCanonicalRoot ([string]$previous.run_dir)
            if(-not $owner.Equals($runCanonical,[System.StringComparison]::OrdinalIgnoreCase)){
                $transferable=[string]$previous.binding_state -in @('terminal','abandoned') -or (Test-PdcBindingRunEnded $owner)
                # F24: an explicit abandonment names its replacement; only that run may take the binding.
                if([string]$previous.binding_state -eq 'abandoned' -and $null -ne $previous.PSObject.Properties['replacement_run_dir'] -and
                    -not [string]::IsNullOrWhiteSpace([string]$previous.replacement_run_dir) -and
                    -not (Get-PdcCanonicalRoot ([string]$previous.replacement_run_dir)).Equals($runCanonical,[System.StringComparison]::OrdinalIgnoreCase)){
                    throw "Target binding was abandoned to named replacement run $([string]$previous.replacement_run_dir)"
                }
                if(-not $InitializeBinding -or -not $transferable){
                    $hint=if(-not [System.IO.Directory]::Exists($owner)){
                        " (its run directory is gone; if its process is dead too, release it with the audited 'abandon-binding' verb)"
                    }else{''}
                    throw "Target already has live run $owner$hint"
                }
            }elseif($InitializeBinding){throw "Target already has live run $owner"}
            $priorPid=if($null -ne $previous.PSObject.Properties['operation_pid']){
                [int]$previous.operation_pid
            }elseif($null -ne $previous.PSObject.Properties['pid']){
                [int]$previous.pid
            }else{
                0
            }
            if($owner.Equals($runCanonical,[System.StringComparison]::OrdinalIgnoreCase)-and ($priorPid -gt 0 -or [string]$previous.binding_state -eq 'recovery_required')){
                # F34: an ended run has nothing to recover and its journal accepts no further record, so re-entry
                # (a crash between the final record and the terminal binding write) takes the lock without a
                # stale-takeover record or recovery; the exit then writes the binding terminal.
                if(Test-PdcBindingRunEnded $runCanonical){$taken=$false}
                elseif($RequireQuiescent){throw "run_not_quiescent: run $runCanonical needs 'recover' before it can close"}
                else{$taken=$true}
            }
        }
        if($created -and -not $InitializeBinding){throw 'Target binding is missing; refusing to reconstruct it outside run initialization'}
        $metadata=Write-PdcLockMetadata -Stream $stream -RunDir $RunDir -TargetRoot $TargetRoot -BindingState 'active' -OperationPid $PID
        $lock=[pscustomobject]@{Stream=$stream
            Path=$path
            RunDir=$runCanonical
            TargetRoot=(Get-PdcCanonicalRoot $TargetRoot)
            StaleTakeover=$taken
            Metadata=$metadata}
        $script:PdcHeldTargetLocks[$path]=$lock
        if($taken){$ownerPid=if($null -ne $previous.PSObject.Properties['operation_pid']){
                [int]$previous.operation_pid
            }elseif($null -ne $previous.PSObject.Properties['pid']){
                [int]$previous.pid
            }else{
                0
            }
            [void](Add-PdcJournalRecord -RunDir $RunDir -Type 'LOCK_STALE_TAKEOVER' -Data @{pid=$PID
                    owner_run_dir=$runCanonical
                    owner_pid=$ownerPid})
            if(-not $NoRecovery -and $null -ne (Get-Command Invoke-PdcRecovery -ErrorAction SilentlyContinue)){
                $recovery=Invoke-PdcRecovery -RunDir $RunDir -LockContext $lock -TestHooks $TestHooks
                $halted=$recovery.Status -eq 'HALTED' -or @($recovery.Actions|Where-Object{$_.Status -eq 'HALTED'}).Count -gt 0
                if($halted){throw 'Stale-lock recovery halted; requested mutation will not proceed'}}}
        $lock
    }catch{$errorText=$_.Exception.Message
        if($null -ne $lock){
            try{
                $lock.Metadata=Write-PdcLockMetadata -Stream $stream -RunDir $runCanonical -TargetRoot $TargetRoot -BindingState 'recovery_required' -OperationPid 0 -RecoveryError $errorText
            }catch{}
        }
        if($script:PdcHeldTargetLocks.ContainsKey($path)){$script:PdcHeldTargetLocks.Remove($path)}
        if($null -ne $stream){$stream.Dispose()}
        throw}
}

function Exit-PdcRunLock {
    param($Lock)
    if($null -eq $Lock){return}
    try{
        $restoreHalted=$false
        try{$records=@(Read-PdcJournal $Lock.RunDir)
            $restoreHalted=@($records|Where-Object{
                    $_.type -eq 'RESTORE_HALTED'
                }).Count -gt 0 -and @($records|Where-Object{
                    $_.type -eq 'RESTORED'
                }).Count -eq 0}catch{}
        $state=if(Test-PdcBindingRunEnded $Lock.RunDir){
            'terminal'
        }elseif($restoreHalted){
            'recovery_required'
        }elseif([string]$Lock.Metadata.binding_state -in @('recovery_required','abandoned')){
            [string]$Lock.Metadata.binding_state
        }else{
            'active'
        }
        $errorText=if($state -eq 'recovery_required'){[string]$Lock.Metadata.recovery_error}else{''}
        $Lock.Metadata=Write-PdcLockMetadata -Stream $Lock.Stream -RunDir $Lock.RunDir -TargetRoot $Lock.TargetRoot -BindingState $state -OperationPid 0 -RecoveryError $errorText
    }finally{if($script:PdcHeldTargetLocks.ContainsKey([string]$Lock.Path)){$script:PdcHeldTargetLocks.Remove([string]$Lock.Path)}
        $Lock.Stream.Dispose()}
}

# F24: the only supported way out of a binding whose owner died and whose RunDir was lost. Fails closed:
# every condition below must hold, the decision is written to a durable audit file before the binding
# changes, and only the named replacement run may acquire the target afterwards.
function Invoke-PdcAbandonBinding {
    param([string]$TargetRoot,[string]$ReplacementRunDir,[string]$Reason)
    if([string]::IsNullOrWhiteSpace($ReplacementRunDir)){throw 'A named replacement run directory is required'}
    if([string]::IsNullOrWhiteSpace($Reason)){throw 'An abandonment reason is required'}
    $target=Get-PdcCanonicalRoot $TargetRoot
    $replacement=Get-PdcCanonicalRoot $ReplacementRunDir
    $path=Get-PdcTargetLockPath -RunDir $replacement -TargetRoot $target
    $refuse={param($why)[pscustomobject]@{Status='REFUSED'
            Reason=$why
            BindingPath=$path}}
    if($script:PdcHeldTargetLocks.ContainsKey($path)){return & $refuse 'binding_held_by_this_process'}
    if(-not [System.IO.File]::Exists($path)){return & $refuse 'no_binding'}
    $stream=$null
    try{
        try{$stream=[System.IO.File]::Open($path,[System.IO.FileMode]::Open,[System.IO.FileAccess]::ReadWrite,[System.IO.FileShare]::None)}catch{
            return & $refuse 'binding_in_use'
        }
        $previous=Read-PdcLockMetadataStream $stream
        foreach($field in @('run_dir','target_root','binding_state')){
            if($null -eq $previous.PSObject.Properties[$field]-or [string]::IsNullOrWhiteSpace([string]$previous.$field)){return & $refuse 'binding_metadata_incomplete'}
        }
        if(-not (Get-PdcCanonicalTargetIdentity ([string]$previous.target_root)).Equals((Get-PdcCanonicalTargetIdentity $target),
            [System.StringComparison]::OrdinalIgnoreCase)){return & $refuse 'binding_target_mismatch'}
        $owner=Get-PdcCanonicalRoot ([string]$previous.run_dir)
        if($owner.Equals($replacement,[System.StringComparison]::OrdinalIgnoreCase)){return & $refuse 'replacement_is_owner'}
        if([string]$previous.binding_state -eq 'terminal'){return & $refuse 'already_transferable'}
        $ownerPid=if($null -ne $previous.PSObject.Properties['operation_pid']){[int]$previous.operation_pid}elseif($null -ne $previous.PSObject.Properties['pid']){
            [int]$previous.pid
        }else{0}
        if($ownerPid -gt 0 -and $null -ne (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)){return & $refuse 'owner_process_alive'}
        # Only positive evidence that the RunDir is gone counts. An unreadable journal can be a transient sharing
        # failure on an idle live run (whose operation_pid is 0 between operations), so it never qualifies; and
        # the parent must exist, or an unreachable volume would look like a deleted RunDir.
        # F24 round 6: on SMB, access-based enumeration hides children the caller cannot read, and Exists
        # answers false for them, so no local observation can prove a network RunDir was deleted. Refuse.
        # Resolved through handles (round 7): a local-looking path under a directory symlink to SMB is network.
        # Test-PdcNetworkLocation resolves the deepest existing ancestor through a handle; any failure refuses.
        $networkOwner=$true
        try{$networkOwner=Test-PdcNetworkLocation $owner}catch{}
        if($networkOwner){return & $refuse 'owner_location_not_authoritative'}
        if([System.IO.Directory]::Exists($owner)){return & $refuse 'owner_run_recoverable'}
        $ownerParent=[System.IO.Path]::GetDirectoryName($owner)
        if([string]::IsNullOrWhiteSpace($ownerParent)-or -not [System.IO.Directory]::Exists($ownerParent)){return & $refuse 'owner_location_unreachable'}
        # Directory.Exists also answers false on access/I-O errors, so absence must be positively confirmed:
        # the parent must list successfully and not contain the RunDir's name (an inaccessible child still lists).
        $leaf=[System.IO.Path]::GetFileName($owner)
        try{$siblings=@([System.IO.Directory]::EnumerateFileSystemEntries($ownerParent)|ForEach-Object{[System.IO.Path]::GetFileName($_)})}catch{
            return & $refuse 'owner_location_unreachable'
        }
        if($siblings -contains $leaf){return & $refuse 'owner_run_recoverable'}
        $now=[DateTime]::UtcNow.ToString('o')
        $audit=$path+'.abandoned-'+[DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')+'-'+[guid]::NewGuid().ToString('N')+'.json'
        Write-PdcDurableJsonFile -Path $audit -Value ([ordered]@{abandoned_utc=$now
                reason=$Reason
                previous_metadata=$previous
                replacement_run_dir=$replacement
                abandoned_by_pid=$PID
                evidence=[ordered]@{owner_pid=$ownerPid
                    owner_pid_alive=$false
                    owner_run_dir_exists=$false
                    owner_parent_exists=$true}})
        [void](Write-PdcLockMetadata -Stream $stream -RunDir $owner -TargetRoot $target -BindingState 'abandoned' -OperationPid 0 -Extra ([ordered]@{
                    replacement_run_dir=$replacement
                    abandoned_reason=$Reason
                    abandoned_utc=$now
                    audit_path=$audit}))
        [pscustomobject]@{Status='ABANDONED'
            PreviousRunDir=$owner
            ReplacementRunDir=$replacement
            AuditPath=$audit}
    }finally{if($null -ne $stream){$stream.Dispose()}}
}
