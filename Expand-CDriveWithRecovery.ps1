<#
.SYNOPSIS
    Expands the Windows C: drive onto newly added unallocated disk space by safely
    moving the GPT Windows Recovery (WinRE) partition to the end of the disk.
.PARAMETER DryRun
    Simulates the calculations and displays what would happen without modifying partitions.
#>
[CmdletBinding()]
param (
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# 1. Rescan disks to detect new VMware unallocated space
Write-Host "Rescanning storage cache..." -ForegroundColor Cyan
Update-HostStorageCache

# 2. Gather OS disk and partition details
$osPartition = Get-Partition -DriveLetter C
$diskNumber  = $osPartition.DiskNumber
$disk        = Get-Disk -Number $diskNumber

if ($disk.PartitionStyle -ne 'GPT') {
    throw "Disk $diskNumber is $($disk.PartitionStyle). This script only supports GPT disks."
}

$recoveryGptType = '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}'
$recPartition    = Get-Partition -DiskNumber $diskNumber | Where-Object { $_.GptType -eq $recoveryGptType }

# Check current WinRE status
$reInfo       = reagentc /info
$winReEnabled = ($reInfo -match "Windows RE status:\s+Enabled").Count -gt 0

# Calculate sizes
$recSize = 1024MB # Minimum 1GB for new Recovery partition
if ($recPartition -and $recPartition.Size -gt $recSize) {
    $recSize = $recPartition.Size
}

# Calculate total reclaimable space (Current C: + Old Recovery + Unallocated Space)
$oldRecSize   = if ($recPartition) { $recPartition.Size } else { 0 }
$totalAvailableForOsAndRec = $osPartition.Size + $oldRecSize + $disk.LargestFreeExtent
$targetOsSize = $totalAvailableForOsAndRec - $recSize

# Align target size to 1MB boundary for clean partition geometry
$targetOsSize = [math]::Floor($targetOsSize / 1MB) * 1MB

# Exit early if there is no meaningful unallocated space to claim (< 10MB)
if (($targetOsSize - $osPartition.Size) -lt 10MB) {
    Write-Host "NO_CHANGE: C: drive is already at maximum available size ($([math]::Round($osPartition.Size / 1GB, 2)) GB)." -ForegroundColor Green
    exit 0
}

Write-Host "--- Planned Changes ---" -ForegroundColor Yellow
Write-Host "Disk Number      : $diskNumber"
Write-Host "WinRE Enabled    : $winReEnabled"
Write-Host "Current C: Size  : $([math]::Round($osPartition.Size / 1GB, 2)) GB"
Write-Host "Target C: Size   : $([math]::Round($targetOsSize / 1GB, 2)) GB"
Write-Host "Recovery Size    : $([math]::Round($recSize / 1MB, 0)) MB"

if ($DryRun) {
    Write-Host "DRY RUN COMPLETE: No changes were made." -ForegroundColor Cyan
    exit 0
}

# 3. Disable WinRE (backs up winre.wim to C:\Windows\System32\Recovery)
if ($winReEnabled) {
    Write-Host "Disabling WinRE..." -ForegroundColor Cyan
    $disableOut = reagentc /disable
    if ($LASTEXITCODE -ne 0) { throw "Failed to disable WinRE: $disableOut" }
}

# 4. Remove existing Recovery partition
if ($recPartition) {
    Write-Host "Removing old Recovery partition (Partition $($recPartition.PartitionNumber))..." -ForegroundColor Cyan
    Remove-Partition -DiskNumber $diskNumber -PartitionNumber $recPartition.PartitionNumber -Confirm:$false
}

# 5. Extend C: drive, leaving space at the end for Recovery
Write-Host "Extending C: drive..." -ForegroundColor Cyan
$supportedMax = (Get-PartitionSupportedSize -DriveLetter C).SizeMax
$finalOsSize  = $supportedMax - $recSize
Resize-Partition -DriveLetter C -Size $finalOsSize

# 6. Recreate Recovery partition in the remaining unallocated space
Write-Host "Creating new Recovery partition..." -ForegroundColor Cyan
$newRec = New-Partition -DiskNumber $diskNumber -UseMaximumSize -GptType $recoveryGptType
Format-Volume -Partition $newRec -FileSystem NTFS -NewFileSystemLabel "Recovery" -Confirm:$false | Out-Null

# Apply GPT attributes (Required + No Drive Letter) via diskpart
$dpScript = @"
select disk $diskNumber
select partition $($newRec.PartitionNumber)
gpt attributes=0x8000000000000001
exit
"@
$dpScript | diskpart | Out-Null

# 7. Re-enable WinRE
Write-Host "Re-enabling WinRE..." -ForegroundColor Cyan
$enableOut = reagentc /enable
if ($LASTEXITCODE -ne 0) { throw "Failed to re-enable WinRE: $enableOut" }

# 8. Final verification
Write-Host "`nSUCCESS: C: extended to $([math]::Round($finalOsSize / 1GB, 2)) GB." -ForegroundColor Green
reagentc /info
