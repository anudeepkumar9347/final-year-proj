[CmdletBinding()]
param(
    [ValidateRange(1, 1024)]
    [int]$SizeMB = 100,
    [ValidateRange(2, 20)]
    [int]$PerformanceRuns = 5,
    [string]$BaseUrl = 'http://localhost:4000',
    [string]$DataDirectory = (Join-Path (Split-Path -Parent $PSScriptRoot) 'dataset')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http

$BaseUrl = $BaseUrl.TrimEnd('/')
$runId = [guid]::NewGuid().ToString('N')
$runDirectory = Join-Path $DataDirectory "cloudstore-test-$runId"
$null = New-Item -ItemType Directory -Path $runDirectory -Force
$client = New-Object System.Net.Http.HttpClient
$client.Timeout = [TimeSpan]::FromMinutes(30)

function Invoke-Api {
    param(
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$Token,
        [object]$Body,
        [System.Net.Http.HttpContent]$Content
    )

    $httpMethod = switch ($Method.ToUpperInvariant()) {
        'GET' { [System.Net.Http.HttpMethod]::Get }
        'POST' { [System.Net.Http.HttpMethod]::Post }
        'PATCH' { New-Object System.Net.Http.HttpMethod -ArgumentList 'PATCH' }
        'DELETE' { [System.Net.Http.HttpMethod]::Delete }
        default { throw "Unsupported HTTP method: $Method" }
    }

    $request = New-Object System.Net.Http.HttpRequestMessage($httpMethod, "$BaseUrl$Path")
    if ($Token) {
        $request.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $Token)
    }
    if ($null -ne $Body) {
        $json = ConvertTo-Json -InputObject $Body -Depth 10 -Compress
        $request.Content = New-Object System.Net.Http.StringContent($json, [System.Text.Encoding]::UTF8, 'application/json')
    }
    elseif ($null -ne $Content) {
        $request.Content = $Content
    }

    try {
        $response = $client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        try {
            $responseText = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            if (-not $response.IsSuccessStatusCode) {
                throw "API $Method $Path returned $([int]$response.StatusCode): $responseText"
            }
            if ([string]::IsNullOrWhiteSpace($responseText)) {
                return $null
            }
            return ConvertFrom-Json -InputObject $responseText
        }
        finally {
            $response.Dispose()
        }
    }
    finally {
        $request.Dispose()
    }
}

function New-TestFile {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][long]$Length)

    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    $buffer = New-Object byte[] (4 * 1024 * 1024)
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write)
    try {
        $remaining = $Length
        while ($remaining -gt 0) {
            $rng.GetBytes($buffer)
            $writeLength = [int][Math]::Min($buffer.Length, $remaining)
            $stream.Write($buffer, 0, $writeLength)
            $remaining -= $writeLength
        }
    }
    finally {
        $stream.Dispose()
        $rng.Dispose()
    }
}

function Send-TestFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Token,
        [string]$FileId
    )

    $multipart = New-Object System.Net.Http.MultipartFormDataContent
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $fileContent = New-Object System.Net.Http.StreamContent($stream)
        $fileContent.Headers.ContentType = New-Object System.Net.Http.Headers.MediaTypeHeaderValue('application/octet-stream')
        $multipart.Add($fileContent, 'file', [System.IO.Path]::GetFileName($Path))
        if ($FileId) {
            $multipart.Add((New-Object System.Net.Http.StringContent($FileId)), 'fileId')
        }
        return Invoke-Api -Method POST -Path '/api/files/upload' -Token $Token -Content $multipart
    }
    finally {
        $multipart.Dispose()
        $stream.Dispose()
    }
}

function Save-Download {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Token,
        [Parameter(Mandatory = $true)][string]$Destination
    )

    $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, "$BaseUrl$Path")
    $request.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $Token)
    try {
        $response = $client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        try {
            if (-not $response.IsSuccessStatusCode) {
                $responseText = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                throw "Download $Path returned $([int]$response.StatusCode): $responseText"
            }
            $inputStream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
            $outputStream = [System.IO.File]::Create($Destination)
            try {
                $inputStream.CopyTo($outputStream)
            }
            finally {
                $outputStream.Dispose()
                $inputStream.Dispose()
            }
        }
        finally {
            $response.Dispose()
        }
    }
    finally {
        $request.Dispose()
    }
}

function Assert-SameFile {
    param([string]$Expected, [string]$Actual, [string]$Label)

    $expectedHash = (Get-FileHash -LiteralPath $Expected -Algorithm SHA256).Hash
    $actualHash = (Get-FileHash -LiteralPath $Actual -Algorithm SHA256).Hash
    if ($expectedHash -ne $actualHash) {
        throw "$Label failed: SHA-256 differs (expected $expectedHash, got $actualHash)"
    }
    Write-Host "PASS: $Label (SHA-256 $actualHash)"
}

function Measure-Upload {
    param([string]$Label, [string]$Path, [string]$Token, [string]$FileId)

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $result = Send-TestFile -Path $Path -Token $Token -FileId $FileId
    $timer.Stop()
    $rate = [Math]::Round(((Get-Item -LiteralPath $Path).Length / 1MB) / [Math]::Max($timer.Elapsed.TotalSeconds, 0.001), 2)
    Write-Host ("PASS: {0} uploaded in {1:N2}s ({2} MiB/s)" -f $Label, $timer.Elapsed.TotalSeconds, $rate)
    return [pscustomobject]@{
        Response = $result
        Seconds = $timer.Elapsed.TotalSeconds
        MiBPerSecond = $rate
    }
}

try {
    $null = Invoke-Api -Method GET -Path '/health'
    $sizeBytes = [long]$SizeMB * 1MB
    $source = Join-Path $runDirectory 'random-100mb.bin'
    $duplicate = Join-Path $runDirectory 'identical-copy.bin'
    $revised = Join-Path $runDirectory 'version-2.bin'
    $downloadedV1 = Join-Path $runDirectory 'download-version-1.bin'
    $downloadedV2 = Join-Path $runDirectory 'download-version-2.bin'
    $sharedDownload = Join-Path $runDirectory 'shared-download.bin'
    $failoverDownload = Join-Path $runDirectory 'failover-download.bin'

    Write-Host "Creating $SizeMB MiB of random test data in $runDirectory"
    New-TestFile -Path $source -Length $sizeBytes
    [System.IO.File]::Copy($source, $duplicate)
    [System.IO.File]::Copy($source, $revised)
    $revisionStream = [System.IO.File]::Open($revised, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite)
    try {
        $firstByte = $revisionStream.ReadByte()
        $revisionStream.Position = 0
        $revisionStream.WriteByte([byte](($firstByte + 1) % 256))
    }
    finally {
        $revisionStream.Dispose()
    }

    $ownerEmail = "cloudstore-owner-$runId@example.test"
    $shareEmail = "cloudstore-share-$runId@example.test"
    $ownerPassword = "TestOnly-$runId!"
    $sharePassword = "TestOnly-$runId!"
    $owner = Invoke-Api -Method POST -Path '/api/auth/register' -Body @{
        name = 'CloudStore Test Owner'
        email = $ownerEmail
        password = $ownerPassword
    }
    $recipient = Invoke-Api -Method POST -Path '/api/auth/register' -Body @{
        name = 'CloudStore Test Recipient'
        email = $shareEmail
        password = $sharePassword
    }

    $before = Invoke-Api -Method GET -Path '/api/analytics/overview' -Token $owner.token
    $initialMeasurement = Measure-Upload -Label 'Initial file' -Path $source -Token $owner.token
    $firstUpload = $initialMeasurement.Response
    if ([long]$firstUpload.size -ne $sizeBytes) {
        throw "Initial upload size mismatch: expected $sizeBytes bytes, got $($firstUpload.size)"
    }
    $afterFirst = Invoke-Api -Method GET -Path '/api/analytics/overview' -Token $owner.token

    $duplicateMeasurement = Measure-Upload -Label 'Identical duplicate' -Path $duplicate -Token $owner.token
    $duplicateUpload = $duplicateMeasurement.Response
    $afterDuplicate = Invoke-Api -Method GET -Path '/api/analytics/overview' -Token $owner.token
    if ([long]$afterDuplicate.uniquePhysicalBytes -ne [long]$afterFirst.uniquePhysicalBytes) {
        throw "Deduplication failed: unique physical bytes changed from $($afterFirst.uniquePhysicalBytes) to $($afterDuplicate.uniquePhysicalBytes) after identical upload"
    }
    Write-Host 'PASS: Identical upload did not increase unique physical bytes'

    $versionMeasurement = Measure-Upload -Label 'Version 2 (one changed byte)' -Path $revised -Token $owner.token -FileId $firstUpload.fileId
    $versionUpload = $versionMeasurement.Response
    if ([int]$versionUpload.version -ne 2) {
        throw "Version creation failed: expected version 2, got $($versionUpload.version)"
    }
    $afterPartialOverlap = Invoke-Api -Method GET -Path '/api/analytics/overview' -Token $owner.token
    $newPhysicalBytes = [long]$afterPartialOverlap.uniquePhysicalBytes - [long]$afterDuplicate.uniquePhysicalBytes
    if ($newPhysicalBytes -le 0 -or $newPhysicalBytes -ge $sizeBytes) {
        throw "Partial-overlap check failed: expected new physical bytes between 0 and $sizeBytes, got $newPhysicalBytes"
    }
    $overlapPercent = [Math]::Round((($sizeBytes - $newPhysicalBytes) / [double]$sizeBytes) * 100, 2)
    Write-Host ("PASS: Partial overlap reused {0}% of the original file ({1} new physical bytes)" -f $overlapPercent, $newPhysicalBytes)
    $details = Invoke-Api -Method GET -Path "/api/files/$($firstUpload.fileId)" -Token $owner.token
    if (@($details.versions).Count -lt 2) {
        throw 'Version list does not contain both versions'
    }
    Write-Host 'PASS: New version created and listed'

    Save-Download -Path "/api/files/$($firstUpload.fileId)/download?version=1" -Token $owner.token -Destination $downloadedV1
    Assert-SameFile -Expected $source -Actual $downloadedV1 -Label 'Version 1 download'
    Save-Download -Path "/api/files/$($firstUpload.fileId)/download?version=2" -Token $owner.token -Destination $downloadedV2
    Assert-SameFile -Expected $revised -Actual $downloadedV2 -Label 'Version 2 download'

    $null = Invoke-Api -Method POST -Path "/api/files/$($firstUpload.fileId)/share" -Token $owner.token -Body @{
        email = $shareEmail
        permission = 'DOWNLOAD'
    }
    $sharedFiles = Invoke-Api -Method GET -Path '/api/files/shared' -Token $recipient.token
    if (-not (@($sharedFiles.files) | Where-Object { $_.id -eq $firstUpload.fileId })) {
        throw 'Shared file is not visible to the recipient'
    }
    Save-Download -Path "/api/files/$($firstUpload.fileId)/download?version=1" -Token $recipient.token -Destination $sharedDownload
    Assert-SameFile -Expected $source -Actual $sharedDownload -Label 'Shared download'

    $nodes = Invoke-Api -Method GET -Path '/api/storage/nodes' -Token $owner.token
    $node = @($nodes.nodes | Where-Object { $_.status -eq 'ONLINE' -and [int]$_.chunks -gt 0 } | Select-Object -First 1)
    if ($node.Count -eq 0) {
        throw 'No online storage node with replicas was found for failover test'
    }
    $offlineNode = $node[0]
    $null = Invoke-Api -Method PATCH -Path "/api/storage/nodes/$($offlineNode.id)" -Token $owner.token -Body @{ status = 'OFFLINE' }
    try {
        Save-Download -Path "/api/files/$($firstUpload.fileId)/download?version=1" -Token $owner.token -Destination $failoverDownload
        Assert-SameFile -Expected $source -Actual $failoverDownload -Label "Download with $($offlineNode.name) offline"
    }
    finally {
        $null = Invoke-Api -Method PATCH -Path "/api/storage/nodes/$($offlineNode.id)" -Token $owner.token -Body @{ status = 'ONLINE' }
        Write-Host "Restored $($offlineNode.name) to ONLINE"
    }

    $beforeRepeats = Invoke-Api -Method GET -Path '/api/analytics/overview' -Token $owner.token
    $performanceRates = @()
    for ($run = 1; $run -le $PerformanceRuns; $run++) {
        $measurement = Measure-Upload -Label "Repeated identical upload $run/$PerformanceRuns" -Path $duplicate -Token $owner.token -FileId $duplicateUpload.fileId
        if ([int]$measurement.Response.version -ne ($run + 1)) {
            throw "Repeated upload $run did not create the expected version"
        }
        $performanceRates += [double]$measurement.MiBPerSecond
    }
    $afterRepeats = Invoke-Api -Method GET -Path '/api/analytics/overview' -Token $owner.token
    if ([long]$afterRepeats.uniquePhysicalBytes -ne [long]$beforeRepeats.uniquePhysicalBytes) {
        throw 'Repeated identical uploads unexpectedly increased unique physical bytes'
    }
    $sortedRates = @($performanceRates | Sort-Object)
    $middle = [int][Math]::Floor($sortedRates.Count / 2)
    if (($sortedRates.Count % 2) -eq 1) {
        $medianRate = $sortedRates[$middle]
    }
    else {
        $medianRate = ($sortedRates[$middle - 1] + $sortedRates[$middle]) / 2
    }
    Write-Host ("PASS: Repeated uploads added no unique physical bytes; median throughput {0:N2} MiB/s across {1} runs" -f $medianRate, $PerformanceRuns)

    $after = Invoke-Api -Method GET -Path '/api/analytics/overview' -Token $owner.token
    Write-Host ''
    Write-Host 'ALL TESTS PASSED'
    Write-Host ("Unique physical bytes before run: {0}" -f $before.uniquePhysicalBytes)
    Write-Host ("Unique physical bytes after duplicate: {0}" -f $afterDuplicate.uniquePhysicalBytes)
    Write-Host ("Partial-overlap new physical bytes: {0}" -f $newPhysicalBytes)
    Write-Host ("Logical bytes after run: {0}" -f $after.logicalBytes)
    Write-Host ("Replicas: {0}; online nodes: {1}/{2}" -f $after.replicas, $after.onlineNodes, $after.nodes)
    Write-Host "Owner login: $ownerEmail / $ownerPassword"
    Write-Host "Recipient login: $shareEmail / $sharePassword"
    Write-Host "Files and downloads retained at: $runDirectory"
    Write-Host 'The test file records remain in the database; remove them from the UI when you are done.'
}
finally {
    $client.Dispose()
}