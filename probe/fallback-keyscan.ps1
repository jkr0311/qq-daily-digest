# 备用取钥：纯 PowerShell 只读内存扫描（qqe.exe 不可用时用）
# 与 QQExporter keyscan.rs 同款做法：OpenProcess(QUERY_INFORMATION|VM_READ)
# + VirtualQueryEx 枚举可读已提交区 + ReadProcessMemory，只读、不注入、不挂起。
# 输出：16 字节可打印 ASCII 候选，每行一个，写进 -OutFile（默认 candidates.txt）。
# 候选本身未经验证——主脚本会用 fallback-decrypt.ps1 -Verify 逐个验证。
param([string]$OutFile = (Join-Path $PSScriptRoot 'candidates.txt'))
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$code = @'
using System;
using System.Runtime.InteropServices;
public static class MemScan {
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern UIntPtr VirtualQueryEx(IntPtr h, UIntPtr addr, out MEMORY_BASIC_INFORMATION mbi, UIntPtr len);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool ReadProcessMemory(IntPtr h, UIntPtr addr, byte[] buf, UIntPtr size, out UIntPtr read);
    [StructLayout(LayoutKind.Sequential)]
    public struct MEMORY_BASIC_INFORMATION {
        public UIntPtr BaseAddress;
        public UIntPtr AllocationBase;
        public uint AllocationProtect;
        public UIntPtr RegionSize;
        public uint State;
        public uint Protect;
        public uint Type;
    }
    public const uint QUERY_VMREAD = 0x0410; // PROCESS_QUERY_INFORMATION | PROCESS_VM_READ
    public const uint MEM_COMMIT = 0x1000;
    public const uint PAGE_READONLY = 0x02;
    public const uint PAGE_READWRITE = 0x04;
}
'@
Add-Type -TypeDefinition $code -ErrorAction Stop

$cands = New-Object System.Collections.Generic.HashSet[string]
$procs = Get-Process QQ -ErrorAction SilentlyContinue
if (-not $procs) { Write-Host 'FALLBACK-SCAN: 未找到 QQ 进程'; exit 1 }
foreach ($p in $procs) {
    $h = [MemScan]::OpenProcess([MemScan]::QUERY_VMREAD, $false, [uint32]$p.Id)
    if ($h -eq [IntPtr]::Zero) { Write-Host "FALLBACK-SCAN: PID $($p.Id) 打不开（权限不足，跳过）"; continue }
    try {
        $addr = [UIntPtr]::Zero
        $mbi = New-Object MemScan+MEMORY_BASIC_INFORMATION
        $mbiSize = [UIntPtr][System.Runtime.InteropServices.Marshal]::SizeOf($mbi)
        while ($true) {
            $ret = [MemScan]::VirtualQueryEx($h, $addr, [ref]$mbi, $mbiSize)
            if ([uint64]$ret -eq 0) { break }
            $base = [uint64]$mbi.BaseAddress
            $size = [uint64]$mbi.RegionSize
            $readable = ($mbi.State -eq [MemScan]::MEM_COMMIT) -and (($mbi.Protect -eq [MemScan]::PAGE_READWRITE) -or ($mbi.Protect -eq [MemScan]::PAGE_READONLY))
            if ($readable -and $size -gt 0) {
                $off = 0
                $chunk = 1MB
                while ($off -lt $size -and $cands.Count -lt 200) {
                    $n = [Math]::Min($chunk, $size - $off)
                    $buf = New-Object byte[] $n
                    $got = [UIntPtr]::Zero
                    $ok = [MemScan]::ReadProcessMemory($h, [UIntPtr]($base + [uint64]$off), $buf, [UIntPtr]$n, [ref]$got)
                    $g = [uint64]$got
                    if (-not $ok -or $g -eq 0) { $off += $n; continue }
                    for ($i = 0; $i -le $g - 16; $i++) {
                        $all = $true
                        for ($j = 0; $j -lt 16; $j++) {
                            $b = $buf[$i + $j]
                            if ($b -lt 0x21 -or $b -gt 0x7E) { $all = $false; break }
                        }
                        if ($all) {
                            $s = [System.Text.Encoding]::ASCII.GetString($buf, $i, 16)
                            [void]$cands.Add($s)
                            if ($cands.Count -ge 200) { break }
                        }
                    }
                    $off += $g
                }
            }
            $next = $base + $size
            if ($next -eq 0 -or $next -le $base) { break }
            $addr = [UIntPtr]$next
        }
    } finally {
        [void][MemScan]::CloseHandle($h)
    }
    if ($cands.Count -ge 200) { break }
}
$cands | Out-File -LiteralPath $OutFile -Encoding utf8
Write-Host "FALLBACK-SCAN: 候选 $($cands.Count) 个 -> $OutFile"
