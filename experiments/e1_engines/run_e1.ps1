# E1 runner (pre-registration: journal/0079). Process A = gc_probe spin kernels on the 3d engine; process B = one of
# h2d, d2h, d2d copies (e1_copy.exe), nvenc / nvdec (ffmpeg), or compute (a second gc_probe, method check).
# Per rep and pair: B alone, A alone, A + B together (A starts first and is stopped after B ends). Order shuffled per rep.
# Output: data/e1_engines/<UTC stamp>/ with raw stdout per run, manifest.jsonl (one line per run), counters_*.csv, env.json.
param([int]$Reps = 3, [double]$BSec = 8, [string[]]$Only = @(), [string]$AMode = 'proc')   # -AMode procq: A keeps 4 jobs queued (E1c, journal 0083)   # -Only: subset of the pair names below (default: E1's six)
$ErrorActionPreference = 'Stop'
$root = 'C:\Users\arjun\governor'
$e1 = "$root\experiments\e1_engines"; $gc = "$root\experiments\s1_spatial\gc_probe.exe"; $copy = "$e1\e1_copy.exe"
$ff = (Get-Command ffmpeg).Source
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
$out = "$root\data\e1_engines\$stamp"; New-Item -ItemType Directory -Force $out | Out-Null
$vid = "$env:TEMP\e1_in1080.mp4"   # decode input, regenerated each run, not committed
& $ff -hide_banner -loglevel error -f lavfi -i 'testsrc2=size=1920x1080:rate=60' -frames:v 1800 -c:v h264_nvenc -preset p1 -y $vid
if ($LASTEXITCODE -ne 0) { throw 'could not make decode input' }

function Ep { [int64]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) * 1000000 }
function Smi { (nvidia-smi --query-gpu=clocks.sm,clocks.mem,temperature.gpu,power.draw,pstate --format=csv,noheader) -join '' }
$env_info = [ordered]@{
    driver = (nvidia-smi --query-gpu=driver_version --format=csv,noheader) -join ''
    hags_reg = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name HwSchMode -ErrorAction SilentlyContinue).HwSchMode
    battery_status = (Get-CimInstance Win32_Battery).BatteryStatus   # 1 = discharging, 2 = on AC
    power_plan = (powercfg /getactivescheme) -join ''
    reps = $Reps; b_seconds = $BSec; stamp = $stamp
}
$env_info | ConvertTo-Json | Set-Content -Encoding utf8 "$out\env.json"

$frames_enc = [int](1000 * $BSec)   # about BSec seconds alone (measured ~1000 fps)
$pairs = [ordered]@{
    h2d     = @($copy, "h2d --seconds $BSec")
    d2h     = @($copy, "d2h --seconds $BSec")
    d2d     = @($copy, "d2d --seconds $BSec")
    nvenc   = @($ff, "-hide_banner -loglevel error -f lavfi -i nullsrc=s=1920x1080:r=60,format=nv12 -frames:v $frames_enc -c:v h264_nvenc -preset p1 -f null -")
    nvdec   = @($ff, "-hide_banner -loglevel error -stream_loop 3 -hwaccel cuda -hwaccel_output_format cuda -i $vid -f null -")
    compute = @($gc, "proc 0 B $BSec")
}
$extra = [ordered]@{   # E1b (journal 0081)
    h2d_noev = @($copy, "h2d --no-events --seconds $BSec")
    cpu      = @($ff, "-hide_banner -loglevel error -stream_loop 3 -i $vid -f null -")
}
$Only = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ })   # -File passes "a,b,c" as one string
if ($Only.Count) {   # (PowerShell names are case-insensitive: the parameter must not be called $Pairs)
    $all = [ordered]@{}; foreach ($k in $pairs.Keys) { $all[$k] = $pairs[$k] }; foreach ($k in $extra.Keys) { $all[$k] = $extra[$k] }
    $pairs = [ordered]@{}; foreach ($k in $Only) { if (-not $all.Contains($k)) { throw "unknown pair $k" }; $pairs[$k] = $all[$k] }
}
$env_info['pairs'] = @($pairs.Keys); $env_info['a_mode'] = $AMode; $env_info | ConvertTo-Json | Set-Content -Encoding utf8 "$out\env.json"

function Start-P($exe, $argline, $file) {
    $p = Start-Process -FilePath $exe -ArgumentList $argline -RedirectStandardOutput $file -RedirectStandardError "$file.err" -NoNewWindow -PassThru
    $null = $p.Handle   # keep the handle so ExitCode is available after exit
    $p
}
function Log($obj) { ($obj | ConvertTo-Json -Compress) | Add-Content -Encoding utf8 "$out\manifest.jsonl" }

for ($r = 0; $r -lt $Reps; $r++) {
    $order = $pairs.Keys | Get-Random -Count $pairs.Count
    foreach ($p in $order) {
        $exe, $argline = $pairs[$p]
        # 1. B alone, right after a 2 s warm-up kernel run so the GPU (and its PCIe link) is out of its idle power state
        $pw = Start-P $gc "proc 0 W 2" "$out\r${r}_${p}_warm.txt"; $pw.WaitForExit()
        $f = "$out\r${r}_${p}_Balone.txt"; $s0 = Smi; $t0 = Ep
        $pb = Start-P $exe $argline $f; $pb.WaitForExit(); $t1 = Ep
        Log ([ordered]@{rep=$r; pair=$p; cond='B_alone'; b_file=(Split-Path $f -Leaf); b_start=$t0; b_end=$t1; b_exit=$pb.ExitCode; smi0=$s0; smi1=(Smi)})
        # 2. A alone
        $f = "$out\r${r}_${p}_Aalone.txt"; $s0 = Smi; $t0 = Ep
        $pa = Start-P $gc "$AMode 0 A $BSec" $f; $pa.WaitForExit(); $t1 = Ep
        Log ([ordered]@{rep=$r; pair=$p; cond='A_alone'; a_file=(Split-Path $f -Leaf); a_start=$t0; a_end=$t1; a_exit=$pa.ExitCode; smi0=$s0; smi1=(Smi)})
        # 3. together: A first (long enough to outlast a slowed B), then B; A is stopped once B is done
        $fa = "$out\r${r}_${p}_A_with.txt"; $fb = "$out\r${r}_${p}_B_with.txt"; $s0 = Smi
        $pa = Start-P $gc "$AMode 0 A $(4 * $BSec + 10)" $fa
        Start-Sleep -Milliseconds 1500
        # one sample per call: instances come and go while processes start, which makes a multi-sample call fail
        $cj = Start-Job { 1..5 | ForEach-Object { Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 500 } |
              ForEach-Object { $ts = $_.Timestamp.ToString('o'); $_.CounterSamples | Where-Object CookedValue -gt 0 |
              ForEach-Object { "$ts,$($_.InstanceName),$([math]::Round($_.CookedValue, 2))" } } }
        $t0 = Ep; $pb = Start-P $exe $argline $fb; $pb.WaitForExit(); $t1 = Ep
        $s1 = Smi
        Stop-Process -Id $pa.Id -Force -ErrorAction SilentlyContinue
        $cnt = Receive-Job $cj -Wait -AutoRemoveJob -ErrorAction SilentlyContinue
        $cf = "$out\counters_r${r}_${p}.csv"; @('timestamp,instance,util') + $cnt | Set-Content -Encoding utf8 $cf
        Log ([ordered]@{rep=$r; pair=$p; cond='together'; a_file=(Split-Path $fa -Leaf); b_file=(Split-Path $fb -Leaf); b_start=$t0; b_end=$t1;
             b_exit=$pb.ExitCode; a_pid=$pa.Id; b_pid=$pb.Id; counters=(Split-Path $cf -Leaf); smi0=$s0; smi1=$s1})
        Start-Sleep -Seconds 2
    }
}
"done: $out"
