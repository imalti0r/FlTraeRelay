# release.ps1 - 一键打包 Windows 版（portable zip + 安装包 exe）。
#
# 用法：
#   powershell -File tool\release.ps1                    # 用当前 pubspec 版本
#   powershell -File tool\release.ps1 -Version 1.5.0     # 指定版本（同时改 pubspec 与 iss）
#   powershell -File tool\release.ps1 -SkipInstaller     # 只出 portable zip
#
# 流程：
#   1. 同步版本号（pubspec.yaml / installer.iss）
#   2. flutter assemble 生成 AOT 产物（不检查 VS 工具链）
#   3. build_native.ps1 编译原生部分
#   4. 组装 dist_stage\FlTraeRelay
#   5. 打 portable zip
#   6. ISCC 生成安装包

param(
  [string]$Version = '',
  [switch]$SkipInstaller,
  [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$app = Join-Path $root 'app'
$stage = Join-Path $root 'dist_stage'
$dist = Join-Path $stage 'FlTraeRelay'
$release = Join-Path $app 'build\windows\x64\runner\Release'
$iss = Join-Path $stage 'installer.iss'

function Step($msg) { Write-Host "`n== $msg ==" -ForegroundColor Cyan }

# ---------- 1. 版本号 ----------
Step '1/6 同步版本号'
$pubspec = Join-Path $app 'pubspec.yaml'
$current = (Select-String -Path $pubspec -Pattern '^version: (.+)$').Matches[0].Groups[1].Value
$curName = ($current -split '\+')[0]
if (-not $Version) {
  $Version = $curName
  Write-Host "沿用当前版本: $Version"
} else {
  if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "版本号格式应为 x.y.z，收到: $Version" }
  $buildNum = (($current -split '\+') + @('1'))[1]
  $yaml = Get-Content $pubspec -Raw
  $yaml = $yaml -replace '(?m)^version: .+$', "version: $Version+$buildNum"
  [System.IO.File]::WriteAllText($pubspec, $yaml)
  Write-Host "pubspec 版本: $Version+$buildNum"
}

$issText = Get-Content $iss -Raw
$issText = $issText -replace '(?m)^#define MyAppVersion ".*"$', "#define MyAppVersion `"$Version`""
[System.IO.File]::WriteAllText($iss, $issText)
Write-Host "installer.iss 版本: $Version"

# Windows 资源版本（exe 文件属性）来自 generated_config.cmake，由 flutter build 写入。
# 手动构建路径不会刷新它，这里直接同步，否则 exe 属性仍显示旧版本。
$genCfg = Join-Path $app 'windows\flutter\ephemeral\generated_config.cmake'
if (Test-Path $genCfg) {
  $parts = $Version -split '\.'
  $buildNum = (($current -split '\+') + @('1'))[1]
  $cfg = Get-Content $genCfg -Raw
  $cfg = $cfg -replace '(?m)^set\(FLUTTER_VERSION ".*" PARENT_SCOPE\)$', "set(FLUTTER_VERSION `"$Version+$buildNum`" PARENT_SCOPE)"
  $cfg = $cfg -replace '(?m)^set\(FLUTTER_VERSION_MAJOR .* PARENT_SCOPE\)$', "set(FLUTTER_VERSION_MAJOR $($parts[0]) PARENT_SCOPE)"
  $cfg = $cfg -replace '(?m)^set\(FLUTTER_VERSION_MINOR .* PARENT_SCOPE\)$', "set(FLUTTER_VERSION_MINOR $($parts[1]) PARENT_SCOPE)"
  $cfg = $cfg -replace '(?m)^set\(FLUTTER_VERSION_PATCH .* PARENT_SCOPE\)$', "set(FLUTTER_VERSION_PATCH $($parts[2]) PARENT_SCOPE)"
  $cfg = $cfg -replace '(?m)^set\(FLUTTER_VERSION_BUILD .* PARENT_SCOPE\)$', "set(FLUTTER_VERSION_BUILD $buildNum PARENT_SCOPE)"
  [System.IO.File]::WriteAllText($genCfg, $cfg)
  Write-Host "exe 资源版本: $Version.$buildNum"
}

# ---------- 2 & 3. 构建 ----------
if (-not $SkipBuild) {
  Step '2/6 生成 Dart AOT 产物'
  $env:FLUTTER_ROOT = 'D:\DevEnv\flutter'
  $env:PROJECT_DIR = $app
  $env:FLUTTER_BUILD_MODE = 'release'
  $env:TRACK_WIDGET_CREATION = 'true'
  $env:TREE_SHAKE_ICONS = 'false'
  $env:PACKAGE_CONFIG = Join-Path $app '.dart_tool\package_config.json'
  $env:FLUTTER_TARGET = 'lib\main.dart'
  Push-Location $app
  try {
    & "$env:FLUTTER_ROOT\packages\flutter_tools\bin\tool_backend.bat" windows-x64 Release
    if ($LASTEXITCODE -ne 0) { throw "flutter assemble 失败" }
  } finally { Pop-Location }

  Step '3/6 编译原生部分'
  & (Join-Path $PSScriptRoot 'build_native.ps1')
} else {
  Write-Host '跳过构建，使用现有产物' -ForegroundColor Yellow
}

if (-not (Test-Path (Join-Path $release 'fltrae_relay.exe'))) {
  throw "找不到产物: $release\fltrae_relay.exe"
}

# ---------- 4. 组装 ----------
Step '4/6 组装发布目录'
if (Test-Path $dist) { Remove-Item $dist -Recurse -Force }
New-Item -ItemType Directory -Force -Path $dist | Out-Null

# 只复制运行时必需文件（不含 config.json / accounts / logs / usage 等用户数据）
$keep = @('fltrae_relay.exe', 'flutter_windows.dll', 'native_assets.json')
foreach ($f in $keep) {
  $src = Join-Path $release $f
  if (Test-Path $src) { Copy-Item $src (Join-Path $dist $f) }
  else { Write-Host "缺失: $f" -ForegroundColor Yellow }
}
Copy-Item (Join-Path $release 'data') (Join-Path $dist 'data') -Recurse

$exe = Join-Path $dist 'fltrae_relay.exe'
$size = [math]::Round((Get-Item $exe).Length / 1KB, 1)
Write-Host "主程序: $size KB"
Write-Host "data\app.so: $([math]::Round((Get-Item (Join-Path $dist 'data\app.so')).Length / 1MB, 2)) MB"

# ---------- 5. portable zip ----------
Step '5/6 打 portable zip'
$zip = Join-Path $stage "FlTraeRelay-v$Version-portable-win-x64.zip"
if (Test-Path $zip) { Remove-Item $zip -Force }
Compress-Archive -Path $dist -DestinationPath $zip -CompressionLevel Optimal
$zipMb = [math]::Round((Get-Item $zip).Length / 1MB, 2)
Write-Host "portable: $zipMb MB -> $(Split-Path $zip -Leaf)"

# ---------- 6. 安装包 ----------
if ($SkipInstaller) {
  Write-Host "`n跳过安装包" -ForegroundColor Yellow
} else {
  Step '6/6 生成安装包'
  $isccCandidates = @(
    'D:\DevEnv\InnoSetup\ISCC.exe',
    'C:\Users\Admin\AppData\Local\Programs\Inno Setup 6\ISCC.exe',
    'C:\Program Files (x86)\Inno Setup 6\ISCC.exe',
    'C:\Program Files\Inno Setup 6\ISCC.exe',
    'C:\Program Files (x86)\Inno Setup 7\ISCC.exe',
    'C:\Program Files\Inno Setup 7\ISCC.exe'
  )
  $iscc = $isccCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
  if (-not $iscc) {
    $found = Get-ChildItem 'C:\Program Files*' -Recurse -Filter 'ISCC.exe' -ErrorAction SilentlyContinue |
      Select-Object -First 1 -ExpandProperty FullName
    $iscc = $found
  }
  if (-not $iscc) {
    throw '找不到 ISCC.exe。请安装 Inno Setup 6：winget install JRSoftware.InnoSetup'
  }
  Write-Host "ISCC: $iscc"
  Push-Location $stage
  try {
    & $iscc 'installer.iss'
    if ($LASTEXITCODE -ne 0) { throw "ISCC 失败（退出码 $LASTEXITCODE）" }
  } finally { Pop-Location }
  $setup = Join-Path $stage "FlTraeRelay-v$Version-setup-win-x64.exe"
  if (Test-Path $setup) {
    Write-Host "安装包: $([math]::Round((Get-Item $setup).Length / 1MB, 2)) MB -> $(Split-Path $setup -Leaf)"
  }
}

Write-Host "`n完成。产物在 dist_stage\" -ForegroundColor Green
Get-ChildItem $stage -Filter "FlTraeRelay-v$Version-*" | Select-Object Name, @{n='MB';e={[math]::Round($_.Length/1MB,2)}} | Format-Table -AutoSize
