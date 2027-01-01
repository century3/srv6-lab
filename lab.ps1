param([ValidateSet('up','show','plain','sr','test','te-r2','te-r3','te','dynamic','down')][string]$Action = 'test')
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$vm = 'srv6-kvm-lab'
$image = 'quay.io/frrouting/frr:10.3.1'
function RunDocker {
    & docker @args
    if ($LASTEXITCODE -ne 0) { throw "docker failed: $args" }
}
if ($Action -eq 'down') {
    RunDocker rm -f $vm
    return
}
if ($Action -eq 'up') {
    RunDocker build -t srv6-kvm:local .\vm
    if (!(docker image ls -q $image)) { RunDocker pull $image }
    $tar = Join-Path $env:TEMP "srv6-frr-$PID.tar"
    try {
        RunDocker save -o $tar $image
        RunDocker create --name $vm --device /dev/kvm --network none srv6-kvm:local
        RunDocker cp $tar "${vm}:/input/frr.tar"
        RunDocker cp .\vm\init "${vm}:/input/init"
        RunDocker cp .\lab.sh "${vm}:/input/lab/lab.sh"
        RunDocker cp .\dynamic.py "${vm}:/input/lab/dynamic.py"
        RunDocker cp .\srv6.clab.yml "${vm}:/input/lab/srv6.clab.yml"
    } finally {
        if (Test-Path $tar) { Remove-Item -LiteralPath $tar }
    }
    RunDocker start $vm
    for ($i=0; $i -lt 90; $i++) {
        Start-Sleep 1
        if ((docker logs $vm | Out-String) -match 'SRV6_READY') { return }
        if ((docker inspect -f '{{.State.Running}}' $vm) -ne 'true') { break }
    }
    docker logs $vm
    throw 'SRv6 VM did not become ready'
}
RunDocker exec $vm sh /usr/local/bin/control.sh $Action
if ($Action -in 'test','te','dynamic') {
    $files = switch ($Action) {
        'dynamic' { 'dynamic.html' }
        'te' { 'te-r2.pcap','te-r3.pcap' }
        'test' { 'plain.pcap','end.pcap','dx6.pcap','inner.pcap' }
    }
    New-Item -ItemType Directory -Force -Path .\captures | Out-Null
    foreach ($file in $files) {
        RunDocker exec $vm sh /usr/local/bin/control.sh $file
        RunDocker cp "${vm}:/tmp/$file" ".\captures\$file"
    }
    if ($Action -eq 'dynamic') { Write-Host "Report: $PSScriptRoot\captures\dynamic.html" }
}
