# verify_parity.ps1 - 一键运行全部逐字节对照验证。
#
# 流程：
#   1. 编译上游真实 C++ 基准程序（Crypto / Json / Saas / 状态机）
#   2. 生成基准文件
#   3. 运行 Dart 端比对
#
# 用法：powershell -File tool\verify_parity.ps1

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$vc = 'D:\Program Files (x86)\VisualStudio\VC\Tools\MSVC\14.51.36231'
$sdk = 'D:\Windows Kits\10'
$sdkv = '10.0.26100.0'
$env:INCLUDE = "$vc\include;$sdk\Include\$sdkv\ucrt;$sdk\Include\$sdkv\um;$sdk\Include\$sdkv\shared"
$env:LIB = "$vc\lib\x64;$sdk\Lib\$sdkv\ucrt\x64;$sdk\Lib\$sdkv\um\x64"
$cl = "$vc\bin\Hostx64\x64\cl.exe"

if (-not (Test-Path $cl)) { throw "找不到 cl.exe: $cl" }
if (-not (Test-Path "$sdk\Include\$sdkv")) { throw "找不到 Windows SDK: $sdk" }

New-Item -ItemType Directory -Force -Path "$root\build" | Out-Null

Write-Host '== 1/3 编译 C++ 基准程序 ==' -ForegroundColor Cyan
& $cl /nologo /std:c++20 /EHsc /O2 /Iinclude /Isrc /Ibuild\release\generated /D_CRT_SECURE_NO_WARNINGS `
  /Fe:build\parity_harness.exe /Fo:build\ `
  tool\parity_harness.cpp src\common\Crypto.cpp src\common\Json.cpp `
  src\accounts\Saas.cpp src\accounts\Storage.cpp src\common\Http.cpp `
  src\common\Log.cpp src\common\Settings.cpp advapi32.lib bcrypt.lib ws2_32.lib crypt32.lib | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'parity_harness 编译失败' }

& $cl /nologo /std:c++20 /EHsc /O2 /Iinclude /Isrc /D_CRT_SECURE_NO_WARNINGS `
  /Fe:build\parity_crypto.exe /Fo:build\ `
  tool\parity_crypto.cpp src\common\Crypto.cpp bcrypt.lib crypt32.lib advapi32.lib | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'parity_crypto 编译失败' }

& $cl /nologo /std:c++20 /EHsc /O2 /Iinclude /Isrc /D_CRT_SECURE_NO_WARNINGS `
  /Fe:build\parity_checkin.exe /Fo:build\ `
  tool\parity_checkin.cpp src\common\Json.cpp | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'parity_checkin 编译失败' }

Write-Host '== 2/3 生成基准 ==' -ForegroundColor Cyan
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$h1 = & .\build\parity_harness.exe
[System.IO.File]::WriteAllLines("$root\build\parity_baseline.txt", $h1, $utf8NoBom)
$h2 = & .\build\parity_checkin.exe
[System.IO.File]::WriteAllLines("$root\build\parity_checkin_baseline.txt", $h2, $utf8NoBom)

Write-Host '== 3/3 Dart 比对 ==' -ForegroundColor Cyan
Push-Location app
$dart = 'D:\DevEnv\flutter\bin\dart.bat'
$failed = 0
foreach ($script in @(
    'tool/parity_real.dart',
    'tool/parity_checkin.dart',
    'tool/parity_cross.dart',
    'tool/parity_web_login.dart',
    'tool/parity_store.dart',
    'tool/parity_messages.dart'
  )) {
  Write-Host "-- $script"
  & $dart run $script
  if ($LASTEXITCODE -ne 0) { $failed++ }
}
Pop-Location

if ($failed -gt 0) {
  Write-Host "`n有 $failed 个验证脚本失败" -ForegroundColor Red
  exit 1
}
Write-Host "`n全部逐字节对照验证通过" -ForegroundColor Green
