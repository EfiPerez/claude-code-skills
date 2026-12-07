function Get-PdcDefaultExclusions {
    # These exclusions are cost hygiene, not a data boundary.
    @('.git','node_modules','dist','build','.venv','venv','__pycache__','.pytest_cache','.next','coverage')
}

function Get-PdcSha256 {
    param([Parameter(Mandatory=$true)][string]$Path)
    $stream = [System.IO.File]::Open($Path,[System.IO.FileMode]::Open,[System.IO.FileAccess]::Read,[System.IO.FileShare]::Read)
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { ([System.BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-','').ToUpperInvariant() }
        finally { $sha.Dispose() }
    } finally { $stream.Dispose() }
}

function Get-PdcByteSha256 {
    param([byte[]]$Bytes)
    $sha=[System.Security.Cryptography.SHA256]::Create()
    try{([System.BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-','').ToUpperInvariant()}finally{$sha.Dispose()}
}

function Get-PdcStringSha256 {
    param([Parameter(Mandatory=$true)][string]$Text)
    Get-PdcByteSha256 -Bytes ((New-Object System.Text.UTF8Encoding($false)).GetBytes($Text))
}

function Get-PdcCanonicalRoot {
    param([Parameter(Mandatory=$true)][string]$Path)
    ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\','/')
}

function Get-PdcResolvedPathIdentity {
    param([Parameter(Mandatory=$true)][string]$Path)
    $full=[System.IO.Path]::GetFullPath($Path).TrimEnd('\','/')
    $suffix=New-Object System.Collections.ArrayList
    $cursor=$full
    while(-not [System.IO.Directory]::Exists($cursor)-and -not [System.IO.File]::Exists($cursor)){$leaf=[System.IO.Path]::GetFileName($cursor)
        if([string]::IsNullOrWhiteSpace($leaf)){throw "No existing ancestor for path: $Path"}
        [void]$suffix.Insert(0,$leaf)
        $parent=[System.IO.Path]::GetDirectoryName($cursor)
        if([string]::IsNullOrWhiteSpace($parent)-or $parent -eq $cursor){throw "No existing ancestor for path: $Path"}
        $cursor=$parent}
    $flags=if([System.IO.Directory]::Exists($cursor)){0x02000000}else{0}
    $handle=[PdcNativeMethods]::CreateFile($cursor,0,7,[IntPtr]::Zero,3,$flags,[IntPtr]::Zero)
    if($handle.IsInvalid){throw (New-Object System.ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))}
    try{$resolved=Get-PdcCanonicalRoot (Get-PdcFinalHandlePath $handle)}finally{$handle.Dispose()}
    foreach($part in @($suffix)){$resolved=[System.IO.Path]::Combine($resolved,[string]$part)}
    [System.IO.Path]::GetFullPath($resolved).TrimEnd('\','/')
}

function Test-PdcPathOverlap {
    param([string]$Left,[string]$Right)
    $a=Get-PdcResolvedPathIdentity $Left
    $b=Get-PdcResolvedPathIdentity $Right
    $a.Equals($b,[System.StringComparison]::OrdinalIgnoreCase) -or
        $a.StartsWith($b+[System.IO.Path]::DirectorySeparatorChar,[System.StringComparison]::OrdinalIgnoreCase) -or
        $b.StartsWith($a+[System.IO.Path]::DirectorySeparatorChar,[System.StringComparison]::OrdinalIgnoreCase)
}

function Assert-PdcWindowsComponent {
    param([string]$Component,[string]$OriginalPath)
    if($Component.Contains(':') -or $Component.TrimEnd(' ','.') -ne $Component){throw "Invalid Windows path component: $OriginalPath"}
    $base=($Component -split '\.',2)[0].ToUpperInvariant()
    $superscripts=@($([char]0x00B9),$([char]0x00B2),$([char]0x00B3))
    $deviceAlias=$false
    foreach($digit in $superscripts){if($base.Equals(('COM'+$digit),[System.StringComparison]::OrdinalIgnoreCase)-or $base.Equals(('LPT'+$digit),
        [System.StringComparison]::OrdinalIgnoreCase)){$deviceAlias=$true
            break}}
    if(@('CON','PRN','AUX','NUL') -contains $base -or $base -match '^(COM|LPT)[1-9]$' -or $deviceAlias){throw "Reserved Windows path component: $OriginalPath"}
}

function ConvertTo-PdcPathKey {
    param([Parameter(Mandatory=$true)][string]$TargetRoot,[Parameter(Mandatory=$true)][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or [System.IO.Path]::IsPathRooted($Path) -or $Path -match '^[A-Za-z]:') { throw "Invalid relative path: $Path" }
    $parts = @($Path -split '[\\/]')
    if ($parts.Count -eq 0 -or @($parts | Where-Object { $_ -eq '' -or $_ -eq '.' -or $_ -eq '..' }).Count -gt 0) { throw "Invalid relative path: $Path" }
    foreach($part in $parts){Assert-PdcWindowsComponent -Component $part -OriginalPath $Path}
    $key = $parts -join '/'
    $root = [System.IO.Path]::GetFullPath($TargetRoot).TrimEnd('\','/')
    $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($root,($parts -join [System.IO.Path]::DirectorySeparatorChar)))
    if (-not ($full.StartsWith($root + [System.IO.Path]::DirectorySeparatorChar,[System.StringComparison]::OrdinalIgnoreCase))) {
        throw "Path escapes target root: $Path"
    }
    $key
}

function Resolve-PdcTargetPath {
    param([string]$TargetRoot,[string]$Path)
    $key = ConvertTo-PdcPathKey -TargetRoot $TargetRoot -Path $Path
    [System.IO.Path]::Combine([System.IO.Path]::GetFullPath($TargetRoot),($key.Replace('/',[System.IO.Path]::DirectorySeparatorChar)))
}

function Assert-PdcNoReparsePath {
    param([string]$TargetRoot,[string]$Path)
    $root = [System.IO.Path]::GetFullPath($TargetRoot).TrimEnd('\','/')
    $candidate = [System.IO.Path]::GetFullPath($Path)
    while ($candidate.Length -ge $root.Length) {
        if (Test-Path -LiteralPath $candidate) {
            $item = Get-Item -LiteralPath $candidate -Force
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Reparse point is not allowed: $candidate" }
        }
        if ($candidate.Equals($root,[System.StringComparison]::OrdinalIgnoreCase)) { break }
        $parent = [System.IO.Path]::GetDirectoryName($candidate)
        if ([string]::IsNullOrEmpty($parent) -or $parent -eq $candidate) { break }
        $candidate = $parent
    }
}

$script:PdcActivePathGuards=New-Object System.Collections.ArrayList
if($null -eq ('PdcNativeMethods' -as [type])){
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
public static class PdcNativeMethods {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern uint GetFinalPathNameByHandle(SafeFileHandle handle, StringBuilder path, uint size, uint flags);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool SetFileInformationByHandle(SafeFileHandle handle, int fileInformationClass, IntPtr fileInformation, uint bufferSize);
}
'@
}

# Separate type on purpose: the guard above skips Add-Type when PdcNativeMethods is already loaded, so
# members added to it would silently be missing in a session that loaded an older definition.
if($null -eq ('PdcFileIdentityNative' -as [type])){
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
[StructLayout(LayoutKind.Sequential)]
public struct PdcByHandleFileInformation {
    public uint FileAttributes;
    public uint CreationTimeLow; public uint CreationTimeHigh;
    public uint LastAccessTimeLow; public uint LastAccessTimeHigh;
    public uint LastWriteTimeLow; public uint LastWriteTimeHigh;
    public uint VolumeSerialNumber;
    public uint FileSizeHigh; public uint FileSizeLow;
    public uint NumberOfLinks;
    public uint FileIndexHigh; public uint FileIndexLow;
}
public static class PdcFileIdentityNative {
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool GetFileInformationByHandle(SafeFileHandle handle, out PdcByHandleFileInformation info);
}
'@
}

# Volume serial + file index: survives a same-volume rename, differs for any other file (F6 round 4).
# Note a hard link shares it, so identity names a file object, never which operation created a path.
function Get-PdcHandleIdentity {
    param($Handle)
    $info=New-Object PdcByHandleFileInformation
    if(-not [PdcFileIdentityNative]::GetFileInformationByHandle($Handle,[ref]$info)){
        throw (New-Object System.ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))
    }
    '{0:X8}-{1:X8}{2:X8}' -f $info.VolumeSerialNumber,$info.FileIndexHigh,$info.FileIndexLow
}

function Get-PdcFileIdentity {
    param([string]$Path)
    $share=[System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $stream=[System.IO.File]::Open($Path,[System.IO.FileMode]::Open,[System.IO.FileAccess]::Read,$share)
    try{Get-PdcHandleIdentity $stream.SafeFileHandle}finally{$stream.Dispose()}
}

# 'present' | 'absent' | 'unknown'. File.Exists answers false on access and I/O errors as well as absence
# (measured: a stage denied to the caller, in a directory it cannot list, reads Exists=False), so absence
# is only ever concluded from ERROR_FILE_NOT_FOUND / ERROR_PATH_NOT_FOUND (F31 round 8).
function Get-PdcPathPresence {
    param([string]$Path)
    # no access, share all, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT
    $handle=[PdcNativeMethods]::CreateFile($Path,0,7,[IntPtr]::Zero,3,0x02200000,[IntPtr]::Zero)
    if(-not $handle.IsInvalid){$handle.Dispose()
        return 'present'}
    $err=[Runtime.InteropServices.Marshal]::GetLastWin32Error()
    if($err -eq 2 -or $err -eq 3){return 'absent'}
    'unknown'
}

# Deletes the name at $Path only if, through the very handle used to delete it, it is the file $Identity.
# A path-based check-then-Delete can remove a file swapped in between; this cannot (F29 round 7).
function Remove-PdcOwnedFile {
    param([string]$Path,[string]$Identity)
    if([string]::IsNullOrWhiteSpace($Identity)){return $false}
    $presence=Get-PdcPathPresence $Path
    if($presence -eq 'absent'){return $false}
    if($presence -eq 'unknown'){throw "Stage state cannot be established: $Path"}
    # DELETE | FILE_READ_ATTRIBUTES, share read/write/delete, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT
    $handle=[PdcNativeMethods]::CreateFile($Path,0x00010080,7,[IntPtr]::Zero,3,0x00200000,[IntPtr]::Zero)
    if($handle.IsInvalid){throw (New-Object System.ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))}
    $buffer=[IntPtr]::Zero
    try{
        if((Get-PdcHandleIdentity $handle)-ne $Identity){return $false}
        $buffer=[Runtime.InteropServices.Marshal]::AllocHGlobal(4)
        [Runtime.InteropServices.Marshal]::WriteInt32($buffer,1)
        if(-not [PdcNativeMethods]::SetFileInformationByHandle($handle,4,$buffer,4)){
            throw (New-Object System.ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))
        }
        $true
    }finally{if($buffer -ne [IntPtr]::Zero){[Runtime.InteropServices.Marshal]::FreeHGlobal($buffer)}
        $handle.Dispose()}
}

# True when the path's final location (resolved through handles, so intermediate directory symlinks and
# junctions are followed) is a UNC path or a network drive - where absence cannot be proven locally (F24).
function Test-PdcNetworkLocation {
    param([string]$Path)
    $resolved=Get-PdcResolvedPathIdentity $Path
    $root=[System.IO.Path]::GetPathRoot($resolved)
    if($root.StartsWith('\\')){return $true}
    (New-Object System.IO.DriveInfo $root).DriveType -eq [System.IO.DriveType]::Network
}

function ConvertFrom-PdcFinalPath {
    param([string]$Path)
    if($Path.StartsWith('\\?\UNC\',[System.StringComparison]::OrdinalIgnoreCase)){return '\\'+$Path.Substring(8)}
    if($Path.StartsWith('\\?\',[System.StringComparison]::OrdinalIgnoreCase)){return $Path.Substring(4)}
    $Path
}

function Get-PdcFinalHandlePath {
    param($Handle)
    $buffer=New-Object System.Text.StringBuilder 32768
    $length=[PdcNativeMethods]::GetFinalPathNameByHandle($Handle,$buffer,[uint32]$buffer.Capacity,0)
    if($length -eq 0 -or $length -ge $buffer.Capacity){
        throw (New-Object System.ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))
    }
    ConvertFrom-PdcFinalPath $buffer.ToString()
}

function Enter-PdcPathGuard {
    param([Parameter(Mandatory=$true)][string]$TargetRoot,[Parameter(Mandatory=$true)][string]$TargetPath)
    $root=Get-PdcCanonicalRoot $TargetRoot
    $target=[System.IO.Path]::GetFullPath($TargetPath)
    if(-not $target.StartsWith($root+[System.IO.Path]::DirectorySeparatorChar,[System.StringComparison]::OrdinalIgnoreCase)){
        throw "Guarded path escapes target root: $TargetPath"
    }
    $dirs=New-Object System.Collections.ArrayList
    $cursor=[System.IO.Path]::GetDirectoryName($target)
    while($cursor.Length -ge $root.Length){[void]$dirs.Add($cursor)
        if($cursor.Equals($root,[System.StringComparison]::OrdinalIgnoreCase)){break}
        $next=[System.IO.Path]::GetDirectoryName($cursor)
        if([string]::IsNullOrEmpty($next)-or $next -eq $cursor){break}
        $cursor=$next}
    $handles=New-Object System.Collections.ArrayList
    try{
        foreach($dir in @($dirs|Sort-Object Length)){
            if(-not [System.IO.Directory]::Exists($dir)){[void][System.IO.Directory]::CreateDirectory($dir)}
            Assert-PdcNoReparsePath -TargetRoot $root -Path $dir
            # F37: the share mode (no FILE_SHARE_DELETE) is what stops a rename or swap of this directory, and
            # Windows enforces it only for a handle holding data or DELETE access. DELETE fails with a sharing
            # violation whenever any process has the directory as its working directory. FILE_TRAVERSE (the
            # directory form of FILE_EXECUTE, so data access) keeps the share mode binding and coexists with a
            # working-directory handle. Attribute-only access would open but block nothing, and
            # FILE_LIST_DIRECTORY is refused by a read-data deny ACE that case 79 relies on.
            $handle=[PdcNativeMethods]::CreateFile($dir,0x000000A0,3,[IntPtr]::Zero,3,0x02000000,[IntPtr]::Zero)
            if($handle.IsInvalid){throw (New-Object System.ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))}
            $final=(Get-PdcCanonicalRoot (Get-PdcFinalHandlePath $handle))
            if(-not $final.Equals((Get-PdcCanonicalRoot $dir),[System.StringComparison]::OrdinalIgnoreCase)){$handle.Dispose()
                throw "Directory identity changed while guarding path: $dir"}
            [void]$handles.Add($handle)
        }
        $guard=[pscustomobject]@{Handles=$handles
            TargetRoot=$root
            TargetPath=$target}
        [void]$script:PdcActivePathGuards.Add($guard)
        $guard
    }catch{foreach($handle in @($handles)){$handle.Dispose()}
        throw}
}

function Exit-PdcPathGuard {
    param($Guard)
    if($null -ne $Guard){[void]$script:PdcActivePathGuards.Remove($Guard)
        foreach($handle in @($Guard.Handles)){$handle.Dispose()}}
}

function Test-PdcPathGuardHeld {
    param([string]$TargetRoot,[string]$TargetPath)
    if([string]::IsNullOrWhiteSpace($TargetRoot)-or [string]::IsNullOrWhiteSpace($TargetPath)){return $false}
    $root=Get-PdcCanonicalRoot $TargetRoot
    $target=[System.IO.Path]::GetFullPath($TargetPath)
    foreach($guard in @($script:PdcActivePathGuards)){
        if($guard.TargetRoot.Equals($root,[System.StringComparison]::OrdinalIgnoreCase)-and $guard.TargetPath.Equals($target,
            [System.StringComparison]::OrdinalIgnoreCase)){
            return $true
        }
    }
    $false
}

function Remove-PdcGuardedDirectory {
    param([string]$TargetRoot,[string]$Path,[hashtable]$TestHooks)
    $root=Get-PdcCanonicalRoot $TargetRoot
    $full=[System.IO.Path]::GetFullPath($Path)
    Assert-PdcNoReparsePath $root $full
    $handle=[PdcNativeMethods]::CreateFile($full,0x00010000,3,[IntPtr]::Zero,3,0x02000000,[IntPtr]::Zero)
    if($handle.IsInvalid){throw (New-Object System.ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))}
    $buffer=[IntPtr]::Zero
    try{
        $final=Get-PdcCanonicalRoot (Get-PdcFinalHandlePath $handle)
        if(-not $final.Equals((Get-PdcCanonicalRoot $full),[System.StringComparison]::OrdinalIgnoreCase)){
            throw "Directory identity changed before delete: $full"
        }
        Invoke-PdcTestHook $TestHooks 'BeforeRestoreDirectoryDelete' ([pscustomobject]@{Path=$full
                Handle=$handle})
        $buffer=[Runtime.InteropServices.Marshal]::AllocHGlobal(4)
        [Runtime.InteropServices.Marshal]::WriteInt32($buffer,1)
        if(-not [PdcNativeMethods]::SetFileInformationByHandle($handle,4,$buffer,4)){
            throw (New-Object System.ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))
        }
    }finally{if($buffer -ne [IntPtr]::Zero){[Runtime.InteropServices.Marshal]::FreeHGlobal($buffer)}
        $handle.Dispose()}
}

function New-PdcGuardedDirectory {
    param([string]$TargetRoot,[string]$Path,[hashtable]$TestHooks)
    $guard=$null
    try{$guard=Enter-PdcPathGuard -TargetRoot $TargetRoot -TargetPath $Path
        Invoke-PdcTestHook $TestHooks 'BeforeRestoreDirectoryCreate' ([pscustomobject]@{Path=$Path})
        if(-not [System.IO.Directory]::Exists($Path)){[void][System.IO.Directory]::CreateDirectory($Path)}
        Assert-PdcNoReparsePath $TargetRoot $Path
        $handle=[PdcNativeMethods]::CreateFile($Path,0,3,[IntPtr]::Zero,3,0x02000000,[IntPtr]::Zero)
        if($handle.IsInvalid){throw (New-Object System.ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error()))}
        try{$final=Get-PdcCanonicalRoot (Get-PdcFinalHandlePath $handle)
            if(-not $final.Equals((Get-PdcCanonicalRoot $Path),[System.StringComparison]::OrdinalIgnoreCase)){
                throw "Directory identity changed after create: $Path"
            }}finally{
                $handle.Dispose()
            }}finally{
                Exit-PdcPathGuard $guard
            }
}

# F38: files Claude Code itself writes into a project while a session runs (arming /loop creates
# .claude/scheduled_tasks.lock). They are harness state, not project content: counting them made every
# freshness check report drift. Matched by exact file name; add a name here only once one is observed.
$script:PdcHarnessStateFiles=@('scheduled_tasks.lock')

function Test-PdcExcludedName {
    param([string]$Name,[string[]]$Exclude,[switch]$File)
    if ($File) { return ($Name -like '.pdc-*.new' -or $Name -like '.pdc-*.bak' -or $script:PdcHarnessStateFiles -contains $Name) }
    if ($Name -like '.pdc-backups-*') { return $true }
    foreach ($entry in @($Exclude)) { if ($Name.Equals($entry,[System.StringComparison]::OrdinalIgnoreCase)) { return $true } }
    $false
}

function Get-PdcScopeFiles {
    param([Parameter(Mandatory=$true)][string]$TargetRoot,[string[]]$Exclude)
    if ($null -eq $Exclude) { $Exclude = @(Get-PdcDefaultExclusions) }
    $root = [System.IO.Path]::GetFullPath($TargetRoot)
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($root)
    $result = New-Object System.Collections.ArrayList
    while ($queue.Count -gt 0) {
        $dir = $queue.Dequeue()
        foreach ($entry in @(Get-ChildItem -LiteralPath $dir -Force)) {
            if (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Reparse point is not allowed in scope: $($entry.FullName)" }
            if ($entry.PSIsContainer) {
                if (-not (Test-PdcExcludedName -Name $entry.Name -Exclude $Exclude)) { $queue.Enqueue($entry.FullName) }
            } elseif (-not (Test-PdcExcludedName -Name $entry.Name -Exclude $Exclude -File)) {
                [void]$result.Add($entry.FullName)
            }
        }
    }
    @($result | Sort-Object)
}

function Get-PdcScopeDirectories {
    param([Parameter(Mandatory=$true)][string]$TargetRoot,[string[]]$Exclude)
    if($null -eq $Exclude){$Exclude=@(Get-PdcDefaultExclusions)}
    $root=Get-PdcCanonicalRoot $TargetRoot
    $queue=New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($root)
    $result=New-Object System.Collections.ArrayList
    while($queue.Count -gt 0){$dir=$queue.Dequeue()
        foreach($entry in @(Get-ChildItem -LiteralPath $dir -Force -Directory)){
        if(($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint)-ne 0){throw "Reparse point is not allowed in scope: $($entry.FullName)"}
        if(-not(Test-PdcExcludedName -Name $entry.Name -Exclude $Exclude)){$relative=$entry.FullName.Substring($root.Length).TrimStart('\','/')
            [void]$result.Add((ConvertTo-PdcPathKey $root $relative))
            $queue.Enqueue($entry.FullName)}
    }}
    @($result|Sort-Object @{Expression={($_ -split '/').Count}},@{Expression={$_}})
}

function Get-PdcManifest {
    param([string]$TargetRoot,[string[]]$Exclude)
    $manifest = [ordered]@{}
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($file in @(Get-PdcScopeFiles -TargetRoot $TargetRoot -Exclude $Exclude)) {
        $relative = $file.Substring([System.IO.Path]::GetFullPath($TargetRoot).TrimEnd('\','/').Length).TrimStart('\','/')
        $key = ConvertTo-PdcPathKey -TargetRoot $TargetRoot -Path $relative
        if (-not $seen.Add($key)) { throw "Case-insensitive path collision: $key" }
        $info = Get-Item -LiteralPath $file
        $manifest[$key] = [ordered]@{ sha256=(Get-PdcSha256 -Path $file)
            size=[int64]$info.Length }
    }
    $manifest
}

function ConvertTo-PdcDictionary {
    param($Object)
    $dict = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::OrdinalIgnoreCase)
    if ($null -ne $Object) { foreach ($p in $Object.PSObject.Properties) { $dict[$p.Name] = $p.Value } }
    $dict
}

function Test-PdcManifestEqual {
    param($Left,$Right)
    $a = if ($Left -is [System.Collections.IDictionary]) { $Left } else { ConvertTo-PdcDictionary $Left }
    $b = if ($Right -is [System.Collections.IDictionary]) { $Right } else { ConvertTo-PdcDictionary $Right }
    if ($a.Count -ne $b.Count) { return $false }
    foreach ($k in $a.Keys) {
        if (-not $b.Contains($k)) { return $false }
        if ($a[$k].sha256 -ne $b[$k].sha256 -or [int64]$a[$k].size -ne [int64]$b[$k].size) { return $false }
    }
    $true
}

function Test-PdcDirectorySetEqual {
    param([string[]]$Left,[string[]]$Right)
    $a=New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $b=New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach($value in @($Left)){[void]$a.Add([string]$value)}
    foreach($value in @($Right)){[void]$b.Add([string]$value)}
    $a.SetEquals($b)
}

function ConvertTo-PdcCanonicalJson {
    param($Value)
    if($null -eq $Value){return 'null'}
    if($Value -is [string] -or $Value -is [char]){return ([string]$Value|ConvertTo-Json -Compress)}
    if($Value -is [bool]){if($Value){return 'true'}else{return 'false'}}
    if($Value -is [System.Collections.IDictionary]){$parts=New-Object System.Collections.ArrayList
        foreach($key in @($Value.Keys|ForEach-Object{[string]$_}|Sort-Object)){$name=$key|ConvertTo-Json -Compress
            [void]$parts.Add($name+':'+(ConvertTo-PdcCanonicalJson $Value[$key]))}
        return '{'+(@($parts)-join ',')+'}'}
    if($Value -is [System.Collections.IEnumerable]){$parts=New-Object System.Collections.ArrayList
        foreach($item in $Value){[void]$parts.Add((ConvertTo-PdcCanonicalJson $item))}
        return '['+(@($parts)-join ',')+']'}
    if($Value -is [ValueType]){return [Convert]::ToString($Value,[Globalization.CultureInfo]::InvariantCulture)}
    $parts=New-Object System.Collections.ArrayList
    foreach($property in @($Value.PSObject.Properties|Sort-Object Name)){$name=$property.Name|ConvertTo-Json -Compress
        [void]$parts.Add($name+':'+(ConvertTo-PdcCanonicalJson $property.Value))}
    '{'+(@($parts)-join ',')+'}'
}

function Get-PdcCanonicalJsonSha256 {
    param($Value)
    Get-PdcStringSha256 (ConvertTo-PdcCanonicalJson $Value)
}

function Write-PdcBytesCreateNew {
    param([string]$Path,[byte[]]$Bytes)
    $parent = [System.IO.Path]::GetDirectoryName($Path)
    if (-not (Test-Path -LiteralPath $parent)) { [void][System.IO.Directory]::CreateDirectory($parent) }
    $stream = [System.IO.File]::Open($Path,[System.IO.FileMode]::CreateNew,[System.IO.FileAccess]::Write,[System.IO.FileShare]::None)
    try { $stream.Write($Bytes,0,$Bytes.Length)
        $stream.Flush($true) } finally { $stream.Dispose() }
}

function Copy-PdcFileDurable {
    param([string]$Source,[string]$Destination,[switch]$CreateNew)
    $bytes = [System.IO.File]::ReadAllBytes($Source)
    if ($CreateNew) { Write-PdcBytesCreateNew -Path $Destination -Bytes $bytes
        return }
    $parent = [System.IO.Path]::GetDirectoryName($Destination)
    if (-not (Test-Path -LiteralPath $parent)) { [void][System.IO.Directory]::CreateDirectory($parent) }
    $stream = [System.IO.File]::Open($Destination,[System.IO.FileMode]::Create,[System.IO.FileAccess]::Write,[System.IO.FileShare]::None)
    try { $stream.Write($bytes,0,$bytes.Length)
        $stream.Flush($true) } finally { $stream.Dispose() }
}

function Write-PdcDurableJsonFile {
    param([string]$Path,$Value)
    $json = $Value | ConvertTo-Json -Depth 30 -Compress
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($json)
    $id = [guid]::NewGuid().ToString('N')
    $tmp = [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($Path),".pdc-$id.new")
    $backup = [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($Path),".pdc-$id.bak")
    Write-PdcBytesCreateNew -Path $tmp -Bytes $bytes
    if ([System.IO.File]::Exists($Path)) {
        [System.IO.File]::Replace($tmp,$Path,$backup,$true)
        if ([System.IO.File]::Exists($backup)) { [System.IO.File]::Delete($backup) }
    } else { [System.IO.File]::Move($tmp,$Path) }
}

function Read-PdcRunState { param([string]$RunDir) Get-Content -Raw -LiteralPath ([System.IO.Path]::Combine($RunDir,'run.json')) | ConvertFrom-Json }

function ConvertTo-PdcExclusionPolicy {
    # F16: one canonical policy per run. Callers never get to default per-operation.
    param([string[]]$Exclude)
    if($null -eq $Exclude){$Exclude=@(Get-PdcDefaultExclusions)}
    @(@($Exclude)|Where-Object{-not [string]::IsNullOrWhiteSpace($_)}|ForEach-Object{([string]$_).Trim()}|Sort-Object -Unique)
}

function Get-PdcRunExclusionPolicy {
    param([string]$RunDir)
    $state=Read-PdcRunState $RunDir
    $prop=$state.PSObject.Properties['exclusion_policy']
    if($null -eq $prop -or $null -eq $prop.Value){
        throw 'Run state carries no exclusion policy; refusing to fall back to defaults'
    }
    @(@($prop.Value)|ForEach-Object{[string]$_})
}

function Resolve-PdcRunExclusions {
    # F16: the run's persisted policy is authoritative. An override is accepted only when
    # it is the same set, so a caller cannot silently widen or narrow scope mid-run.
    param([string]$RunDir,[string[]]$Exclude)
    $policy=@(Get-PdcRunExclusionPolicy $RunDir)
    if($null -eq $Exclude){return $policy}
    $given=@(ConvertTo-PdcExclusionPolicy $Exclude)
    $known=@(ConvertTo-PdcExclusionPolicy $policy)
    if(($given -join '|')-ne ($known -join '|')){
        throw "Exclusion override does not match the run exclusion policy: [$($given -join ', ')] vs [$($known -join ', ')]"
    }
    $policy
}
function Save-PdcRunState { param([string]$RunDir,$State) Write-PdcDurableJsonFile -Path ([System.IO.Path]::Combine($RunDir,'run.json')) -Value $State }

function Get-PdcBackupRoot {
    param([string]$TargetRoot,[string]$RunDir)
    $target = [System.IO.Path]::GetFullPath($TargetRoot)
    $run = [System.IO.Path]::GetFullPath($RunDir)
    $same = ([System.IO.Path]::GetPathRoot($target)).Equals([System.IO.Path]::GetPathRoot($run),[System.StringComparison]::OrdinalIgnoreCase)
    $leaf = Split-Path -Leaf $run
    $runId = if ($leaf -like 'pre-deploy-*') { $leaf.Substring(11) } else { $leaf }
    if ($same) { [pscustomobject]@{ Path=[System.IO.Path]::Combine($run,'backups')
            InProject=$false
            RunId=$runId } }
    else { [pscustomobject]@{ Path=[System.IO.Path]::Combine($target,".pdc-backups-$runId")
            InProject=$true
            RunId=$runId } }
}

function Invoke-PdcTestHook {
    param([hashtable]$TestHooks,[string]$Name,$Context)
    if ($null -ne $TestHooks -and $TestHooks.ContainsKey($Name)) { & $TestHooks[$Name] $Context }
}
