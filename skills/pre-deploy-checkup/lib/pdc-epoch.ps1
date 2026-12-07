function New-PdcEpoch {
    param([string]$TargetRoot,[string]$RunDir,[string[]]$Exclude,$LockContext)
    $lock=$null
    $building=$null
    try{
        if($null -ne $LockContext){Assert-PdcLockContext $RunDir $LockContext}elseif(-not(Test-PdcTargetLockHeld $RunDir)){$lock=Enter-PdcRunLock $RunDir}
        Assert-PdcRunActive $RunDir
        $Exclude=@(Resolve-PdcRunExclusions -RunDir $RunDir -Exclude $Exclude)
        $state=Sync-PdcEpochState -RunDir $RunDir
        $epoch=[int]$state.current_epoch+1
        $epochRoot=[System.IO.Path]::Combine($RunDir,'epochs')
        $epochDir=[System.IO.Path]::Combine($epochRoot,"epoch-$epoch")
        if([System.IO.Directory]::Exists($epochDir)){if(@(Read-PdcJournal $RunDir|Where-Object{
                        $_.type -eq 'EPOCH_BUILT' -and [int]$_.epoch -eq $epoch
                    }).Count -gt 0){
                throw "Epoch already exists: $epoch"
            }
            [System.IO.Directory]::Delete($epochDir,$true)}
        $building=[System.IO.Path]::Combine($epochRoot,".building-epoch-$epoch-$([guid]::NewGuid().ToString('N'))")
        $filesDir=[System.IO.Path]::Combine($building,'files')
        [void][System.IO.Directory]::CreateDirectory($filesDir)
        $manifest=Get-PdcManifest -TargetRoot $TargetRoot -Exclude $Exclude
        $directories=@(Get-PdcScopeDirectories -TargetRoot $TargetRoot -Exclude $Exclude)
        $topology=[ordered]@{directories=$directories}
        foreach($key in $manifest.Keys){$source=Resolve-PdcTargetPath -TargetRoot $TargetRoot -Path $key
            $dest=[System.IO.Path]::Combine($filesDir,$key.Replace('/',[System.IO.Path]::DirectorySeparatorChar))
            Copy-PdcFileDurable -Source $source -Destination $dest -CreateNew
            if((Get-PdcSha256 $dest)-ne $manifest[$key].sha256){throw "Epoch source changed while copying: $key"}}
        Write-PdcDurableJsonFile -Path ([System.IO.Path]::Combine($building,'manifest.json')) -Value $manifest
        Write-PdcDurableJsonFile -Path ([System.IO.Path]::Combine($building,'topology.json')) -Value $topology
        # A freshly written tree can be transiently held (indexer/AV) and the rename fails with Access denied; retry like Read-PdcJournal.
        for($attempt=0;$attempt -lt 20;$attempt++){try{[System.IO.Directory]::Move($building,$epochDir)
                break}catch{$base=$_.Exception.GetBaseException()
                if($attempt -eq 19 -or -not($base -is [System.UnauthorizedAccessException]-or $base -is [System.IO.IOException])-or
                    -not [System.IO.Directory]::Exists($building)-or [System.IO.Directory]::Exists($epochDir)){throw}
                Start-Sleep -Milliseconds 50}}
        [void](Add-PdcJournalRecord -RunDir $RunDir -Type 'EPOCH_BUILT' -Data @{epoch=$epoch
                file_count=$manifest.Count
                directory_count=$directories.Count
                manifest_sha256=Get-PdcCanonicalJsonSha256 $manifest
                topology_sha256=Get-PdcCanonicalJsonSha256 $topology})
        $state.current_epoch=$epoch
        Save-PdcRunState -RunDir $RunDir -State $state
        [pscustomobject]@{Status='OK'
            Epoch=$epoch
            Manifest=$manifest
            Directories=$directories}
    }catch{if($null -ne $building -and [System.IO.Directory]::Exists($building)){[System.IO.Directory]::Delete($building,$true)}
        throw}finally{if($null -ne $lock){Exit-PdcRunLock $lock}}
}

function Sync-PdcEpochState {
    param([string]$RunDir)
    $state=Read-PdcRunState -RunDir $RunDir
    $lastBuilt=@(Read-PdcJournal $RunDir|Where-Object{$_.type -eq 'EPOCH_BUILT'}|Select-Object -Last 1)
    if($lastBuilt.Count -gt 0 -and [int]$lastBuilt[0].epoch -gt [int]$state.current_epoch){$manifest=[System.IO.Path]::Combine($RunDir,
        'epochs',"epoch-$([int]$lastBuilt[0].epoch)",'manifest.json')
        if(-not [System.IO.File]::Exists($manifest)){throw 'Journaled epoch manifest is missing'}
        $state.current_epoch=[int]$lastBuilt[0].epoch
        Save-PdcRunState -RunDir $RunDir -State $state}
    $state
}

function Get-PdcEpochManifest {
    param([string]$RunDir,[int]$Epoch)
    $path=[System.IO.Path]::Combine($RunDir,'epochs',"epoch-$Epoch",'manifest.json')
    if(-not [System.IO.File]::Exists($path)){throw "Epoch manifest not found: $Epoch"}
    Get-Content -Raw -LiteralPath $path|ConvertFrom-Json
}

function Get-PdcEpochTopology {
    param([string]$RunDir,[int]$Epoch)
    $path=[System.IO.Path]::Combine($RunDir,'epochs',"epoch-$Epoch",'topology.json')
    if(-not [System.IO.File]::Exists($path)){throw "Epoch topology not found: $Epoch"}
    @((Get-Content -Raw -LiteralPath $path|ConvertFrom-Json).directories)
}

function Test-PdcEpochMetadataIntegrity {
    param([string]$RunDir,[int]$Epoch)
    $records=@(Read-PdcJournal $RunDir|Where-Object{$_.type -eq 'EPOCH_BUILT' -and [int]$_.epoch -eq $Epoch})
    if($records.Count -ne 1){return [pscustomobject]@{Valid=$false
            Paths=@("epoch-$Epoch")}}
    $record=$records[0]
    $manifestPath=[System.IO.Path]::Combine($RunDir,'epochs',"epoch-$Epoch",'manifest.json')
    $topologyPath=[System.IO.Path]::Combine($RunDir,'epochs',"epoch-$Epoch",'topology.json')
    $bad=New-Object System.Collections.ArrayList
    if(-not [System.IO.File]::Exists($manifestPath)){
        [void]$bad.Add('manifest.json')
    }else{try{$manifest=Get-Content -Raw -LiteralPath $manifestPath|ConvertFrom-Json -ErrorAction Stop
            if((Get-PdcCanonicalJsonSha256 $manifest)-ne [string]$record.manifest_sha256 -or @($manifest.PSObject.Properties).Count -ne [int]$record.file_count){
                [void]$bad.Add('manifest.json')
            }}catch{
                [void]$bad.Add('manifest.json')
            }}
    if(-not [System.IO.File]::Exists($topologyPath)){
        [void]$bad.Add('topology.json')
    }else{try{$topology=Get-Content -Raw -LiteralPath $topologyPath|ConvertFrom-Json -ErrorAction Stop
            if((Get-PdcCanonicalJsonSha256 $topology)-ne [string]$record.topology_sha256 -or @($topology.directories).Count -ne [int]$record.directory_count){
                [void]$bad.Add('topology.json')
            }}catch{
                [void]$bad.Add('topology.json')
            }}
    [pscustomobject]@{Valid=$bad.Count -eq 0
        Paths=@($bad)}
}

function Set-PdcFreshnessUse {
    param($State,[string]$PassId,[string[]]$Paths)
    if($null -eq $State.freshness_budget){$State|Add-Member NoteProperty freshness_budget ([pscustomobject]@{limit=2
                passes=[pscustomobject]@{}})-Force}
    if($null -eq $State.freshness_budget.passes){$State.freshness_budget|Add-Member NoteProperty passes ([pscustomobject]@{})-Force}
    $prop=$State.freshness_budget.passes.PSObject.Properties[$PassId]
    if($null -eq $prop){$entry=[pscustomobject]@{used=0
            paths=@()}
        $State.freshness_budget.passes|Add-Member NoteProperty $PassId $entry}else{$entry=$prop.Value}
    $entry.used=[int]$entry.used+1
    $entry.paths=@(@($entry.paths)+@($Paths)|Sort-Object -Unique)
    $entry
}

function Test-PdcEpochFreshness {
    param([string]$RunDir,[int]$Epoch,[string]$PassId='default',[switch]$DoNotConsumeBudget,[string[]]$Exclude,$LockContext)
    $lock=$null
    try{
        if($null -ne $LockContext){Assert-PdcLockContext $RunDir $LockContext}else{$lock=Enter-PdcRunLock $RunDir}
        # F34: freshness writes the retry budget to run.json, so an ended run must refuse it too.
        Assert-PdcRunActive $RunDir
        $state=Read-PdcRunState -RunDir $RunDir
        $Exclude=@(Resolve-PdcRunExclusions -RunDir $RunDir -Exclude $Exclude)
        $integrity=Test-PdcEpochMetadataIntegrity $RunDir $Epoch
        if(-not $integrity.Valid){throw "Epoch metadata integrity failed: $($integrity.Paths -join ', ')"}
        $expected=ConvertTo-PdcDictionary (Get-PdcEpochManifest -RunDir $RunDir -Epoch $Epoch)
        $expectedDirs=@(Get-PdcEpochTopology -RunDir $RunDir -Epoch $Epoch)
        $live=Get-PdcManifest -TargetRoot ([string]$state.target_root) -Exclude $Exclude
        $liveDirs=@(Get-PdcScopeDirectories -TargetRoot ([string]$state.target_root) -Exclude $Exclude)
        $drift=New-Object System.Collections.ArrayList
        $added=New-Object System.Collections.ArrayList
        $removed=New-Object System.Collections.ArrayList
        $addedDirs=New-Object System.Collections.ArrayList
        $removedDirs=New-Object System.Collections.ArrayList
        foreach($key in $expected.Keys){
            if(-not $live.Contains($key)){
                [void]$removed.Add($key)
            }elseif($expected[$key].sha256-ne $live[$key].sha256){
                [void]$drift.Add($key)
            }
        }
        foreach($key in $live.Keys){if(-not $expected.ContainsKey($key)){[void]$added.Add($key)}}
        foreach($dir in $expectedDirs){if($liveDirs -notcontains $dir){[void]$removedDirs.Add($dir)}}
        foreach($dir in $liveDirs){if($expectedDirs -notcontains $dir){[void]$addedDirs.Add($dir)}}
        $paths=@(@($drift)+@($added)+@($removed)+@($addedDirs|ForEach-Object{"dir:$_"})+@($removedDirs|ForEach-Object{"dir:$_"})|Sort-Object -Unique)
        $fresh=$paths.Count -eq 0
        $status=if($fresh){'OK'}else{'RETRY'}
        $used=0
        if(-not $fresh -and -not $DoNotConsumeBudget){$entry=Set-PdcFreshnessUse -State $state -PassId $PassId -Paths $paths
            $used=[int]$entry.used
            if($used -gt [int]$state.freshness_budget.limit){$status='PARTIAL'}
            Save-PdcRunState -RunDir $RunDir -State $state}
        [pscustomobject]@{Fresh=$fresh
            Status=$status
            Drifted=@($drift)
            Added=@($added)
            Removed=@($removed)
            AddedDirectories=@($addedDirs)
            RemovedDirectories=@($removedDirs)
            ChurningPaths=$paths
            RetriesUsed=$used}
    }finally{if($null -ne $lock){Exit-PdcRunLock $lock}}
}

function Update-PdcEpochIfChanged {
    param([string]$TargetRoot,[string]$RunDir,[scriptblock]$Stage,[string[]]$Exclude)
    $lock=$null
    $stageError=$null
    $result=$null
    try{
        $lock=Enter-PdcRunLock $RunDir
        Assert-PdcRunActive $RunDir
        $Exclude=@(Resolve-PdcRunExclusions -RunDir $RunDir -Exclude $Exclude)
        $before=Get-PdcManifest -TargetRoot $TargetRoot -Exclude $Exclude
        $beforeDirs=@(Get-PdcScopeDirectories -TargetRoot $TargetRoot -Exclude $Exclude)
        try{if($null -ne $Stage){& $Stage}}catch{$stageError=$_}finally{$after=Get-PdcManifest -TargetRoot $TargetRoot -Exclude $Exclude
            $afterDirs=@(Get-PdcScopeDirectories -TargetRoot $TargetRoot -Exclude $Exclude)
            $state=Read-PdcRunState -RunDir $RunDir
            if((Test-PdcManifestEqual -Left $before -Right $after)-and (Test-PdcDirectorySetEqual -Left $beforeDirs -Right $afterDirs)){
                $result=[pscustomobject]@{Changed=$false
                    Epoch=[int]$state.current_epoch}}else{$built=New-PdcEpoch -TargetRoot $TargetRoot -RunDir $RunDir -Exclude $Exclude -LockContext $lock
                $result=[pscustomobject]@{Changed=$true
                    Epoch=$built.Epoch}}}
        if($null -ne $stageError){throw $stageError}
        $result
    }finally{Exit-PdcRunLock $lock}
}
