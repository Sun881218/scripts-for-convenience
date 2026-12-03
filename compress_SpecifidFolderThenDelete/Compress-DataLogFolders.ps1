<#
.SYNOPSIS
    扫描并批量压缩名称为 "Data Log" 的文件夹（WPF 图形界面）。

.DESCRIPTION
    1. 在 -RootPath（默认为脚本所在目录）下递归 3 层（一/二/三级文件夹）查找名称为 Data Log 的文件夹。
    2. WPF 界面列出全部结果，默认全部勾选，可手动调整。
    3. 点击“执行”后依次对勾选项：压缩为同名压缩包 -> 完整性验证 -> 验证通过后删除源文件夹。
    4. 每个文件夹在界面中独立显示状态与进度条；“取消”可随时中止当前压缩/验证/删除操作。
    5. 验证模式（-VerifyMode）：
         A = 7z t 完整性测试 + 文件数量 / 解压总大小 / 相对路径清单比对（默认，快速）
         B = 方案 A + 逐文件 CRC32 比对（严格，无需额外磁盘空间）
         C = 解压到临时目录 + 逐文件 SHA256 全量比对（最严格，最慢，需要临时空间）
       只有验证通过的文件夹才会被删除；验证失败、压缩失败或取消时源数据一律保留。

.PARAMETER RootPath
    扫描根目录，默认为脚本所在目录。

.PARAMETER ArchiveFormat
    压缩包格式：7z（默认）或 zip。

.PARAMETER VerifyMode
    完整性验证方案：A / B / C，默认 A。

.PARAMETER CompressionLevel
    7z 压缩级别 0-9，默认 5。

.PARAMETER DryRun
    演练模式：只扫描和演示流程，不实际压缩、验证或删除。

.PARAMETER Overwrite
    同名压缩包已存在时覆盖重建；默认跳过该项。

.PARAMETER SelfTest
    无界面自测模式（控制台执行完整流水线，便于自动化验证）。

.PARAMETER CancelAfterSeconds
    仅配合 -SelfTest 使用：N 秒后自动触发取消，用于验证取消逻辑。

.NOTES
    依赖：7-Zip（7z.exe），脚本会自动在常见安装路径中探测。
    日志：<RootPath>\logs\DataLogCompress_<时间戳>.log
#>
[CmdletBinding()]
param(
    [string]$RootPath,

    [ValidateSet('7z', 'zip')]
    [string]$ArchiveFormat = '7z',

    [ValidateSet('A', 'B', 'C')]
    [string]$VerifyMode = 'A',

    [ValidateRange(0, 9)]
    [int]$CompressionLevel = 5,

    [switch]$DryRun,
    [switch]$Overwrite,
    [switch]$SelfTest,
    [int]$CancelAfterSeconds = 0
)

# 加载 WPF 程序集
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml


# ----------------------------------------------------------------------------
# C# 辅助类型：
#   DataLogItem    GUI 数据行（实现 INotifyPropertyChanged，后台线程可直接更新）
#   JobToken       取消标志（volatile，供 C# 进程轮询并 Kill）
#   ProcessResult  7z 进程执行结果
#   ProcessRunner  托管 7z 进程：实时解析百分比进度、收编输出、响应取消
#   Crc32Helper    逐文件 CRC32（与 7z 清单中的 CRC 格式一致，8 位大写十六进制）
# ----------------------------------------------------------------------------
$csharpSource = @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.RegularExpressions;

namespace DlogTool
{
    public class DataLogItem : INotifyPropertyChanged
    {
        private bool _selected;
        private int _progress;
        private string _status = "等待中";
        private string _detail = "";

        public int Index { get; set; }
        public string Path { get; set; }
        public string DisplayPath { get; set; }
        public long SizeBytes { get; set; }
        public string SizeText { get; set; }
        public int FileCount { get; set; }

        public bool Selected
        {
            get { return _selected; }
            set { _selected = value; OnPropertyChanged(); }
        }

        public int Progress
        {
            get { return _progress; }
            set { _progress = value; OnPropertyChanged(); }
        }

        public string Status
        {
            get { return _status; }
            set { _status = value; OnPropertyChanged(); }
        }

        public string Detail
        {
            get { return _detail; }
            set { _detail = value; OnPropertyChanged(); }
        }

        public event PropertyChangedEventHandler PropertyChanged;
        protected void OnPropertyChanged([CallerMemberName] string name = null)
        {
            var handler = PropertyChanged;
            if (handler != null) handler(this, new PropertyChangedEventArgs(name));
        }
    }

    public class JobToken
    {
        public volatile bool Cancel;
    }

    public class ProcessResult
    {
        public int ExitCode;
        public string Output = "";
        public string Error = "";
        public bool Killed;
    }
}
'@


# 02 分片的 $csharpSource 以命名空间闭合 "}" 结尾；
# 在 here-string 之外去掉该闭合，再追加 ProcessRunner / Crc32Helper，使所有类同属一次编译。
$csharpSource = $csharpSource.TrimEnd()
$csharpSource = $csharpSource.Substring(0, $csharpSource.Length - 1)

$csharpSource += @'

    public static class ProcessRunner
    {
        public static ProcessResult Run(string fileName, string arguments, string workDir,
                                        DataLogItem item, JobToken token, bool trackProgress)
        {
            var psi = new ProcessStartInfo
            {
                FileName = fileName,
                Arguments = arguments,
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
                StandardOutputEncoding = Encoding.UTF8,
                StandardErrorEncoding = Encoding.UTF8
            };
            if (!string.IsNullOrEmpty(workDir)) psi.WorkingDirectory = workDir;

            var process = new Process { StartInfo = psi, EnableRaisingEvents = true };
            var outBuilder = new StringBuilder();
            var errBuilder = new StringBuilder();
            int lastPercent = -1;
            bool killed = false;

            process.OutputDataReceived += delegate(object s, DataReceivedEventArgs e)
            {
                if (e.Data == null) return;
                outBuilder.AppendLine(e.Data);
                if (trackProgress && item != null)
                {
                    var match = Regex.Match(e.Data, @"(?<!\d)(\d{1,3})%");
                    if (match.Success)
                    {
                        int value;
                        if (int.TryParse(match.Groups[1].Value, out value)
                            && value >= 0 && value <= 100 && value != lastPercent)
                        {
                            lastPercent = value;
                            item.Progress = value;
                        }
                    }
                }
            };
            process.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e)
            {
                if (e.Data != null) errBuilder.AppendLine(e.Data);
            };

            process.Start();
            process.BeginOutputReadLine();
            process.BeginErrorReadLine();

            while (!process.HasExited)
            {
                if (token != null && token.Cancel && !killed)
                {
                    try { process.Kill(); killed = true; }
                    catch { }
                }
                process.WaitForExit(200);
            }
            process.WaitForExit();

            var result = new ProcessResult
            {
                ExitCode = process.ExitCode,
                Output = outBuilder.ToString(),
                Error = errBuilder.ToString(),
                Killed = killed
            };
            process.Close();
            return result;
        }
    }

    public static class Crc32Helper
    {
        private static readonly uint[] Table = BuildTable();

        private static uint[] BuildTable()
        {
            var table = new uint[256];
            for (uint i = 0; i < 256; i++)
            {
                uint c = i;
                for (int k = 0; k < 8; k++)
                    c = ((c & 1) != 0) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
                table[i] = c;
            }
            return table;
        }

        public static string ComputeFile(string path)
        {
            uint crc = 0xFFFFFFFFu;
            using (var fs = File.OpenRead(path))
            {
                byte[] buffer = new byte[65536];
                int read;
                while ((read = fs.Read(buffer, 0, buffer.Length)) > 0)
                {
                    for (int i = 0; i < read; i++)
                        crc = Table[(crc ^ buffer[i]) & 0xFFu] ^ (crc >> 8);
                }
            }
            return (crc ^ 0xFFFFFFFFu).ToString("X8");
        }
    }
}
'@

if (-not ('DlogTool.DataLogItem' -as [type])) {
    Add-Type -TypeDefinition $csharpSource -Language CSharp
}


# ----------------------------------------------------------------------------
# 全局变量与工具函数
# ----------------------------------------------------------------------------
$script:LogFile = $null
$script:SevenZip = $null

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($script:LogFile) {
        try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
    }
    switch ($Level) {
        'WARN' { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        default { Write-Host $line -ForegroundColor Gray }
    }
}

function Find-SevenZip {
    $cmd = Get-Command 7z.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        'C:\Program Files\7-Zip\7z.exe',
        'C:\Program Files (x86)\7-Zip\7z.exe',
        "$env:LOCALAPPDATA\Programs\7-Zip\7z.exe"
    )
    foreach ($p in $candidates) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N2} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Get-DataLogFolders {
    param([string]$Root)
    # -Depth 2 => 一级(深度0)、二级(深度1)、三级(深度2)
    Get-ChildItem -LiteralPath $Root -Directory -Recurse -Depth 2 -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ieq 'Data Log' } |
        Sort-Object FullName
}

function New-DataLogItem {
    param([System.IO.DirectoryInfo]$Dir, [int]$Index)
    $files = @(Get-ChildItem -LiteralPath $Dir.FullName -Recurse -File -Force -ErrorAction SilentlyContinue)
    $sum = ($files | Measure-Object -Property Length -Sum).Sum
    if ($null -eq $sum) { $sum = 0 }
    $item = New-Object DlogTool.DataLogItem
    $item.Index = $Index
    $item.Path = $Dir.FullName
    $item.DisplayPath = $Dir.FullName
    $item.SizeBytes = [long]$sum
    $item.SizeText = Format-Size ([long]$sum)
    $item.FileCount = $files.Count
    $item.Selected = $true
    $item.Progress = 0
    $item.Status = '等待中'
    $item.Detail = ''
    return $item
}

# 7z 命令行参数中含空格的路径需加双引号
function Quote([string]$p) { '"' + $p + '"' }


# ----------------------------------------------------------------------------
# 压缩包清单解析（7z l -slt，技术列表格式）
# 返回哈希表：相对路径(/) => @{ Size=[long]; Crc=[string]或$null }
# ----------------------------------------------------------------------------
function Get-ArchiveEntries {
    param([string]$ArchivePath)

    $argList = 'l -slt -- ' + (Quote $ArchivePath)
    $r = [DlogTool.ProcessRunner]::Run($script:SevenZip, $argList, $null, $null, $null, $false)
    if ($r.ExitCode -ne 0) {
        throw "读取压缩包清单失败（退出码 $($r.ExitCode)）：$($r.Error)$($r.Output)"
    }

    $entries = @{}
    $current = $null
    foreach ($raw in ($r.Output -split "`r?`n")) {
        $line = $raw.TrimEnd()
        if ($line -eq '') {
            if ($null -ne $current -and $current.ContainsKey('Path')) {
                $entries[$current['Path']] = $current
            }
            $current = $null
            continue
        }
        if ($null -eq $current) { $current = @{} }
        $idx = $line.IndexOf('=')
        if ($idx -gt 0) {
            $key = $line.Substring(0, $idx).Trim()
            $val = $line.Substring($idx + 1).Trim()
            switch ($key) {
                'Path' { $current['Path'] = ($val -replace '\\', '/') }
                'Size' {
                    $long = 0L
                    if ([long]::TryParse($val, [ref]$long)) { $current['Size'] = $long }
                }
                'CRC' {
                    if ($val -and $val -ne '') { $current['Crc'] = $val.ToUpperInvariant() }
                }
                'Folder' { $current['Folder'] = $val }
                'Attributes' { $current['Attributes'] = $val }
            }
        }
    }
    if ($null -ne $current -and $current.ContainsKey('Path')) {
        $entries[$current['Path']] = $current
    }
    return $entries
}

# ----------------------------------------------------------------------------
# 压缩：在源文件夹同级生成同名压缩包
# ----------------------------------------------------------------------------
function Invoke-Compress {
    param(
        [DlogTool.DataLogItem]$Item,
        [DlogTool.JobToken]$Token
    )

    $dir = $Item.Path
    # PS 5.1 的 Split-Path 中 -LiteralPath 与 -Parent/-Leaf 分属不同参数集，不能同用，改用 .NET
    $parent = [System.IO.Path]::GetDirectoryName($dir)
    $leaf = [System.IO.Path]::GetFileName($dir)
    $archive = Join-Path $parent ("$leaf.$ArchiveFormat")

    if (Test-Path -LiteralPath $archive) {
        if ($Overwrite) {
            Remove-Item -LiteralPath $archive -Force -ErrorAction Stop
            Write-Log "已存在同名压缩包，覆盖重建：$archive" 'WARN'
        }
        else {
            throw "同名压缩包已存在（如需覆盖请使用 -Overwrite）：$archive"
        }
    }

    # a=添加压缩；-bsp1 进度输出到 stdout；-mx 级别；-mmt 多线程；-- 终止选项解析
    $argList = 'a -t{0} -mx={1} -mmt=on -bsp1 -y -- {2} {3}' -f `
        $ArchiveFormat, $CompressionLevel, (Quote $archive), (Quote $dir)

    Write-Log "开始压缩：$dir -> $archive"
    $r = [DlogTool.ProcessRunner]::Run($script:SevenZip, $argList, $parent, $Item, $Token, $true)

    if ($r.Killed -or $Token.Cancel) {
        if (Test-Path -LiteralPath $archive) {
            Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
        }
        throw '用户取消，压缩已中止（残留压缩包已清理）'
    }
    if ($r.ExitCode -ne 0) {
        if (Test-Path -LiteralPath $archive) {
            Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
        }
        throw "压缩失败（退出码 $($r.ExitCode)）：$($r.Error)$($r.Output)"
    }
    if (-not (Test-Path -LiteralPath $archive)) {
        throw '压缩命令返回成功但未找到压缩包文件'
    }
    Write-Log "压缩完成：$archive"
    return $archive
}


# ----------------------------------------------------------------------------
# 验证模式 A：7z t 完整性测试 + 文件数量 / 解压总大小 / 相对路径清单比对
# ----------------------------------------------------------------------------
function Test-VerifyA {
    param(
        [DlogTool.DataLogItem]$Item,
        [string]$Archive,
        [DlogTool.JobToken]$Token
    )

    # 1) 7z t：校验压缩包头与每个文件的 CRC，退出码必须为 0
    $argList = 't -- ' + (Quote $Archive)
    $r = [DlogTool.ProcessRunner]::Run($script:SevenZip, $argList, $null, $Item, $Token, $true)
    if ($r.Killed -or $Token.Cancel) { throw '用户取消，验证已中止' }
    if ($r.ExitCode -ne 0) {
        throw "7z 完整性测试失败（退出码 $($r.ExitCode)）：$($r.Error)$($r.Output)"
    }

    # 2) 清单与源文件夹比对（-slt 中文件条目 Attributes 含 A 且不含 D；目录条目含 D 或缺省该字段）
    $rawEntries = Get-ArchiveEntries -ArchivePath $Archive
    $fileEntries = @($rawEntries.Values | Where-Object {
        $_.ContainsKey('Attributes') -and ($_.Attributes -notlike '*D*')
    })

    # 压缩时把整个 "Data Log" 文件夹打入包内，条目带顶层目录前缀，比对前剥掉该前缀
    $topPrefix = ([System.IO.Path]::GetFileName($Item.Path) -replace '\\', '/') + '/'
    $entries = @{}
    foreach ($e in $fileEntries) {
        $key = $e.Path
        if ($key.StartsWith($topPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $key = $key.Substring($topPrefix.Length)
        }
        $entries[$key] = $e
    }

    $srcFiles = @(Get-ChildItem -LiteralPath $Item.Path -Recurse -File -Force -ErrorAction Stop)
    $srcRel = @{}
    [long]$srcTotal = 0
    foreach ($f in $srcFiles) {
        $rel = $f.FullName.Substring($Item.Path.Length).TrimStart('\', '/') -replace '\\', '/'
        $srcRel[$rel] = $f.Length
        $srcTotal += $f.Length
    }

    [long]$arcTotal = 0
    foreach ($e in $fileEntries) { $arcTotal += [long]$e.Size }

    if ($fileEntries.Count -ne $srcFiles.Count) {
        throw "文件数量不一致：源 $($srcFiles.Count) 个，压缩包 $($fileEntries.Count) 个"
    }
    if ($arcTotal -ne $srcTotal) {
        throw "解压总大小不一致：源 $srcTotal 字节，压缩包 $arcTotal 字节"
    }
    foreach ($rel in $srcRel.Keys) {
        if (-not $entries.ContainsKey($rel)) {
            throw "压缩包缺少文件：$rel"
        }
        if ([long]$entries[$rel].Size -ne [long]$srcRel[$rel]) {
            throw "文件大小不一致：$rel"
        }
    }
    # 暴露归一化后的映射，供方案 B 复用
    $script:LastArchiveMap = $entries
    Write-Log ("方案A验证通过：{0} 个文件，{1}" -f $srcFiles.Count, (Format-Size $srcTotal))
    return $true
}

# ----------------------------------------------------------------------------
# 验证模式 B：方案 A + 逐文件 CRC32 比对（源文件 CRC 与清单 CRC 对比）
# ----------------------------------------------------------------------------
function Test-VerifyB {
    param(
        [DlogTool.DataLogItem]$Item,
        [string]$Archive,
        [DlogTool.JobToken]$Token
    )

    Test-VerifyA -Item $Item -Archive $Archive -Token $Token | Out-Null

    # 复用方案 A 已归一化（剥掉顶层目录前缀）的条目映射
    $entries = $script:LastArchiveMap
    $srcFiles = @(Get-ChildItem -LiteralPath $Item.Path -Recurse -File -Force -ErrorAction Stop)
    $total = $srcFiles.Count
    $i = 0
    foreach ($f in $srcFiles) {
        if ($Token.Cancel) { throw '用户取消，验证已中止' }
        $i++
        $Item.Progress = [int](($i / $total) * 100)
        $rel = $f.FullName.Substring($Item.Path.Length).TrimStart('\', '/') -replace '\\', '/'
        if (-not $entries.ContainsKey($rel)) { throw "压缩包缺少文件：$rel" }
        $arcCrc = $entries[$rel].Crc
        if (-not $arcCrc) { throw "压缩包条目无 CRC 信息，无法比对：$rel" }
        $srcCrc = [DlogTool.Crc32Helper]::ComputeFile($f.FullName)
        if ($srcCrc -ne $arcCrc) {
            throw "CRC32 不一致：$rel（源 $srcCrc / 包 $arcCrc）"
        }
    }
    Write-Log "方案B验证通过：$total 个文件 CRC32 全部一致"
    return $true
}

# ----------------------------------------------------------------------------
# 验证模式 C：解压到临时目录 + 逐文件 SHA256 全量比对
# ----------------------------------------------------------------------------
function Test-VerifyC {
    param(
        [DlogTool.DataLogItem]$Item,
        [string]$Archive,
        [DlogTool.JobToken]$Token
    )

    $tempRoot = Join-Path $env:TEMP ('DataLogVerify_' + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
        $argList = 'x -y -o{0} -- {1}' -f (Quote $tempRoot), (Quote $Archive)
        $r = [DlogTool.ProcessRunner]::Run($script:SevenZip, $argList, $null, $Item, $Token, $true)
        if ($r.Killed -or $Token.Cancel) { throw '用户取消，验证已中止' }
        if ($r.ExitCode -ne 0) {
            throw "解压验证失败（退出码 $($r.ExitCode)）：$($r.Error)$($r.Output)"
        }

        # 7z 解压含顶层目录的压缩包时会还原该目录
        $extractedRoot = Join-Path $tempRoot ([System.IO.Path]::GetFileName($Item.Path))
        if (-not (Test-Path -LiteralPath $extractedRoot)) { $extractedRoot = $tempRoot }

        $srcFiles = @(Get-ChildItem -LiteralPath $Item.Path -Recurse -File -Force)
        $extFiles = @(Get-ChildItem -LiteralPath $extractedRoot -Recurse -File -Force)
        if ($srcFiles.Count -ne $extFiles.Count) {
            throw "解压后文件数量不一致：源 $($srcFiles.Count) 个，解压 $($extFiles.Count) 个"
        }

        $extMap = @{}
        foreach ($f in $extFiles) {
            $rel = $f.FullName.Substring($extractedRoot.Length).TrimStart('\', '/') -replace '\\', '/'
            $extMap[$rel] = $f.FullName
        }

        $total = $srcFiles.Count
        $i = 0
        foreach ($f in $srcFiles) {
            if ($Token.Cancel) { throw '用户取消，验证已中止' }
            $i++
            $Item.Progress = [int](($i / $total) * 100)
            $rel = $f.FullName.Substring($Item.Path.Length).TrimStart('\', '/') -replace '\\', '/'
            if (-not $extMap.ContainsKey($rel)) { throw "解压结果缺少文件：$rel" }
            $h1 = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
            $h2 = (Get-FileHash -LiteralPath $extMap[$rel] -Algorithm SHA256).Hash
            if ($h1 -ne $h2) { throw "SHA256 不一致：$rel" }
        }
        Write-Log "方案C验证通过：$total 个文件 SHA256 全部一致"
        return $true
    }
    finally {
        if (Test-Path -LiteralPath $tempRoot) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}


# ----------------------------------------------------------------------------
# 删除源文件夹：先逐文件删除（按文件数推进进度），再清理空子目录与文件夹本身
# ----------------------------------------------------------------------------
function Remove-SourceFolder {
    param(
        [DlogTool.DataLogItem]$Item,
        [DlogTool.JobToken]$Token
    )

    $dir = $Item.Path
    $files = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Force -ErrorAction Stop)
    $total = $files.Count
    if ($total -eq 0) { $total = 1 }
    $done = 0

    foreach ($f in $files) {
        if ($Token.Cancel) {
            throw '用户取消，删除已中止（未删部分已保留）'
        }
        Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
        $done++
        $Item.Progress = [int](($done / $total) * 100)
    }

    # 自下而上删除空子目录
    $subDirs = @(Get-ChildItem -LiteralPath $dir -Recurse -Directory -Force -ErrorAction SilentlyContinue |
        Sort-Object { $_.FullName.Length } -Descending)
    foreach ($d in $subDirs) {
        if ($Token.Cancel) { throw '用户取消，删除已中止（未删部分已保留）' }
        Remove-Item -LiteralPath $d.FullName -Force -Recurse -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $dir -Force -Recurse -ErrorAction Stop

    if (Test-Path -LiteralPath $dir) {
        throw '删除命令已执行但文件夹仍然存在（可能被占用）'
    }
    Write-Log "源文件夹已删除：$dir"
}

# ----------------------------------------------------------------------------
# 单个 Data Log 文件夹的完整流水线：压缩 -> 验证 -> 删除
# 返回 'Deleted' / 'Skipped' / 'Failed' / 'Cancelled'
# ----------------------------------------------------------------------------
function Invoke-OneItem {
    param(
        [DlogTool.DataLogItem]$Item,
        [DlogTool.JobToken]$Token
    )

    $Item.Progress = 0
    $Item.Status = '压缩中'
    $Item.Detail = '正在创建压缩包...'
    Write-Log "==== 处理：$($Item.Path) ===="

    try {
        if ($DryRun) {
            $Item.Status = '演练跳过'
            $Item.Detail = 'DryRun：未执行压缩/删除'
            $Item.Progress = 100
            Write-Log 'DryRun 模式，跳过实际操作' 'WARN'
            return 'Skipped'
        }

        $archive = Invoke-Compress -Item $Item -Token $Token
        if ($Token.Cancel) {
            # 压缩恰好在取消生效前完成：该包未经完整验证，按取消处理并清理，源数据保留
            if ($archive -and (Test-Path -LiteralPath $archive)) {
                Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
                Write-Log "取消生效，删除未完成验证的压缩包：$archive" 'WARN'
            }
            throw '用户取消，压缩包未经验证已清理，源文件夹保留'
        }

        $Item.Progress = 0
        $Item.Status = "验证中(方案$VerifyMode)"
        $Item.Detail = '正在校验压缩包完整性...'
        switch ($VerifyMode) {
            'A' { Test-VerifyA -Item $Item -Archive $archive -Token $Token | Out-Null }
            'B' { Test-VerifyB -Item $Item -Archive $archive -Token $Token | Out-Null }
            'C' { Test-VerifyC -Item $Item -Archive $archive -Token $Token | Out-Null }
        }
        if ($Token.Cancel) {
            # 压缩包已通过验证，保留压缩包与源文件夹，仅跳过删除
            throw "用户取消，已跳过删除（压缩包已验证并保留：$archive）"
        }

        $Item.Progress = 0
        $Item.Status = '删除中'
        $Item.Detail = '验证通过，正在删除源文件夹...'
        Remove-SourceFolder -Item $Item -Token $Token

        $Item.Progress = 100
        $Item.Status = '已完成'
        $Item.Detail = "压缩包：$archive"
        return 'Deleted'
    }
    catch {
        $msg = $_.Exception.Message
        if ($Token.Cancel) {
            $Item.Status = '已取消'
            $Item.Detail = $msg
            Write-Log "已取消：$($Item.Path) - $msg" 'WARN'
            return 'Cancelled'
        }
        $Item.Status = '失败'
        $Item.Detail = $msg
        Write-Log "处理失败：$($Item.Path) - $msg" 'ERROR'
        return 'Failed'
    }
}


# ----------------------------------------------------------------------------
# 无界面自测：控制台执行完整流水线（-SelfTest），可选 -CancelAfterSeconds
# ----------------------------------------------------------------------------
function Invoke-SelfTest {
    param([System.Collections.ObjectModel.ObservableCollection[DlogTool.DataLogItem]]$Items)

    $token = New-Object DlogTool.JobToken
    if ($CancelAfterSeconds -gt 0) {
        $timer = New-Object System.Timers.Timer
        $timer.Interval = $CancelAfterSeconds * 1000
        $timer.AutoReset = $false
        $null = Register-ObjectEvent -InputObject $timer -EventName Elapsed -Action {
            $Event.MessageData.Cancel = $true
        } -MessageData $token
        $timer.Start()
    }

    $results = @()
    foreach ($it in $Items) {
        if (-not $it.Selected) { continue }
        Write-Host ("`n--- [{0}] {1} ({2}, {3} 个文件) ---" -f $it.Index, $it.Path, $it.SizeText, $it.FileCount) -ForegroundColor Cyan
        $r = Invoke-OneItem -Item $it -Token $token
        Write-Host ("    状态: {0} | 进度: {1}% | {2}" -f $it.Status, $it.Progress, $it.Detail) -ForegroundColor Yellow
        $results += [pscustomobject]@{ Path = $it.Path; Result = $r; Status = $it.Status; Detail = $it.Detail }
        if ($token.Cancel) {
            Write-Host '>>> 取消标志已置位，停止后续项目' -ForegroundColor Magenta
            break
        }
    }
    Write-Host "`n========== 自测结果汇总 ==========" -ForegroundColor Green
    $results | Format-Table -AutoSize
    return $results
}


# ----------------------------------------------------------------------------
# WPF 界面
# ----------------------------------------------------------------------------
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Data Log 文件夹批量压缩工具" Height="600" Width="980"
        WindowStartupLocation="CenterScreen" FontFamily="Microsoft YaHei UI" FontSize="13">
    <DockPanel Margin="10">
        <Border DockPanel.Dock="Top" Padding="8" Background="#FFF3F6FB" CornerRadius="4" Margin="0,0,0,8">
            <StackPanel>
                <TextBlock x:Name="TxtRoot" TextWrapping="Wrap" Foreground="#FF1F4E79"/>
                <StackPanel Orientation="Horizontal" Margin="0,6,0,0">
                    <TextBlock x:Name="TxtConfig" Foreground="#FF555555" VerticalAlignment="Center"/>
                    <Button x:Name="BtnRescan" Content="重新扫描" Width="90" Height="28" Margin="16,0,0,0"/>
                </StackPanel>
            </StackPanel>
        </Border>

        <Border DockPanel.Dock="Bottom" Padding="0,8,0,0">
            <StackPanel>
                <Grid Margin="0,0,0,8">
                    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                        <ProgressBar x:Name="OverallBar" Width="360" Height="18" Minimum="0" Maximum="100" Value="0"/>
                        <TextBlock x:Name="TxtOverall" Margin="10,0,0,0" VerticalAlignment="Center" Text="就绪"/>
                    </StackPanel>
                    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
                        <Button x:Name="BtnExecute" Content="执行" Width="110" Height="34" Margin="0,0,12,0"/>
                        <Button x:Name="BtnCancel" Content="取消" Width="110" Height="34" IsEnabled="False"/>
                    </StackPanel>
                </Grid>
            </StackPanel>
        </Border>

        <DataGrid x:Name="Grid" AutoGenerateColumns="False" CanUserAddRows="False"
                  CanUserDeleteRows="False" CanUserResizeRows="False"
                  GridLinesVisibility="Horizontal" HeadersVisibility="Column"
                  IsReadOnly="False" SelectionMode="Single"
                  ItemsSource="{Binding}" RowHeight="34" VerticalScrollBarVisibility="Auto">
            <DataGrid.Columns>
                <DataGridCheckBoxColumn Header="选择" Binding="{Binding Selected, UpdateSourceTrigger=PropertyChanged}" Width="50"/>
                <DataGridTextColumn Header="#" Binding="{Binding Index}" Width="40" IsReadOnly="True"/>
                <DataGridTextColumn Header="Data Log 文件夹路径" Binding="{Binding DisplayPath}" Width="*" IsReadOnly="True"/>
                <DataGridTextColumn Header="大小" Binding="{Binding SizeText}" Width="90" IsReadOnly="True"/>
                <DataGridTextColumn Header="文件数" Binding="{Binding FileCount}" Width="70" IsReadOnly="True"/>
                <DataGridTextColumn Header="状态" Binding="{Binding Status}" Width="110" IsReadOnly="True"/>
                <DataGridTemplateColumn Header="进度" Width="150">
                    <DataGridTemplateColumn.CellTemplate>
                        <DataTemplate>
                            <ProgressBar Minimum="0" Maximum="100" Value="{Binding Progress}" Height="16" Margin="4"/>
                        </DataTemplate>
                    </DataGridTemplateColumn.CellTemplate>
                </DataGridTemplateColumn>
                <DataGridTextColumn Header="详情" Binding="{Binding Detail}" Width="220" IsReadOnly="True"/>
            </DataGrid.Columns>
        </DataGrid>
    </DockPanel>
</Window>
'@


function Show-Gui {
    param([System.Collections.ObjectModel.ObservableCollection[DlogTool.DataLogItem]]$Items)

    $reader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
    $window = [Windows.Markup.XamlReader]::Load($reader)

    $grid       = $window.FindName('Grid')
    $btnExecute = $window.FindName('BtnExecute')
    $btnCancel  = $window.FindName('BtnCancel')
    $btnRescan  = $window.FindName('BtnRescan')
    $overallBar = $window.FindName('OverallBar')
    $txtOverall = $window.FindName('TxtOverall')
    $txtRoot    = $window.FindName('TxtRoot')
    $txtConfig  = $window.FindName('TxtConfig')

    $txtRoot.Text = "扫描根目录：$RootPath"
    $cfg = "格式：.$ArchiveFormat    验证：方案$VerifyMode    压缩级别：$CompressionLevel"
    if ($DryRun) { $cfg += '    [DryRun 演练]' }
    $txtConfig.Text = $cfg
    $grid.DataContext = $Items

    $token = New-Object DlogTool.JobToken
    $running = $false

    # 重新扫描：重建数据集合（运行中禁止）
    $btnRescan.Add_Click({
        if ($running) { return }
        $dirs = @(Get-DataLogFolders -Root $RootPath)
        $Items.Clear()
        $i = 0
        foreach ($d in $dirs) {
            $i++
            $Items.Add((New-DataLogItem -Dir $d -Index $i))
        }
        $txtOverall.Text = "已扫描到 $($Items.Count) 个 Data Log 文件夹"
        $overallBar.Value = 0
        Write-Log "重新扫描完成，发现 $($Items.Count) 个 Data Log 文件夹"
    })

    # 取消：置标志，C# 进程轮询后 Kill；删除阶段在当前文件删完后停止
    $btnCancel.Add_Click({
        if (-not $running) { return }
        $token.Cancel = $true
        $btnCancel.IsEnabled = $false
        $txtOverall.Text = '正在取消，请稍候...'
        Write-Log '用户点击取消，等待当前操作中止...' 'WARN'
    })

    # 执行：后台 runspace 串行处理，UI 经 Dispatcher 更新
    $btnExecute.Add_Click({
        if ($running) { return }
        $selected = @($Items | Where-Object Selected)
        if ($selected.Count -eq 0) {
            [System.Windows.MessageBox]::Show($window, '没有勾选任何 Data Log 文件夹。', '提示', 'OK', 'Information') | Out-Null
            return
        }

        $running = $true
        $token.Cancel = $false
        $btnExecute.IsEnabled = $false
        $btnRescan.IsEnabled = $false
        $btnCancel.IsEnabled = $true
        $grid.IsEnabled = $false
        $overallBar.Value = 0

        $sync = [hashtable]::Synchronized(@{
            Items   = $Items
            Token   = $token
            Window  = $window
            Bar     = $overallBar
            Label   = $txtOverall
            DryRun  = [bool]$DryRun
            LogFile = $script:LogFile
        })

        $runspace = [runspacefactory]::CreateRunspace()
        $runspace.ApartmentState = 'STA'
        $runspace.ThreadOptions = 'ReuseThread'
        $runspace.Open()
        $runspace.SessionStateProxy.SetVariable('Sync', $sync)
        $runspace.SessionStateProxy.SetVariable('SevenZipPath', $script:SevenZip)
        $runspace.SessionStateProxy.SetVariable('ArchiveFormat', $ArchiveFormat)
        $runspace.SessionStateProxy.SetVariable('VerifyMode', $VerifyMode)
        $runspace.SessionStateProxy.SetVariable('CompressionLevel', $CompressionLevel)
        $runspace.SessionStateProxy.SetVariable('OverwriteFlag', [bool]$Overwrite)

        # 后台 runspace 默认看不到本 runspace 的函数，需把全部函数定义注入进去
        $functionDefs = New-Object System.Text.StringBuilder
        foreach ($name in (Get-ChildItem Function:)) {
            [void]$functionDefs.AppendLine(('function {0} {{ {1} }}' -f $name.Name, $name.Definition))
        }

        # 后台脚本：先载入函数定义，再执行流水线（C# 类型同进程内直接可见）
        $worker = [PowerShell]::Create()
        $worker.Runspace = $runspace
        $null = $worker.AddScript($functionDefs.ToString())
        $null = $worker.AddScript({
            $script:SevenZip = $SevenZipPath
            $script:LogFile = $Sync.LogFile
            $ArchiveFormat = $ArchiveFormat
            $VerifyMode = $VerifyMode
            $CompressionLevel = $CompressionLevel
            $Overwrite = $OverwriteFlag
            $DryRun = $Sync.DryRun

            $picked = @($Sync.Items | Where-Object Selected)
            $total = $picked.Count
            $done = 0
            $ok = 0; $fail = 0; $cancel = 0

            foreach ($it in $picked) {
                if ($Sync.Token.Cancel) { break }
                $r = Invoke-OneItem -Item $it -Token $Sync.Token
                $done++
                switch ($r) {
                    'Deleted' { $ok++ }
                    'Cancelled' { $cancel++ }
                    default { $fail++ }
                }
                $pct = [int](($done / $total) * 100)
                $Sync.Window.Dispatcher.Invoke([action]{
                    $Sync.Bar.Value = $pct
                    $Sync.Label.Text = "总体进度：$done / $total（成功 $ok，失败 $fail，取消 $cancel）"
                })
            }

            $Sync.Window.Dispatcher.Invoke([action]{
                if ($Sync.Token.Cancel) {
                    $Sync.Label.Text = "已取消：成功 $ok，失败 $fail，取消 $cancel"
                } else {
                    $Sync.Label.Text = "全部完成：成功 $ok，失败 $fail"
                }
            })
        })

        $handle = $worker.BeginInvoke()

        # 轮询后台完成状态，完成后恢复按钮
        $timer = New-Object System.Windows.Threading.DispatcherTimer
        $timer.Interval = [TimeSpan]::FromMilliseconds(300)
        $timer.Add_Tick({
            if ($handle.IsCompleted) {
                $timer.Stop()
                try { $worker.EndInvoke($handle) } catch { Write-Log $_.Exception.Message 'ERROR' }
                $runspace.Close()
                $worker.Dispose()
                $running = $false
                $btnExecute.IsEnabled = $true
                $btnRescan.IsEnabled = $true
                $btnCancel.IsEnabled = $false
                $grid.IsEnabled = $true
                Write-Log '后台处理结束'
            }
        })
        $timer.Start()
    })

    # 注意：WPF 的 Closed 事件在无订阅者时底层委托为 null，不能用 $window.Closed.Add({})
    # （会对 null 调用方法而报错）；PowerShell 订阅 .NET 事件须用 add_<Event> 方法名形式。
    $window.add_Closed({
        $token.Cancel = $true
    })

    $null = $window.ShowDialog()
}


# ----------------------------------------------------------------------------
# 程序入口
# ----------------------------------------------------------------------------
if (-not $RootPath) {
    if ($PSScriptRoot) { $RootPath = $PSScriptRoot }
    else { $RootPath = (Get-Location).Path }
}
$RootPath = [System.IO.Path]::GetFullPath($RootPath)
if (-not (Test-Path -LiteralPath $RootPath -PathType Container)) {
    [System.Windows.MessageBox]::Show("扫描根目录不存在：$RootPath", '启动失败', 'OK', 'Error') | Out-Null
    throw "扫描根目录不存在：$RootPath"
}

$logDir = Join-Path $RootPath 'logs'
if (-not (Test-Path -LiteralPath $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}
$script:LogFile = Join-Path $logDir ('DataLogCompress_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.log')

$script:SevenZip = Find-SevenZip
if (-not $script:SevenZip) {
    $msg = '未找到 7z.exe，请安装 7-Zip 或将其加入 PATH。'
    Write-Log $msg 'ERROR'
    [System.Windows.MessageBox]::Show($msg, '启动失败', 'OK', 'Error') | Out-Null
    throw $msg
}

Write-Log '============================================================'
Write-Log '启动 Data Log 压缩工具'
Write-Log "RootPath=$RootPath | Format=$ArchiveFormat | VerifyMode=$VerifyMode | Level=$CompressionLevel | DryRun=$DryRun | Overwrite=$Overwrite"
Write-Log "7z.exe = $($script:SevenZip)"

$dirs = @(Get-DataLogFolders -Root $RootPath)
Write-Log "扫描完成，发现 $($dirs.Count) 个 Data Log 文件夹"
if ($dirs.Count -eq 0) {
    $msg = "在 $RootPath 的一/二/三级文件夹中未找到名称为 Data Log 的文件夹。"
    if (-not $SelfTest) {
        [System.Windows.MessageBox]::Show($msg, '提示', 'OK', 'Information') | Out-Null
    }
    Write-Log $msg 'WARN'
}
else {
    $collection = New-Object 'System.Collections.ObjectModel.ObservableCollection[DlogTool.DataLogItem]'
    $idx = 0
    foreach ($d in $dirs) {
        $idx++
        $collection.Add((New-DataLogItem -Dir $d -Index $idx))
    }

    if ($SelfTest) {
        Invoke-SelfTest -Items $collection
    }
    else {
        Show-Gui -Items $collection
    }
}

Write-Log '程序退出'
exit 0

