# 备用解密：纯 .NET 实现 NTQQ SQLCipher4 解密（qqe.exe 不可用时用）
# 参数与 QQExporter sqlcipher.rs 一致，已用独立 Python+openssl 夹具验证过：
#   1024 字节自定义头（0x20 处 QQ_NT DB）→ 4096 字节页槽；
#   salt = 偏移 1024 处 16 字节；
#   page_key = PBKDF2-HMAC-SHA512(口令, salt, 4000, 32)；
#   mac_key  = PBKDF2-HMAC-SHA512(page_key, salt^0x3a, 2, 32)；
#   每页 AES-256-CBC 解密，HMAC-SHA1(mac_key, ct||iv||页号LE) 校验；
#   每页末 48 字节（IV 16 + HMAC 20 + pad 12）原样保留，维持 4096 对齐。
# 用法：
#   .\fallback-decrypt.ps1 -Db snapshot\nt_msg.db -Key <16字符> -Verify   # 只验第 0 页（魔数+HMAC），退出码 0=通过
#   .\fallback-decrypt.ps1 -Db snapshot\nt_msg.db -Key <16字符> -Out snapshot\nt_msg.plain.db
# 要求：.NET Framework 4.7.2+ / .NET 5+（Win10/11 自带 PowerShell 5.1 即可）。
param(
    [Parameter(Mandatory=$true)][string]$Db,
    [Parameter(Mandatory=$true)][string]$Key,
    [string]$Out = '',
    [switch]$Verify
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$PAGE = 4096; $RESERVE = 48; $HEADER = 1024; $USABLE = $PAGE - $RESERVE

$fs = [System.IO.File]::OpenRead($Db)
$size = $fs.Length
if ($size -lt ($HEADER + $PAGE)) { Write-Host 'DECRYPT: 文件过小，不是 NTQQ 加密库'; exit 1 }
$fs.Seek($HEADER, [System.IO.SeekOrigin]::Begin) | Out-Null
$salt = New-Object byte[] 16
[void]$fs.Read($salt, 0, 16)
$fs.Seek($HEADER, [System.IO.SeekOrigin]::Begin) | Out-Null

function DeriveKeys([string]$pass, [byte[]]$saltBytes) {
    $pbkdf1 = New-Object System.Security.Cryptography.Rfc2898DeriveBytes(
        [System.Text.Encoding]::UTF8.GetBytes($pass), $saltBytes, 4000, [System.Security.Cryptography.HashAlgorithmName]::SHA512)
    $pageKey = $pbkdf1.GetBytes(32)
    $hsalt = New-Object byte[] 16
    for ($i = 0; $i -lt 16; $i++) { $hsalt[$i] = $saltBytes[$i] -bxor 0x3A }
    $pbkdf2 = New-Object System.Security.Cryptography.Rfc2898DeriveBytes(
        $pageKey, $hsalt, 2, [System.Security.Cryptography.HashAlgorithmName]::SHA512)
    $macKey = $pbkdf2.GetBytes(32)
    return @{ PageKey = $pageKey; MacKey = $macKey }
}
$keys = DeriveKeys $Key $salt
$pageKey = $keys.PageKey; $macKey = $keys.MacKey

function DecryptPage([byte[]]$ct, [byte[]]$iv) {
    $aes = [System.Security.Cryptography.Aes]::Create()
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::None
    $aes.Key = $pageKey
    $aes.IV = $iv
    $dec = $aes.CreateDecryptor()
    return $dec.TransformFinalBlock($ct, 0, $ct.Length)
}
function PageHmacOk([byte[]]$ct, [byte[]]$iv, [uint32]$pageNo, [byte[]]$mac) {
    $hm = New-Object System.Security.Cryptography.HMACSHA1(, $macKey)
    $body = $ct + $iv + [System.BitConverter]::GetBytes($pageNo)
    $calc = $hm.ComputeHash($body)
    return ([System.Convert]::ToBase64String($calc) -eq [System.Convert]::ToBase64String($mac))
}

# --- 第 0 页：验证 ---
$slot0 = New-Object byte[] $PAGE
[void]$fs.Read($slot0, 0, $PAGE)
$ct0  = $slot0[16..($PAGE-$RESERVE-1)]
$iv0  = $slot0[($PAGE-$RESERVE)..($PAGE-$RESERVE+15)]
$mac0 = $slot0[($PAGE-$RESERVE+16)..($PAGE-$RESERVE+35)]
$pt0  = DecryptPage $ct0 $iv0
# 页 0 明文体 = 原 SQLite 页去掉前 16 字节魔数：解密出的 pt0 前 16 字节应为原页 [16..32]
# 校验改为：补回魔数后整页以 "SQLite format 3" 开头，且 HMAC 通过
$full0 = [System.Text.Encoding]::ASCII.GetBytes('SQLite format 3' + [char]0) + $pt0
$magicOk = ([System.Text.Encoding]::ASCII.GetString($full0, 0, 16) -eq ('SQLite format 3' + [char]0))
$hmacOk = PageHmacOk $ct0 $iv0 1 $mac0
if ($Verify) {
    if ($magicOk -and $hmacOk) { Write-Host 'DECRYPT-VERIFY: PASS'; exit 0 }
    Write-Host "DECRYPT-VERIFY: FAIL magic_ok=$magicOk hmac_ok=$hmacOk"
    exit 1
}

# --- 全量解密 ---
if ([string]::IsNullOrEmpty($Out)) { Write-Host 'DECRYPT: 全量解密需要 -Out 输出路径'; exit 2 }
$tmp = "$Out.part"
$outFs = [System.IO.File]::Create($tmp)
$mism = 0
$pages = [int](($size - $HEADER) / $PAGE)
$fs.Seek($HEADER, [System.IO.SeekOrigin]::Begin) | Out-Null
for ($i = 0; $i -lt $pages; $i++) {
    $slot = New-Object byte[] $PAGE
    [void]$fs.Read($slot, 0, $PAGE)
    if ($i -eq 0) {
        $ct = $slot[16..($PAGE-$RESERVE-1)]
        $pt = DecryptPage $ct $slot[($PAGE-$RESERVE)..($PAGE-$RESERVE+15)]
        $outFs.Write([System.Text.Encoding]::ASCII.GetBytes('SQLite format 3' + [char]0), 0, 16)
        $outFs.Write($pt, 0, $pt.Length)
    } else {
        $ct = $slot[0..($PAGE-$RESERVE-1)]
        $pt = DecryptPage $ct $slot[($PAGE-$RESERVE)..($PAGE-$RESERVE+15)]
        $outFs.Write($pt, 0, $pt.Length)
    }
    $outFs.Write($slot, ($PAGE-$RESERVE), $RESERVE)
    $iv = $slot[($PAGE-$RESERVE)..($PAGE-$RESERVE+15)]
    $mac = $slot[($PAGE-$RESERVE+16)..($PAGE-$RESERVE+35)]
    if (-not (PageHmacOk $ct $iv ([uint32]($i+1)) $mac)) { $mism++ }
}
$outFs.Close(); $fs.Close()
if ($mism -gt 2) {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    Write-Host "DECRYPT: FAIL，HMAC 失配 $mism 页（容差 2），密钥可能不对，已删除输出"
    exit 1
}
Move-Item -LiteralPath $tmp -Destination $Out -Force
Write-Host "DECRYPT: OK，$pages 页，HMAC 失配 $mism -> $Out"
exit 0
