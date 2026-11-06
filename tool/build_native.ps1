# build_native.ps1 - 在 VS 工作负载不完整时构建 Windows 原生部分。
#
# 前提：已用 tool_backend.bat 生成 build\windows\app.so（见 README）。
#
# 用法：powershell -File tool\build_native.ps1
#       powershell -File tool\build_native.ps1 -SdkVersion 10.0.28000.0

param(
  [string]$SdkVersion = '10.0.26100.0',
  [string]$RcVersion  = '10.0.28000.0'
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$app = Join-Path $root 'app'
$build = Join-Path $app 'build\windows\x64'

$vc  = 'D:\Program Files (x86)\VisualStudio\VC\Tools\MSVC\14.51.36231'
$sdk = 'D:\Windows Kits\10'
$vcvars = 'D:\Program Files (x86)\VisualStudio\VC\Auxiliary\Build\vcvars64.bat'

foreach ($p in @($vcvars, $vc, $sdk, $build)) {
  if (-not (Test-Path $p)) { throw "路径不存在: $p" }
}

# 路径含空格时 MSBuild 的 /p: 参数会被拆开，用目录联接（junction）规避。
$sdkLink = 'D:\WindowsKits'
if (-not (Test-Path "$sdkLink\Include")) {
  cmd /c "mklink /J `"$sdkLink`" `"$sdk`"" | Out-Null
  if (-not (Test-Path "$sdkLink\Include")) { throw '创建 SDK 目录联接失败' }
}

$bat = Join-Path $env:TEMP 'fltrae_build_native.bat'
$msbuildArgs = "ALL_BUILD.vcxproj /p:Configuration=Release /p:Platform=x64 " +
  "/p:WindowsTargetPlatformVersion=$SdkVersion /p:UseEnv=true /p:DisableRegistryUse=true " +
  "/p:VCToolsInstallDir=`"$vc`" /m /v:minimal"
$lines = @(
  '@echo off',
  "call `"$vcvars`" >nul 2>&1",
  "set `"WindowsSdkDir=$sdkLink\`"",
  "set `"UniversalCRTSdkDir=$sdkLink\`"",
  "set `"WindowsSDKVersion=$SdkVersion\`"",
  # rc.exe 可能只存在于另一个 SDK 版本
  "set `"PATH=$sdkLink\bin\$RcVersion\x64;%PATH%`"",
  "set `"INCLUDE=$sdkLink\Include\$SdkVersion\um;$sdkLink\Include\$SdkVersion\shared;$sdkLink\Include\$SdkVersion\ucrt;$sdkLink\Include\$SdkVersion\winrt;$vc\include`"",
  "set `"LIB=$sdkLink\Lib\$SdkVersion\um\x64;$sdkLink\Lib\$SdkVersion\ucrt\x64;$vc\lib\x64`"",
  "cd /d `"$build`"",
  "msbuild $msbuildArgs",
  'exit /b %errorlevel%'
)
Set-Content -Path $bat -Value ($lines -join "`r`n") -Encoding ASCII

Write-Host "构建 $build ..." -ForegroundColor Cyan
cmd /c $bat
if ($LASTEXITCODE -ne 0) { throw "MSBuild 失败（退出码 $LASTEXITCODE）" }

$release = Join-Path $build 'runner\Release'
$appSo = Join-Path $app 'build\windows\app.so'
if (Test-Path $appSo) {
  Copy-Item $appSo (Join-Path $release 'data\app.so') -Force
  Write-Host "已更新 data\app.so" -ForegroundColor Green
}
Write-Host "产物: $release\fltrae_relay.exe" -ForegroundColor Green
