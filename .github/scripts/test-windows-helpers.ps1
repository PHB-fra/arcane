# Runs, on a Windows Docker host, the commands Arcane sends to its helper containers.
param([Parameter(Mandatory)] [string] $Tools, [Parameter(Mandatory)] [string] $Rustic)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$failures = [System.Collections.Generic.List[string]]::new()

function Step([string] $Name, [scriptblock] $Body) {
    Write-Host "::group::$Name"
    try { & $Body; $result = 'PASS' }
    catch { $result = 'FAIL'; Write-Host "$_"; $failures.Add($Name) }
    Write-Host '::endgroup::'
    Write-Host "$result  $Name"
    "- $result $Name" >> $env:GITHUB_STEP_SUMMARY
}
function Docker-Ok {
    $output = & docker @args 2>&1 | Out-String
    Write-Host "docker $args`n$output"
    if ($LASTEXITCODE -ne 0) { throw "docker exited with code $LASTEXITCODE" }
    $output.Trim()
}
function Assert([bool] $Condition, [string] $Message) { if (-not $Condition) { throw $Message } }
# Same setup as rustic.Run: secrets copied into the stopped container, then started.
function Invoke-Rustic([string[]] $Mounts, [string[]] $Command) {
    $id = Docker-Ok create -e RUSTIC_PASSWORD_FILE=/arcane-secrets/password -e RUSTIC_NO_PROGRESS=true `
        -e RUSTIC_LOG_LEVEL=error -e RUSTIC_CACHE_DIR=/cache -e RUSTIC_REPOSITORY=/backups/rustic `
        --mount 'type=volume,source=t-cache,target=C:\cache' --mount 'type=volume,source=t-backups,target=C:\backups' `
        @Mounts $Rustic @Command
    try {
        Docker-Ok cp arcane-secrets "${id}:C:\" | Out-Null
        Docker-Ok start -a $id
    }
    finally { docker rm -f $id | Out-Null }
}

if ((Get-Service docker).Status -ne 'Running') { Start-Service docker }
"### $((Get-CimInstance Win32_OperatingSystem).Caption)" >> $env:GITHUB_STEP_SUMMARY
Docker-Ok version | Out-Null
Set-Location (New-Item -ItemType Directory -Force "$env:RUNNER_TEMP\helpers")
New-Item -ItemType Directory -Force arcane-secrets | Out-Null
[IO.File]::WriteAllText("$PWD\arcane-secrets\password", 'test-password')

Step 'pull: Docker picks the variant of this host' {
    Docker-Ok pull -q $Tools | Out-Null
    Docker-Ok pull -q $Rustic | Out-Null
    $hostBuild = [Environment]::OSVersion.Version.Build
    foreach ($image in $Tools, $Rustic) {
        $build = Docker-Ok image inspect -f '{{.OsVersion}}' $image
        Assert ($build -like "10.0.$hostBuild.*") "$image is for $build, host is $hostBuild"
    }
}
Step 'tools: the volume helper starts' {
    Docker-Ok run -d --name helper --network none -v 't-source:C:\volume' $Tools sleep infinity | Out-Null
    Start-Sleep -Seconds 3
    Assert ((Docker-Ok inspect -f '{{.State.Running}}' helper) -eq 'true') 'the helper stopped'
}
Step 'tools: every binary starts' {
    Docker-Ok exec helper acfs version | Out-Null
    Docker-Ok exec helper trivy --version | Out-Null
    Docker-Ok exec helper sh -c 'for a in sleep find gzip stat readlink head rm mkdir mv rmdir mktemp tar test chown chmod; do [ -f /bin/$a.exe ] || { echo missing $a; exit 1; }; done' | Out-Null
}
Step 'volume browser: create folder, create, update, rename, move and delete files (acfs apply)' {
    Docker-Ok exec helper sh -c 'rm -rf -- /tmp/arcane-workspace && mkdir -p -- /tmp/arcane-workspace' | Out-Null
    [IO.File]::WriteAllText("$PWD\change-1", 'hello')
    [IO.File]::WriteAllText("$PWD\change-2", 'hello again')
    $changes = @(
        @{ operation = 'create_folder'; path = '/dir' },
        @{ operation = 'create_file'; path = '/dir/a.txt'; stagedName = 'change-1'; size = 5 },
        @{ operation = 'update_file'; path = '/dir/a.txt'; stagedName = 'change-2'; size = 11 },
        @{ operation = 'rename'; path = '/dir/a.txt'; targetPath = '/dir/b.txt' },
        @{ operation = 'create_folder'; path = '/other' },
        @{ operation = 'move'; path = '/dir/b.txt'; targetPath = '/other/b.txt' },
        @{ operation = 'delete'; path = '/dir'; recursive = $true }
    )
    $protocol = ((Docker-Ok exec helper acfs version) | ConvertFrom-Json).protocol
    [IO.File]::WriteAllText("$PWD\manifest-0.json", (@{ version = $protocol; changes = $changes } | ConvertTo-Json -Depth 5))
    foreach ($file in 'change-1', 'change-2', 'manifest-0.json') {
        Docker-Ok cp $file helper:/tmp/arcane-workspace/ | Out-Null
    }
    Docker-Ok exec helper acfs apply --root /volume --staging /tmp/arcane-workspace --manifest manifest-0.json | Out-Null
    Assert ((Docker-Ok exec helper sh -c 'cat /volume/other/b.txt 2>/dev/null || head -n 1 /volume/other/b.txt') -eq 'hello again') 'wrong content'
    Docker-Ok exec helper sh -c 'test ! -e /volume/dir' | Out-Null
}
Step 'volume browser: list, stat and read (acfs)' {
    Assert ((Docker-Ok exec helper acfs list --root /volume --path /) -match 'other') 'folder not listed'
    Docker-Ok exec helper acfs stat --root /volume --path /other/b.txt | Out-Null
    Assert ((Docker-Ok exec helper acfs read --root /volume --path /other/b.txt) -match 'hello again') 'wrong content'
}
Step 'acfs write (failed under Wine)' {
    Docker-Ok exec helper sh -c 'printf hello | acfs write --root /volume --path /written.txt --size 5' | Out-Null
    Docker-Ok exec helper sh -c 'test "$(head -n 1 /volume/written.txt)" = hello' | Out-Null
}
Step 'volume rename: copy between volumes' {
    Docker-Ok run -d --name copy --network none --stop-signal SIGKILL -v 't-source:C:\source:ro' -v 't-target:C:\volume' $Tools sleep infinity | Out-Null
    Docker-Ok exec copy sh -c 'set -o pipefail; tar -C "$1" -cf - . | tar -C "$2" -xf -' sh /source /volume | Out-Null
    Docker-Ok exec copy sh -c 'test "$(head -n 1 /volume/other/b.txt)" = "hello again"' | Out-Null
    docker exec copy sh -c 'set -o pipefail; tar -C /missing -cf - . | tar -C /volume -xf -'
    Assert ($LASTEXITCODE -ne 0) 'a missing source did not fail'
}
$source = @('--mount', 'type=volume,source=t-source,target=C:\volume,readonly')
Step 'rustic: back up a volume' {
    Invoke-Rustic $source @('backup', '--init', '--json', '--host', 'arcane', '--label', 'test', '--as-path', '/', '--', '/volume') | Out-Null
    Invoke-Rustic @() @('snapshots', '--json') | Out-Null
}
Step 'rustic: list a snapshot' {
    $files = Invoke-Rustic @() @('ls', '--json', '--recursive', '--', 'latest:/')
    Assert ($files -match 'b\.txt') 'file not listed'
    $files = Invoke-Rustic @() @('ls', '--json', '--', 'latest:/other/')
    Assert ($files -match 'b\.txt') 'file not listed in its folder'
    Invoke-Rustic @() @('ls', '--long', '--', 'latest:/other/') | Out-Null
}
# With --delete, Arcane restores twice on Windows, and a third time if only the first pass failed.
Step 'rustic: restore over a volume with other files' {
    $target = @('--mount', 'type=volume,source=t-restored,target=C:\volume')
    Docker-Ok run --rm --network none -v 't-restored:C:\volume' $Tools sh -c 'mkdir -p /volume/other /volume/extra && echo old > /volume/other/b.txt && echo x > /volume/extra/x.txt' | Out-Null
    $restore = @('restore', '--verify-existing', '--delete', '--', 'latest:/', '/volume')
    $firstFailed = $false
    try { Invoke-Rustic $target $restore | Out-Null } catch { $firstFailed = $true; Write-Host "first pass failed: $_" }
    Invoke-Rustic $target $restore | Out-Null
    if ($firstFailed) { Invoke-Rustic $target $restore | Out-Null }
    Docker-Ok run --rm --network none -v 't-restored:C:\volume' $Tools sh -c 'test "$(head -n 1 /volume/other/b.txt)" = "hello again" && test ! -e /volume/extra' | Out-Null
}
Step 'trivy: scan an image through the engine pipe' {
    Docker-Ok run --rm --isolation process -e DOCKER_HOST=npipe:////./pipe/docker_engine -v '\\.\pipe\docker_engine:\\.\pipe\docker_engine' `
        -v 't-trivy:C:\root\.cache' $Tools trivy image --image-src docker --scanners vuln --format json --quiet $Rustic | Out-Null
}

docker rm -f helper copy | Out-Null
if ($failures.Count) { Write-Host "::error::Failed: $($failures -join '; ')"; exit 1 }
