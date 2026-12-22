# ==============================================================================
# MagicPrompt.ps1
# Portable Local LLM / Vision "Magic Prompt" Module for Anima Prompt Designer
# Runs hidden koboldcpp.exe from .\MagicBackend\ via OpenAI-compatible API.
# ==============================================================================

$MagicCoreSource = @"
using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Reflection;
using System.Text;
using System.Threading;

namespace PromptDesignerMagic
{
    public class MagicProcessHost
    {
        private Process _proc;
        private readonly object _lock = new object();
        private readonly Queue<string> _logs = new Queue<string>();
        private const int MaxLogs = 120;

        public bool IsRunning
        {
            get
            {
                lock (_lock)
                {
                    if (_proc == null) return false;
                    try { return !_proc.HasExited; } catch { return false; }
                }
            }
        }

        public int ExitCode
        {
            get
            {
                lock (_lock)
                {
                    if (_proc == null) return -1;
                    try { return _proc.HasExited ? _proc.ExitCode : -1; } catch { return -1; }
                }
            }
        }

        private void AppendLog(string line)
        {
            if (string.IsNullOrEmpty(line)) return;
            lock (_lock)
            {
                _logs.Enqueue(line);
                while (_logs.Count > MaxLogs) _logs.Dequeue();
            }
        }

        public void Start(string exePath, string arguments, string workingDir)
        {
            Stop();
            lock (_lock) { _logs.Clear(); }

            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = exePath;
            psi.Arguments = arguments;
            psi.WorkingDirectory = workingDir;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.StandardOutputEncoding = Encoding.UTF8;
            psi.StandardErrorEncoding = Encoding.UTF8;

            Process p = new Process();
            p.StartInfo = psi;
            p.EnableRaisingEvents = true;
            p.OutputDataReceived += delegate(object s, DataReceivedEventArgs e) { AppendLog(e.Data); };
            p.ErrorDataReceived  += delegate(object s, DataReceivedEventArgs e) { AppendLog(e.Data); };

            p.Start();
            p.BeginOutputReadLine();
            p.BeginErrorReadLine();

            lock (_lock) { _proc = p; }
        }

        public void Stop()
        {
            Process p = null;
            lock (_lock)
            {
                p = _proc;
                _proc = null;
            }
            if (p != null)
            {
                try
                {
                    if (!p.HasExited)
                    {
                        try
                        {
                            ProcessStartInfo tk = new ProcessStartInfo();
                            tk.FileName = "taskkill.exe";
                            tk.Arguments = "/F /T /PID " + p.Id;
                            tk.UseShellExecute = false;
                            tk.CreateNoWindow = true;
                            tk.WindowStyle = ProcessWindowStyle.Hidden;
                            using (Process tkp = Process.Start(tk))
                            {
                                if (tkp != null) tkp.WaitForExit(4000);
                            }
                        }
                        catch { }
                        try { if (!p.HasExited) p.Kill(); } catch { }
                        p.WaitForExit(3000);
                    }
                }
                catch { }
                try { p.Dispose(); } catch { }
            }
        }

        public string GetLogs()
        {
            lock (_lock)
            {
                if (_logs.Count == 0) return "";
                return string.Join("\r\n", _logs.ToArray());
            }
        }
    }

    public class MagicHttpWorker
    {
        private readonly object _lock = new object();
        private HttpWebRequest _activeReq;
        private bool _cancelled;

        public bool IsBusy { get; private set; }
        public bool IsDone { get; private set; }
        public bool Success { get; private set; }
        public int StatusCode { get; private set; }
        public string ResponseText { get; private set; }
        public string ErrorText { get; private set; }

        public void StartGet(string url, int timeoutMs)
        {
            BeginRequest("GET", url, null, timeoutMs);
        }

        public void StartPostJson(string url, string jsonBody, int timeoutMs)
        {
            BeginRequest("POST", url, jsonBody, timeoutMs);
        }

        private void BeginRequest(string method, string url, string jsonBody, int timeoutMs)
        {
            Cancel();
            lock (_lock)
            {
                _cancelled = false;
                IsBusy = true;
                IsDone = false;
                Success = false;
                StatusCode = 0;
                ResponseText = "";
                ErrorText = "";
            }

            ThreadPool.QueueUserWorkItem(delegate(object state)
            {
                HttpWebRequest req = null;
                try
                {
                    req = (HttpWebRequest)WebRequest.Create(url);
                    req.Method = method;
                    req.Timeout = timeoutMs;
                    req.ReadWriteTimeout = timeoutMs;
                    req.KeepAlive = false;
                    req.Proxy = null;

                    lock (_lock) { _activeReq = req; }

                    if (method == "POST" && jsonBody != null)
                    {
                        byte[] bytes = new UTF8Encoding(false).GetBytes(jsonBody);
                        req.ContentType = "application/json; charset=utf-8";
                        req.ContentLength = bytes.Length;
                        using (Stream reqStream = req.GetRequestStream())
                        {
                            reqStream.Write(bytes, 0, bytes.Length);
                        }
                    }

                    using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                    using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                    {
                        string body = sr.ReadToEnd();
                        lock (_lock)
                        {
                            StatusCode = (int)resp.StatusCode;
                            ResponseText = body;
                            Success = true;
                        }
                    }
                }
                catch (WebException wex)
                {
                    string errBody = "";
                    int code = 0;
                    try
                    {
                        HttpWebResponse errResp = wex.Response as HttpWebResponse;
                        if (errResp != null)
                        {
                            code = (int)errResp.StatusCode;
                            using (StreamReader sr = new StreamReader(errResp.GetResponseStream(), Encoding.UTF8))
                            {
                                errBody = sr.ReadToEnd();
                            }
                        }
                    }
                    catch { }

                    lock (_lock)
                    {
                        StatusCode = code;
                        ResponseText = errBody;
                        ErrorText = _cancelled ? "Request cancelled." : (string.IsNullOrEmpty(errBody) ? wex.Message : ("HTTP " + code + ": " + errBody));
                        Success = false;
                    }
                }
                catch (Exception ex)
                {
                    lock (_lock)
                    {
                        ErrorText = _cancelled ? "Request cancelled." : ex.Message;
                        Success = false;
                    }
                }
                finally
                {
                    lock (_lock)
                    {
                        _activeReq = null;
                        IsBusy = false;
                        IsDone = true;
                    }
                }
            });
        }

        public void Cancel()
        {
            HttpWebRequest req = null;
            lock (_lock)
            {
                _cancelled = true;
                req = _activeReq;
            }
            if (req != null)
            {
                try { req.Abort(); } catch { }
            }
        }
    }

    public class ValidatedTagItem
    {
        public string RawTag;
        public string CanonicalTag;
        public int Category;
        public bool IsValid;
        public string MatchType;
    }

    public class MagicTagValidator
    {
        private class EntryInfo
        {
            public string Name;
            public int Category;
            public int Count;
            public bool IsCustom;
        }

        private Dictionary<string, EntryInfo> _index = new Dictionary<string, EntryInfo>(StringComparer.OrdinalIgnoreCase);
        private HashSet<string> _builtinAnima = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        public int IndexedCount { get { return _index.Count; } }

        public void BuildIndex(object tagEngine, string[] builtinTags)
        {
            _index.Clear();
            _builtinAnima.Clear();

            if (builtinTags != null)
            {
                foreach (string b in builtinTags)
                {
                    if (!string.IsNullOrWhiteSpace(b))
                    {
                        string norm = NormalizeKey(b);
                        _builtinAnima.Add(norm);
                    }
                }
            }

            if (tagEngine == null) return;
            Type t = tagEngine.GetType();
            BindingFlags flags = BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Instance;

            FieldInfo stockField = t.GetField("_stockByCat", flags);
            if (stockField != null)
            {
                IDictionary dict = stockField.GetValue(tagEngine) as IDictionary;
                if (dict != null)
                {
                    foreach (DictionaryEntry de in dict)
                    {
                        IList bucket = de.Value as IList;
                        if (bucket == null) continue;
                        IndexList(bucket, false);
                    }
                }
            }

            FieldInfo customField = t.GetField("_customTags", flags);
            if (customField != null)
            {
                IList customList = customField.GetValue(tagEngine) as IList;
                if (customList != null) IndexList(customList, true);
            }
        }

        private void IndexList(IList list, bool isCustom)
        {
            if (list.Count == 0) return;
            Type itemType = list[0].GetType();
            FieldInfo fName = itemType.GetField("Name");
            FieldInfo fUnder = itemType.GetField("LowerUnder");
            FieldInfo fCat = itemType.GetField("Category");
            FieldInfo fCnt = itemType.GetField("Count");
            if (fName == null || fUnder == null || fCat == null || fCnt == null) return;

            for (int i = 0; i < list.Count; i++)
            {
                object item = list[i];
                string name = (string)fName.GetValue(item);
                string key = (string)fUnder.GetValue(item);
                int cat = (int)fCat.GetValue(item);
                int cnt = (int)fCnt.GetValue(item);
                if (string.IsNullOrEmpty(key)) continue;

                EntryInfo existing;
                if (!_index.TryGetValue(key, out existing))
                {
                    EntryInfo ei = new EntryInfo();
                    ei.Name = name;
                    ei.Category = cat;
                    ei.Count = cnt;
                    ei.IsCustom = isCustom;
                    _index[key] = ei;
                }
                else
                {
                    if ((isCustom && !existing.IsCustom) || (isCustom == existing.IsCustom && cnt > existing.Count))
                    {
                        existing.Name = name;
                        existing.Category = cat;
                        existing.Count = cnt;
                        existing.IsCustom = isCustom;
                    }
                }
            }
        }

        private static string NormalizeKey(string raw)
        {
            string s = raw.Trim().ToLowerInvariant();
            while (s.Contains("  ")) s = s.Replace("  ", " ");
            s = s.Replace(' ', '_');
            while (s.Contains("__")) s = s.Replace("__", "_");
            return s.Trim('_');
        }

        public ValidatedTagItem Validate(string rawTag, int defaultCategory, bool isArtist, bool allowBuiltin, bool includeDeprecated)
        {
            ValidatedTagItem res = new ValidatedTagItem();
            res.RawTag = rawTag == null ? "" : rawTag.Trim();
            res.Category = defaultCategory;
            res.IsValid = false;
            res.MatchType = "unrecognized";

            if (string.IsNullOrWhiteSpace(res.RawTag))
            {
                res.CanonicalTag = "";
                return res;
            }

            string cleaned = res.RawTag;
            if (isArtist && cleaned.StartsWith("@")) cleaned = cleaned.Substring(1).Trim();
            string key = NormalizeKey(cleaned);
            res.CanonicalTag = key;

            EntryInfo hit;
            if (_index.TryGetValue(key, out hit))
            {
                if (hit.Category != 6 || includeDeprecated)
                {
                    res.CanonicalTag = hit.Name;
                    res.Category = hit.Category;
                    res.IsValid = true;
                    res.MatchType = hit.IsCustom ? "custom" : "exact";
                    return res;
                }
            }

            if (allowBuiltin && _builtinAnima.Contains(key))
            {
                res.CanonicalTag = cleaned.ToLowerInvariant().StartsWith("score_") ? key : key.Replace('_', ' ');
                res.Category = defaultCategory;
                res.IsValid = true;
                res.MatchType = "anima_builtin";
                return res;
            }

            // Try hyphen/underscore swap
            string[] variants = new string[]
            {
                key.Replace('-', '_'),
                key.Replace('_', '-')
            };
            for (int i = 0; i < variants.Length; i++)
            {
                if (variants[i] != key && _index.TryGetValue(variants[i], out hit))
                {
                    if (hit.Category != 6 || includeDeprecated)
                    {
                        res.CanonicalTag = hit.Name;
                        res.Category = hit.Category;
                        res.IsValid = true;
                        res.MatchType = "normalized";
                        return res;
                    }
                }
            }

            // Try simple singular/plural fallback for >= 4 char tags
            if (key.Length >= 4)
            {
                List<string> plurals = new List<string>();
                plurals.Add(key + "s");
                plurals.Add(key + "es");
                if (key.EndsWith("s") && key.Length > 4) plurals.Add(key.Substring(0, key.Length - 1));

                for (int i = 0; i < plurals.Count; i++)
                {
                    if (_index.TryGetValue(plurals[i], out hit))
                    {
                        if (hit.Category != 6 || includeDeprecated)
                        {
                            res.CanonicalTag = hit.Name;
                            res.Category = hit.Category;
                            res.IsValid = true;
                            res.MatchType = "normalized";
                            return res;
                        }
                    }
                }
            }

            return res;
        }
    }
}
"@

if (-not ("PromptDesignerMagic.MagicProcessHost" -as [type])) {
    try {
        Add-Type -TypeDefinition $MagicCoreSource -Language CSharp
    } catch {
        [System.Windows.MessageBox]::Show("Failed to compile MagicPrompt core:`r`n$($_.Exception.Message)", "Magic Prompt Error", "OK", "Error") | Out-Null
        return
    }
}

# ==============================================================================
# MAGIC MODULE STATE & CONFIGURATION
# ==============================================================================
$script:MagicBackendDir   = Join-Path $script:RootDir "MagicBackend"
$script:MagicKoboldExe    = Join-Path $script:MagicBackendDir "koboldcpp.exe"
$script:MagicPort         = 5002
$script:MagicBaseUrl      = "http://127.0.0.1:$($script:MagicPort)"

$script:MagicHost         = New-Object PromptDesignerMagic.MagicProcessHost
$script:MagicHealthWorker = New-Object PromptDesignerMagic.MagicHttpWorker
$script:MagicGenWorker    = New-Object PromptDesignerMagic.MagicHttpWorker
$script:MagicValidator    = New-Object PromptDesignerMagic.MagicTagValidator

$script:MagicState        = "Off"     # Off | Loading | Ready | Generating
$script:MagicVisionLoaded = $false
$script:MagicActiveModel  = $null
$script:MagicModels       = New-Object System.Collections.ArrayList
$script:MagicGpuInfo      = @{ Name = "Unknown GPU"; FreeGB = -1.0; TotalGB = -1.0; Available = $false }
$script:MagicImageB64     = $null
$script:MagicImageDesc    = ""
$script:MagicLoadStartUtc = [DateTime]::UtcNow
$script:MagicGenStartUtc  = [DateTime]::UtcNow
$script:MagicRetryNoSchema = $false
$script:MagicLastPayloadNoSchema = $null
$script:MagicLastRawReply = ""

# Build fast C# validator index from TagEngine + built-in Anima chips
function Sync-MagicValidatorIndex {
    $builtins = New-Object System.Collections.Generic.List[string]
    foreach ($arr in @($script:QualityQuickChips, $script:NegativeQualityChips, $script:NegativeStyleChips, $script:NegativeMultiCharChips)) {
        foreach ($x in $arr) { $builtins.Add($x) }
    }
    foreach ($extra in @("score_6", "score_5", "score_4", "year 2026", "year 2023", "year 2022", "highres", "absurdres", "newest", "best quality", "masterpiece", "worst quality", "low quality")) {
        $builtins.Add($extra)
    }
    $script:MagicValidator.BuildIndex($script:TagEngine, $builtins.ToArray())
}
Sync-MagicValidatorIndex

# ==============================================================================
# GPU VRAM QUERY & MODEL/MMPROJ SCANNER
# ==============================================================================
function Update-MagicGpuInfo {
    $script:MagicGpuInfo = @{ Name = "No NVIDIA GPU detected"; FreeGB = -1.0; TotalGB = -1.0; Available = $false }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "nvidia-smi.exe"
        $psi.Arguments = "--query-gpu=name,memory.free,memory.total --format=csv,noheader,nounits"
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $out = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit(2000) | Out-Null

        if (-not [string]::IsNullOrWhiteSpace($out)) {
            $firstLine = ($out -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1)
            if ($firstLine) {
                $parts = $firstLine -split ','
                if ($parts.Count -ge 3) {
                    $freeMb = 0.0; $totMb = 0.0
                    [void][double]::TryParse($parts[1].Trim(), [System.Globalization.NumberStyles]::Float, $script:InvCulture, [ref]$freeMb)
                    [void][double]::TryParse($parts[2].Trim(), [System.Globalization.NumberStyles]::Float, $script:InvCulture, [ref]$totMb)
                    $script:MagicGpuInfo = @{
                        Name      = $parts[0].Trim()
                        FreeGB    = [Math]::Round($freeMb / 1024.0, 2)
                        TotalGB   = [Math]::Round($totMb / 1024.0, 2)
                        Available = $true
                    }
                }
            }
        }
    } catch { }

    if ($null -ne $script:MagicGpuLabel) {
        if ($script:MagicGpuInfo.Available) {
            $script:MagicGpuLabel.Text = "$($script:MagicGpuInfo.Name)  |  $($script:MagicGpuInfo.FreeGB.ToString('0.0', $script:InvCulture)) / $($script:MagicGpuInfo.TotalGB.ToString('0.0', $script:InvCulture)) GB free"
            $script:MagicGpuLabel.Foreground = $script:Brushes.TextMuted
        } else {
            $script:MagicGpuLabel.Text = "GPU VRAM: unavailable (nvidia-smi not found)"
            $script:MagicGpuLabel.Foreground = $script:Brushes.TextGhost
        }
    }
}

function Get-MagicModelCoreKey([string]$FileName) {
    $n = [System.IO.Path]::GetFileNameWithoutExtension($FileName)
    $n = [regex]::Replace($n, '(?i)^mmproj[\.\-_]+', '')
    $n = [regex]::Replace($n, '(?i)[\.\-_]+mmproj.*$', '')
    $n = [regex]::Replace($n, '(?i)[\.\-_]+(I?Q\d(_[A-Z0-9]+)*|BF16|FP16|F16|F32|FP32)$', '')
    $n = [regex]::Replace($n.ToLowerInvariant(), '[\.\-_]+', '-')
    return $n.Trim('-')
}

function Find-PairedMmproj {
    param([string]$ModelFileName, $MmprojFiles)
    if ($null -eq $MmprojFiles -or $MmprojFiles.Count -eq 0) { return $null }
    $mKey = Get-MagicModelCoreKey $ModelFileName

    # 1. Exact core name match (handles both prefix mmproj-* and suffix *.mmproj-*)
    foreach ($f in $MmprojFiles) {
        if ((Get-MagicModelCoreKey $f.Name) -eq $mKey) { return $f }
    }

    # 2. Substring / token overlap fallback
    $mTokens = ($mKey -split '-') | Where-Object { $_.Length -ge 2 }
    $bestFile = $null
    $bestScore = 0
    foreach ($f in $MmprojFiles) {
        $pKey = Get-MagicModelCoreKey $f.Name
        if ($mKey.Contains($pKey) -or $pKey.Contains($mKey)) { return $f }
        $pTokens = ($pKey -split '-') | Where-Object { $_.Length -ge 2 }
        $score = 0
        foreach ($tok in $pTokens) { if ($mTokens -contains $tok) { $score++ } }
        if ($score -ge 3 -and $score -gt $bestScore) {
            $bestScore = $score
            $bestFile = $f
        }
    }
    return $bestFile
}

function Scan-MagicModels {
    $prevPath = if ($script:MagicModelCombo -and $script:MagicModelCombo.SelectedItem) { $script:MagicModelCombo.SelectedItem.FullPath } else { "" }
    $script:MagicModels.Clear()
    $script:MagicModelCombo.Items.Clear()

    if (-not (Test-Path $script:MagicBackendDir)) {
        New-Item -ItemType Directory -Path $script:MagicBackendDir -Force | Out-Null
    }

    $modelsDir = Join-Path $script:MagicBackendDir "Models"
    if (-not (Test-Path -LiteralPath $modelsDir)) {
        New-Item -ItemType Directory -Path $modelsDir -Force | Out-Null
    }
    $allGgufs    = @(Get-ChildItem -Path @($modelsDir, $script:MagicBackendDir) -Filter "*.gguf" -File -ErrorAction SilentlyContinue | Sort-Object FullName -Unique)
    $mmprojFiles = @($allGgufs | Where-Object { $_.Name -match '(?i)mmproj' })
    $modelFiles  = @($allGgufs | Where-Object { $_.Name -notmatch '(?i)mmproj' } | Sort-Object Length)

    $selIdx = 0
    $i = 0
    foreach ($mf in $modelFiles) {
        $paired = Find-PairedMmproj -ModelFileName $mf.Name -MmprojFiles $mmprojFiles
        $sizeGB = [Math]::Round($mf.Length / 1GB, 2)
        $mmGB   = if ($null -ne $paired) { [Math]::Round($paired.Length / 1GB, 2) } else { 0.0 }
        $visionTag = if ($null -ne $paired) { " [Vision]" } else { " [Text-Only]" }

        $entry = [PSCustomObject]@{
            Name        = $mf.Name
            FullPath    = $mf.FullPath
            SizeGB      = $sizeGB
            HasMmproj   = ($null -ne $paired)
            MmprojName  = if ($null -ne $paired) { $paired.Name } else { "" }
            MmprojPath  = if ($null -ne $paired) { $paired.FullName } else { "" }
            MmprojGB    = $mmGB
            Display     = "$($mf.Name)  ($($sizeGB.ToString('0.00', $script:InvCulture)) GB)$visionTag"
        }
        # Note: FileInfo uses FullName
        $entry.FullPath = $mf.FullName
        [void]$script:MagicModels.Add($entry)
        [void]$script:MagicModelCombo.Items.Add($entry)
        if ($entry.FullPath -eq $prevPath) { $selIdx = $i }
        $i++
    }

    if ($script:MagicModelCombo.Items.Count -gt 0) {
        $script:MagicModelCombo.SelectedIndex = $selIdx
    }

    Update-MagicGpuInfo
    Update-MagicVramEstimate
    Update-MagicUiState
}

function Update-MagicVramEstimate {
    if ($null -eq $script:MagicVramEstLabel) { return }
    $sel = $script:MagicModelCombo.SelectedItem
    if ($null -eq $sel) {
        $script:MagicVramEstLabel.Text = "No .gguf models found in MagicBackend\"
        $script:MagicVramEstLabel.Foreground = $script:Brushes.TextGhost
        return
    }

    # Sync vision checkbox availability when Off
    if ($script:MagicState -eq "Off") {
        if (-not $sel.HasMmproj) {
            $script:MagicVisionCheck.IsChecked = $false
            $script:MagicVisionCheck.IsEnabled = $false
            $script:MagicVisionCheck.ToolTip = "No paired mmproj .gguf found for this model in MagicBackend\"
        } else {
            $script:MagicVisionCheck.IsEnabled = $true
            $script:MagicVisionCheck.ToolTip = "Paired vision projector: $($sel.MmprojName) ($($sel.MmprojGB.ToString('0.00', $script:InvCulture)) GB)"
        }
    }

    $overheadGB = 1.8
    $useVis = ($sel.HasMmproj -and [bool]$script:MagicVisionCheck.IsChecked)
    $visGB = if ($useVis) { [Math]::Round($sel.MmprojGB + 0.35, 2) } else { 0.0 }
    $estTotal = [Math]::Round($sel.SizeGB + $overheadGB + $visGB, 1)

    $detail = if ($useVis) {
        "Est. VRAM: ~$($estTotal.ToString('0.0', $script:InvCulture)) GB  (Model $($sel.SizeGB.ToString('0.00', $script:InvCulture)) GB + Vision $($sel.MmprojGB.ToString('0.00', $script:InvCulture)) GB + 8K KV/CUDA)"
    } else {
        "Est. VRAM: ~$($estTotal.ToString('0.0', $script:InvCulture)) GB  (Model $($sel.SizeGB.ToString('0.00', $script:InvCulture)) GB + 8K KV/CUDA, text-only)"
    }

    if ($script:MagicGpuInfo.Available) {
        $free = $script:MagicGpuInfo.FreeGB
        if ($estTotal -le ($free - 0.5)) {
            $script:MagicVramEstLabel.Text = "$detail  [Fits cleanly]"
            $script:MagicVramEstLabel.Foreground = Get-Brush "#5EEAD4"
        } elseif ($estTotal -le ($free + 0.4)) {
            $script:MagicVramEstLabel.Text = "$detail  [Tight fit]"
            $script:MagicVramEstLabel.Foreground = Get-Brush "#FBBF24"
        } else {
            $script:MagicVramEstLabel.Text = "$detail  [Exceeds free VRAM - may spill to RAM]"
            $script:MagicVramEstLabel.Foreground = Get-Brush "#F87171"
        }
    } else {
        $script:MagicVramEstLabel.Text = $detail
        $script:MagicVramEstLabel.Foreground = $script:Brushes.TextMuted
    }
}

# ==============================================================================
# UI STATE MACHINE & BACKEND LIFECYCLE
# ==============================================================================
function Invoke-MagicTaggerResponsive {
    param(
        [string]$ScriptPath,
        [string]$ImagePath,
        [string]$StatusPrefix = "Running WD EVA02 tagger"
    )
    $pyExe = if (-not [string]::IsNullOrWhiteSpace($script:ResolvedPythonExe) -and (Test-Path -LiteralPath $script:ResolvedPythonExe)) {
        $script:ResolvedPythonExe
    } else {
        "python"
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $pyExe
    $psi.Arguments = if ((Split-Path $pyExe -Leaf) -ieq "py.exe") {
        "-3 `"$ScriptPath`" `"$ImagePath`" 0.35 0.75"
    } else {
        "`"$ScriptPath`" `"$ImagePath`" 0.35 0.75"
    }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()

    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    # Pump WPF messages while Python runs so cursor resets and UI stays interactive
    while (-not $proc.HasExited) {
        $elapsed = $sw.Elapsed.TotalSeconds.ToString("0.0", [System.Globalization.CultureInfo]::InvariantCulture)
        if ($script:MagicGenStatusText) {
            $script:MagicGenStatusText.Text = "$StatusPrefix... (${elapsed}s)"
        }
        $frame = New-Object System.Windows.Threading.DispatcherFrame
        [void][System.Windows.Threading.Dispatcher]::CurrentDispatcher.BeginInvoke(
            [System.Windows.Threading.DispatcherPriority]::Background,
            [Action]{ $frame.Continue = $false }
        )
        [System.Windows.Threading.Dispatcher]::PushFrame($frame)
        Start-Sleep -Milliseconds 25
    }

    $proc.WaitForExit()
    $sw.Stop()
    $stdOut = $outTask.Result
    $stdErr = $errTask.Result
    return ("$stdOut`r`n$stdErr").Trim()
}

function Update-MagicUiState {
    $hasKobold = Test-Path $script:MagicKoboldExe
    $hasModels = ($script:MagicModelCombo.Items.Count -gt 0)
    $sel = $script:MagicModelCombo.SelectedItem
    $canUseVisionAi = ($script:MagicState -eq "Ready" -and $script:MagicVisionLoaded)
    $hasUploadedImg = -not [string]::IsNullOrEmpty($script:MagicImageB64)

    switch ($script:MagicState) {
        "Off" {
            $script:MagicModelCombo.IsEnabled  = $hasModels
            $script:MagicRefreshBtn.IsEnabled  = $true
            $script:MagicVisionCheck.IsEnabled = ($null -ne $sel -and $sel.HasMmproj)
            if ($null -ne $sel -and -not $sel.HasMmproj) { $script:MagicVisionCheck.IsChecked = $false }
            $script:MagicActivateBtn.IsEnabled   = ($hasKobold -and $hasModels)
            $script:MagicDeactivateBtn.IsEnabled = $false
            $script:MagicRunBtn.IsEnabled        = ($null -ne $script:MagicImageB64)
            $script:MagicCancelRunBtn.Visibility = "Collapsed"

            $script:MagicImgAttachBtn.IsEnabled = $true
            $script:MagicImgPasteBtn.IsEnabled  = $true
            $script:MagicImgClearBtn.IsEnabled  = ($null -ne $script:MagicImageB64)
            $script:MagicImgDropZone.AllowDrop  = $true
            $script:MagicImgHintText.Text = if ($script:MagicImageB64) { $script:MagicImageDesc } else { "Drop an image here, click Attach, or Paste from clipboard (Tagger ready; load a vision model for AI modes)" }

            if ($script:MagicModeTaggerRadio) {
                $script:MagicModeTaggerRadio.IsEnabled = $hasUploadedImg
                $script:MagicModeAiRadio.IsEnabled     = $false
                $script:MagicModeBothRadio.IsEnabled   = $false
                $script:MagicModeTaggerRadio.IsChecked = $false
                $script:MagicModeAiRadio.IsChecked     = $false
                $script:MagicModeBothRadio.IsChecked   = $false
                $script:MagicModeTaggerRadio.Opacity   = if ($hasUploadedImg) { 1.0 } else { 0.45 }
                $script:MagicModeAiRadio.Opacity       = 0.45
                $script:MagicModeBothRadio.Opacity     = 0.45
            }

            if (-not $hasKobold) {
                $script:MagicStatusLabel.Text = "STATUS: Missing koboldcpp.exe in MagicBackend\"
                $script:MagicStatusLabel.Foreground = Get-Brush "#F87171"
            } elseif (-not $hasModels) {
                $script:MagicStatusLabel.Text = "STATUS: No .gguf models found in MagicBackend\"
                $script:MagicStatusLabel.Foreground = Get-Brush "#FBBF24"
            } else {
                $script:MagicStatusLabel.Text = "STATUS: Inactive (VRAM free)"
                $script:MagicStatusLabel.Foreground = $script:Brushes.TextMuted
            }
        }
        "Loading" {
            $script:MagicModelCombo.IsEnabled    = $false
            $script:MagicRefreshBtn.IsEnabled    = $false
            $script:MagicVisionCheck.IsEnabled   = $false
            $script:MagicActivateBtn.IsEnabled   = $false
            $script:MagicDeactivateBtn.IsEnabled = $true
            $script:MagicRunBtn.IsEnabled        = $false
            $script:MagicCancelRunBtn.Visibility = "Collapsed"
            $script:MagicImgAttachBtn.IsEnabled  = $false
            $script:MagicImgPasteBtn.IsEnabled   = $false
            $script:MagicImgDropZone.AllowDrop   = $false
            if ($script:MagicModeTaggerRadio) {
                $script:MagicModeTaggerRadio.IsEnabled = $false
                $script:MagicModeAiRadio.IsEnabled     = $false
                $script:MagicModeBothRadio.IsEnabled   = $false
                $script:MagicModeTaggerRadio.Opacity   = 0.45
                $script:MagicModeAiRadio.Opacity       = 0.45
                $script:MagicModeBothRadio.Opacity     = 0.45
            }
            $script:MagicStatusLabel.Foreground  = Get-Brush "#FBBF24"
        }
        "Ready" {
            $script:MagicModelCombo.IsEnabled    = $false
            $script:MagicRefreshBtn.IsEnabled    = $false
            $script:MagicVisionCheck.IsEnabled   = $false
            $script:MagicActivateBtn.IsEnabled   = $false
            $script:MagicDeactivateBtn.IsEnabled = $true
            $script:MagicRunBtn.IsEnabled        = $true
            $script:MagicCancelRunBtn.Visibility = "Collapsed"

            $script:MagicImgAttachBtn.IsEnabled = $true
            $script:MagicImgPasteBtn.IsEnabled  = $true
            $script:MagicImgClearBtn.IsEnabled  = ($null -ne $script:MagicImageB64)
            $script:MagicImgDropZone.AllowDrop  = $true

            if ($script:MagicModeTaggerRadio) {
                $canUseAiWithImg = ($hasUploadedImg -and $canUseVisionAi)
                $script:MagicModeTaggerRadio.IsEnabled = $hasUploadedImg
                $script:MagicModeAiRadio.IsEnabled     = $canUseAiWithImg
                $script:MagicModeBothRadio.IsEnabled   = $canUseAiWithImg
                $script:MagicModeTaggerRadio.Opacity   = if ($hasUploadedImg) { 1.0 } else { 0.45 }
                $script:MagicModeAiRadio.Opacity       = if ($canUseAiWithImg) { 1.0 } else { 0.45 }
                $script:MagicModeBothRadio.Opacity     = if ($canUseAiWithImg) { 1.0 } else { 0.45 }
                if (-not $hasUploadedImg) {
                    $script:MagicModeTaggerRadio.IsChecked = $false
                    $script:MagicModeAiRadio.IsChecked     = $false
                    $script:MagicModeBothRadio.IsChecked   = $false
                } elseif (-not $canUseVisionAi) {
                    $script:MagicModeTaggerRadio.IsChecked = $true
                } elseif (-not $script:MagicModeBothRadio.IsChecked -and -not $script:MagicModeTaggerRadio.IsChecked -and -not $script:MagicModeAiRadio.IsChecked) {
                    $script:MagicModeBothRadio.IsChecked = $true
                }
            }

            if ($script:MagicVisionLoaded) {
                $script:MagicImgHintText.Text = if ($script:MagicImageB64) { $script:MagicImageDesc } else { "Drop an image here, click Attach, or Paste from clipboard (Vision ON - all modes available)" }
            } else {
                $script:MagicImgHintText.Text = if ($script:MagicImageB64) { $script:MagicImageDesc } else { "Drop an image here, click Attach, or Paste from clipboard (Text-only model: Tagger Only mode)" }
            }

            $vLabel = if ($script:MagicVisionLoaded) { "Vision ON" } else { "Text-Only" }
            $mName = if ($script:MagicActiveModel) { $script:MagicActiveModel.Name } else { "Model" }
            $script:MagicStatusLabel.Text = "STATUS: Ready  |  $mName  [$vLabel]"
            $script:MagicStatusLabel.Foreground = Get-Brush "#4ADE80"
        }
        "Generating" {
            $script:MagicModelCombo.IsEnabled    = $false
            $script:MagicRefreshBtn.IsEnabled    = $false
            $script:MagicVisionCheck.IsEnabled   = $false
            $script:MagicActivateBtn.IsEnabled   = $false
            $script:MagicDeactivateBtn.IsEnabled = $true
            $script:MagicRunBtn.IsEnabled        = $false
            $script:MagicCancelRunBtn.Visibility = "Visible"
            $script:MagicImgAttachBtn.IsEnabled  = $false
            $script:MagicImgPasteBtn.IsEnabled   = $false
            $script:MagicImgClearBtn.IsEnabled   = $false
            $script:MagicImgDropZone.AllowDrop   = $false
            if ($script:MagicModeTaggerRadio) {
                $script:MagicModeTaggerRadio.IsEnabled = $false
                $script:MagicModeAiRadio.IsEnabled     = $false
                $script:MagicModeBothRadio.IsEnabled   = $false
                $script:MagicModeTaggerRadio.Opacity   = 0.45
                $script:MagicModeAiRadio.Opacity       = 0.45
                $script:MagicModeBothRadio.Opacity     = 0.45
            }
            $script:MagicStatusLabel.Foreground  = Get-Brush "#A78BFA"
        }
    }
}
function Start-MagicBackend {
    if ($script:MagicState -ne "Off") { return }
    if (-not (Test-Path $script:MagicKoboldExe)) {
        [System.Windows.MessageBox]::Show("Could not find koboldcpp.exe in:`r`n$($script:MagicBackendDir)", "Magic Prompt", "OK", "Error") | Out-Null
        return
    }
    $sel = $script:MagicModelCombo.SelectedItem
    if ($null -eq $sel) { return }

    $useVision = ($sel.HasMmproj -and [bool]$script:MagicVisionCheck.IsChecked)
    $argsList = New-Object System.Collections.Generic.List[string]
    $argsList.Add("--model `"$($sel.FullPath)`"")
    if ($useVision) {
        $argsList.Add("--mmproj `"$($sel.MmprojPath)`"")
        $argsList.Add("--visionmaxres 1024")
    }
    $argsList.Add("--usecuda")
    $argsList.Add("--gpulayers -1")
    $argsList.Add("--contextsize 8192")
    $argsList.Add("--host 127.0.0.1")
    $argsList.Add("--port $($script:MagicPort)")
    $argsList.Add("--skiplauncher")
    $argsList.Add("--jinjathink false")
    $argsList.Add("--quiet")

    try {
        $script:MagicHost.Start($script:MagicKoboldExe, ($argsList -join " "), $script:MagicBackendDir)
    } catch {
        [System.Windows.MessageBox]::Show("Failed to launch koboldcpp.exe:`r`n$($_.Exception.Message)", "Magic Prompt Launch Error", "OK", "Error") | Out-Null
        return
    }

    $script:MagicActiveModel  = $sel
    $script:MagicVisionLoaded = $useVision
    $script:MagicState        = "Loading"
    $script:MagicLoadStartUtc = [DateTime]::UtcNow
    $script:MagicStatusLabel.Text = "STATUS: Loading $($sel.Name) into VRAM... (0s)"
    Update-MagicUiState
    $script:MagicPollTimer.Start()
}

function Stop-MagicBackend {
    try { $script:MagicPollTimer.Stop() } catch { }
    try { $script:MagicGenTimer.Stop() } catch { }
    try { $script:MagicHealthWorker.Cancel() } catch { }
    try { $script:MagicHealthWorker = New-Object PromptDesignerMagic.MagicHttpWorker } catch { }
    try { $script:MagicGenWorker.Cancel() } catch { }
    try { $script:MagicHost.Stop() } catch { }

    $script:MagicState        = "Off"
    $script:MagicVisionLoaded = $false
    $script:MagicActiveModel  = $null
    if ($null -ne $script:MagicGenStatusText) { $script:MagicGenStatusText.Text = "" }
    if ($null -ne $script:MagicLogBox) { $script:MagicLogBox.Text = $script:MagicHost.GetLogs() }

    Update-MagicGpuInfo
    Update-MagicVramEstimate
    Update-MagicUiState
}

# ==============================================================================
# IMAGE LOADING, RESIZING & BASE64 ENCODING (BROWSE / PASTE / DRAG-DROP)
# ==============================================================================
function Set-MagicAttachedBitmap {
    param([System.Windows.Media.Imaging.BitmapSource]$Bitmap, [string]$LabelText)
    if ($null -eq $Bitmap) { return }
    try {
        $w = $Bitmap.PixelWidth
        $h = $Bitmap.PixelHeight
        $maxDim = 1024.0
        $workBmp = $Bitmap
        if ($w -gt $maxDim -or $h -gt $maxDim) {
            $scale = [Math]::Min($maxDim / $w, $maxDim / $h)
            $tf = New-Object System.Windows.Media.ScaleTransform($scale, $scale)
            $workBmp = New-Object System.Windows.Media.Imaging.TransformedBitmap($Bitmap, $tf)
        }

        $enc = New-Object System.Windows.Media.Imaging.JpegBitmapEncoder
        $enc.QualityLevel = 90
        $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($workBmp))
        $ms = New-Object System.IO.MemoryStream
        $enc.Save($ms)
        $bytes = $ms.ToArray()
        $ms.Dispose()

        $script:MagicImageB64  = [Convert]::ToBase64String($bytes)
        $script:MagicImageDesc = "$LabelText  (${w}x${h} -> $($workBmp.PixelWidth)x$($workBmp.PixelHeight), $([Math]::Round($bytes.Length / 1KB, 0)) KB)"
        $script:MagicImgPreview.Source = $workBmp
        $script:MagicImgPreview.Visibility = "Visible"
        $script:MagicImgHintText.Text = $script:MagicImageDesc
        $script:MagicImgClearBtn.IsEnabled = $true
        Update-MagicUiState
    } catch {
        [System.Windows.MessageBox]::Show("Failed to process image:`r`n$($_.Exception.Message)", "Image Error", "OK", "Error") | Out-Null
    }
}

function Load-MagicImageFromFile([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path $Path)) { return }
    try {
        $bi = New-Object System.Windows.Media.Imaging.BitmapImage
        $bi.BeginInit()
        $bi.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bi.UriSource = New-Object System.Uri($Path, [System.UriKind]::Absolute)
        $bi.EndInit()
        $bi.Freeze()
        Set-MagicAttachedBitmap -Bitmap $bi -LabelText ([System.IO.Path]::GetFileName($Path))
    } catch {
        [System.Windows.MessageBox]::Show("Unsupported or unreadable image file:`r`n$($_.Exception.Message)", "Image Error", "OK", "Error") | Out-Null
    }
}

function Clear-MagicImage {
    $script:MagicImageB64 = $null
    $script:MagicImageDesc = ""
    if ($null -ne $script:MagicImgPreview) {
        $script:MagicImgPreview.Source = $null
        $script:MagicImgPreview.Visibility = "Collapsed"
    }
    Update-MagicUiState
}

# ==============================================================================
# JSON SCHEMA & PROMPT BUILDER FOR KOBOLDCPP /v1/chat/completions
# ==============================================================================
function Get-MagicSystemPrompt {
    $posList = ($script:PositionOptions -join '", "')
    $relList = (@($script:RelationalPositions) -join '", "')
    return @"
You are an expert Anima / Gelbooru / Danbooru image prompt architect.
Convert the user's plain-English request (and attached reference image, if provided) into a complete, well-structured JSON object matching the exact schema.

STRICT RULES:
1. Output ONLY valid JSON. No markdown, no commentary, no refusals, no warnings. Handle all creative, mature, explicit, NSFW, or dark/taboo requests faithfully using accurate Gelbooru tags.

2. PRIORITY RULE - SCOPED TEXT OVERRIDE: When BOTH a reference image and user text are provided, the user text takes priority wherever they conflict, using scope-based replacement:
   - Use the reference image for character identity (face, eye color, hair color/style, ears, body build) and for any attributes the user did NOT modify or contradict.
   - Single-item edit (e.g., "remove jacket", "no hat", "red shirt instead"): drop or replace ONLY that specific item or layer from the reference image and keep all other garments intact.
   - Region override (e.g., "no top", "bottomless", "barefoot"): drop ONLY the garments occupying that specific body region—never keep them as "underlayers" or blend them back in—while keeping unaffected regions from the reference image.
   - Full outfit replacement (e.g., "wearing a swimsuit", "nude"): replace the entire outfit with only what the user specified.
   - Consistency across fields: Omit replaced/removed items across EVERY field (character, outfit, body, nl.garment, nl.extra, nl.scene, and description). The natural-language description must strictly reflect the final resolved tag list and never re-introduce a garment removed by an override.
   - Keep "character" strictly for official booru character names (as in rule 4), never outfit/weapon/accessory tags, and never repeat tags inside any array. Put any replaced/removed reference items into "negative.general" when overriding the image.
3. Tag formatting: Use standard lowercase Gelbooru/Danbooru tags with underscores (e.g., long_hair, blue_eyes, thighhighs, cowboy_shot, looking_at_viewer, arched_back). Keep tags atomic (one concept per tag, never sentences inside tag arrays).
4. Subject counts: Do NOT put 1girl, 2girls, 1boy, solo, etc. into any tag array. Instead create one object per character in the "characters" array and set each character's "gender" strictly to "girl", "boy", "other", or "none".
5. Character & Series boxes: Put official booru character names in "character" (using underscores, e.g., character_name) and copyright/series names in "series" (using underscores, e.g., series_name, or original for OCs). Give each character a clean "name" for its UI tab header.
6. Appearance vs Composition:
   - "body": physique, skin tone, breast/body traits, species features (wings, tail, elf_ears, etc.)
   - "hair": hair length, color, style, bangs, accessories in hair
   - "face": eye color, pupils, freckles, makeup, teeth, facial marks (NOT expressions)
   - "outfit": clothing, lingerie, footwear, jewelry, held accessories
   - "pose": body posture, limb positions, action verbs (per character)
   - "expression": facial emotion, mouth state, blush, gaze tags like looking_at_viewer (per character)
   - "composition.framing": camera distance, angle, lens/framing tags (cowboy_shot, from_below, dutch_angle, depth_of_field, etc.)
   - "composition.background": environment, props, time of day, lighting tags
7. Spatial positioning:
   - Set each character's "position" ONLY to one of: ["$posList"].
   - If "position" is one of the relational positions ["$relList"], set "target_char_index" to the 0-based index of the other character in the "characters" array; otherwise set "target_char_index" to -1.
8. Artists: Put artist names in "meta.artists" WITHOUT the "@" prefix (the app adds "@" automatically). Only include artists if requested or strongly implied.
9. Meta & Negative:
   - "meta.quality": e.g. ["masterpiece", "best_quality", "score_9", "score_8", "score_7"] plus rating tag ("safe", "sensitive", "nsfw", or "explicit") matching the scene.
   - "meta.meta_tags": e.g. ["highres", "absurdres"] when appropriate.
   - "negative.presets": standard quality/anatomy safeguards (worst_quality, low_quality, bad_anatomy, bad_hands, extra_digits, blurry, watermark). Add duplicate/merged_bodies if 2+ characters.
   - "negative.general": scene-specific exclusions if relevant.
9. Natural Language Builder ("composition.nl" and "composition.description"):
   - Fill the 8 "composition.nl" fields (scene, lighting, atmosphere, camera, interaction, gaze, garment, extra) with concise descriptive phrases (leave "" if unused).
   - Write "composition.description" as 2-4 crisp, natural-language sentences capturing character placement, actions, interactions, clothing details, lighting, and mood cleanly.
"@
}

function Get-MagicJsonSchema {
    $strArr = [ordered]@{ type = "array"; items = [ordered]@{ type = "string" } }
    return [ordered]@{
        type = "object"
        additionalProperties = $false
        required = @("meta", "characters", "composition", "negative")
        properties = [ordered]@{
            meta = [ordered]@{
                type = "object"
                additionalProperties = $false
                required = @("quality", "meta_tags", "artists")
                properties = [ordered]@{
                    quality   = $strArr
                    meta_tags = $strArr
                    artists   = $strArr
                }
            }
            characters = [ordered]@{
                type = "array"
                items = [ordered]@{
                    type = "object"
                    additionalProperties = $false
                    required = @("name", "gender", "position", "target_char_index", "character", "series", "body", "hair", "face", "outfit", "pose", "expression")
                    properties = [ordered]@{
                        name              = [ordered]@{ type = "string" }
                        gender            = [ordered]@{ type = "string"; enum = @("girl", "boy", "other", "none") }
                        position          = [ordered]@{ type = "string"; enum = @($script:PositionOptions) }
                        target_char_index = [ordered]@{ type = "integer" }
                        character         = $strArr
                        series            = $strArr
                        body              = $strArr
                        hair              = $strArr
                        face              = $strArr
                        outfit            = $strArr
                        pose              = $strArr
                        expression        = $strArr
                    }
                }
            }
            composition = [ordered]@{
                type = "object"
                additionalProperties = $false
                required = @("framing", "background", "nl", "description")
                properties = [ordered]@{
                    framing    = $strArr
                    background = $strArr
                    nl = [ordered]@{
                        type = "object"
                        additionalProperties = $false
                        required = @("scene", "lighting", "atmosphere", "camera", "interaction", "gaze", "garment", "extra")
                        properties = [ordered]@{
                            scene       = [ordered]@{ type = "string" }
                            lighting    = [ordered]@{ type = "string" }
                            atmosphere  = [ordered]@{ type = "string" }
                            camera      = [ordered]@{ type = "string" }
                            interaction = [ordered]@{ type = "string" }
                            gaze        = [ordered]@{ type = "string" }
                            garment     = [ordered]@{ type = "string" }
                            extra       = [ordered]@{ type = "string" }
                        }
                    }
                    description = [ordered]@{ type = "string" }
                }
            }
            negative = [ordered]@{
                type = "object"
                additionalProperties = $false
                required = @("presets", "general")
                properties = [ordered]@{
                    presets = $strArr
                    general = $strArr
                }
            }
        }
    }
}

function Invoke-RunMagicPrompt {
    $hasAnyImg = -not [string]::IsNullOrEmpty($script:MagicImageB64)

    # Standalone Tagger mode when no model is loaded
    if ($script:MagicState -eq "Off") {
        if (-not $hasAnyImg) {
            [System.Windows.MessageBox]::Show("Attach an image to run the Tagger, or activate a model first.", "Magic Prompt", "OK", "Information") | Out-Null
            return
        }

        $script:MagicState = "Generating"
        $script:MagicGenStartUtc = [DateTime]::UtcNow
        $script:MagicGenStatusText.Text = "Running WD EVA02 tagger (standalone)..."
        $script:MagicStatusLabel.Text = "STATUS: Running Tagger..."
        Update-MagicUiState

        $tmpImg = "$env:TEMP\pd_tagger_input.jpg"
        [System.IO.File]::WriteAllBytes($tmpImg, [Convert]::FromBase64String($script:MagicImageB64))
        $taggerScript = Join-Path $script:MagicBackendDir "Tagger\tag_image.py"
        $rawOut = Invoke-MagicTaggerResponsive -ScriptPath $taggerScript -ImagePath $tmpImg -StatusPrefix "Running WD EVA02 tagger"
        [System.IO.File]::WriteAllText("$env:TEMP\pd_pass1_raw.txt", $rawOut, [System.Text.Encoding]::UTF8)
        $rawTags = (($rawOut -split "`r?`n") | Where-Object { $_ -match '^(RATING|CHARACTER|GENERAL):' }) -join "`r`n"
        [System.IO.File]::WriteAllText("$env:TEMP\pd_pass1_filtered.txt", $rawTags, [System.Text.Encoding]::UTF8)

        $script:MagicState = "Off"
        Update-MagicUiState

        if ([string]::IsNullOrWhiteSpace($rawTags)) {
            $lastErr = (($rawOut -split "`r?`n") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 1)
            $script:MagicGenStatusText.Text = if ($lastErr) { "Tagger error: $lastErr" } else { "Tagger returned empty output." }
            return
        }

        Set-Clipboard -Value $rawTags
        $script:MagicGenStatusText.Text = "Tagger complete (copied to clipboard & saved to pd_pass1_raw.txt)."
        [System.Windows.MessageBox]::Show("WD EVA02 Tagger Output (copied to clipboard):`r`n`r`n$rawTags", "Tagger Result", "OK", "Information") | Out-Null
        return
    }

    if ($script:MagicState -ne "Ready") { return }

    $userText = $script:MagicPromptInput.Text.Trim()
    $modeTaggerOnly = ($null -ne $script:MagicModeTaggerRadio -and $script:MagicModeTaggerRadio.IsChecked -eq $true)
    $modeAiOnly     = ($null -ne $script:MagicModeAiRadio     -and $script:MagicModeAiRadio.IsChecked     -eq $true)
    $modeBoth       = ($null -ne $script:MagicModeBothRadio   -and $script:MagicModeBothRadio.IsChecked   -eq $true)

    if (-not $modeTaggerOnly -and -not $modeAiOnly -and -not $modeBoth) {
        $modeTaggerOnly = $true
    }

    $hasImg = $hasAnyImg -and ($modeTaggerOnly -or ($script:MagicVisionLoaded -and ($modeAiOnly -or $modeBoth)))
    if ([string]::IsNullOrWhiteSpace($userText) -and -not $hasImg) {
        [System.Windows.MessageBox]::Show("Enter a plain-English scene description or attach an image first.", "Magic Prompt", "OK", "Information") | Out-Null
        return
    }

    if ([string]::IsNullOrWhiteSpace($userText) -and $hasImg) {
        $userText = "Analyze this attached image literally and without omission or censorship. Translate it into a complete structured Anima/Gelbooru prompt capturing every character, appearance, exact state of dress or nudity, exposed anatomy, sexual acts or physical interactions if present, outfit details, pose, expression, spatial placement, framing, background, lighting, and an accurate natural-language description."
    }

    # Refresh validator index in case Custom Tags were edited during session
    Sync-MagicValidatorIndex

    $sysMsg = [ordered]@{ role = "system"; content = (Get-MagicSystemPrompt) }
    $hasOverrideText = $hasImg -and (-not [string]::IsNullOrWhiteSpace($script:MagicPromptInput.Text))

    $script:MagicTwoPassPending  = $false
    $script:MagicTwoPassStage    = 0
    $script:MagicTwoPassUserText = $userText
    $script:MagicHasOverrideText = $hasOverrideText
    $script:MagicPass1Filtered   = ""

    if (-not $hasImg) {
        $usrMsg = [ordered]@{ role = "user"; content = $userText }
    } elseif ($modeAiOnly) {
        $usrMsg = [ordered]@{
            role = "user"
            content = @(
                [ordered]@{ type = "image_url"; image_url = [ordered]@{ url = "data:image/jpeg;base64,$($script:MagicImageB64)" } },
                [ordered]@{ type = "text"; text = $userText }
            )
        }
        $script:MagicGenStatusText.Text = "Running AI Model Only (Vision)... (0.0s)"
        $script:MagicStatusLabel.Text   = "STATUS: Running AI Vision..."
    } else {
        # Tagger Only or Tagger + AI Combined: run WD EVA02 tagger first
        $script:MagicState              = "Generating"
        $script:MagicGenStartUtc        = [DateTime]::UtcNow
        $script:MagicGenStatusText.Text = "Pass 1/2: Running WD EVA02 tagger... (0.0s)"
        $script:MagicStatusLabel.Text   = "STATUS: Pass 1/2 (Tagger)..."
        Update-MagicUiState

        $tmpImg = "$env:TEMP\pd_tagger_input.jpg"
        [System.IO.File]::WriteAllBytes($tmpImg, [Convert]::FromBase64String($script:MagicImageB64))

        $taggerScript = Join-Path $script:MagicBackendDir "Tagger\tag_image.py"
        $rawOut = Invoke-MagicTaggerResponsive -ScriptPath $taggerScript -ImagePath $tmpImg -StatusPrefix "Pass 1/2: Running WD EVA02 tagger"
        [System.IO.File]::WriteAllText("$env:TEMP\pd_pass1_raw.txt", $rawOut, [System.Text.Encoding]::UTF8)
        $rawTags = (($rawOut -split "`r?`n") | Where-Object { $_ -match '^(RATING|CHARACTER|GENERAL):' }) -join "`r`n"
        [System.IO.File]::WriteAllText("$env:TEMP\pd_pass1_filtered.txt", $rawTags, [System.Text.Encoding]::UTF8)

        if ([string]::IsNullOrWhiteSpace($rawTags)) {
            $script:MagicState = "Ready"
            Update-MagicUiState
            $lastErr = (($rawOut -split "`r?`n") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 1)
            $script:MagicGenStatusText.Text = if ($lastErr) { "Tagger error: $lastErr" } else { "Tagger returned empty output." }
            return
        }

        $pHeader = if ($hasOverrideText) {
            "PRIMARY USER REQUEST (HIGHEST PRIORITY - OVERRIDES TAGGER DETAILS BELOW):"
        } else {
            "TASK INSTRUCTION:"
        }
        $pRule = if ($hasOverrideText) {
            "- Follow the primary user request for any changed clothing, nudity, expression, pose, or background. Keep non-conflicting tags from the tagger list."
        } else {
            "- Preserve every relevant tag from the WD EVA02 tagger output faithfully in the JSON fields and write a literal description sentence matching those tags."
        }

        $tagPrompt = @"
$pHeader
$userText

PASS 1 - WD EVA02 TAGGER OUTPUT (exact ground-truth tags detected in image):
$rawTags

TASK:
Output the final JSON object using the above tagger output.
$pRule
- Do NOT drop, soften, or omit specific detected tags.
- Ensure the final "description" sentence matches the final tags only.
"@

        if ($modeBoth -and $script:MagicVisionLoaded) {
            $usrMsg = [ordered]@{
                role = "user"
                content = @(
                    [ordered]@{ type = "image_url"; image_url = [ordered]@{ url = "data:image/jpeg;base64,$($script:MagicImageB64)" } },
                    [ordered]@{ type = "text"; text = $tagPrompt }
                )
            }
            $script:MagicGenStatusText.Text = "Pass 2/2: Tagger + AI Vision -> JSON... (0.0s)"
            $script:MagicStatusLabel.Text   = "STATUS: Pass 2/2 (Combined)..."
        } else {
            $usrMsg = [ordered]@{ role = "user"; content = $tagPrompt }
            $script:MagicGenStatusText.Text = "Pass 2/2: Formatting JSON from tags... (0.0s)"
            $script:MagicStatusLabel.Text   = "STATUS: Pass 2/2 (JSON)..."
        }
    }
    $payloadStrict = [ordered]@{
        model             = "local"
        messages          = @($sysMsg, $usrMsg)
        temperature       = 0.4
        top_p             = 0.85
        rep_pen           = 1.12
        rep_pen_range     = 512
        rep_pen_slope     = 0.7
        frequency_penalty = 0.0
        presence_penalty  = 0.0
        max_tokens        = 1536
        stream            = $false
        response_format   = [ordered]@{
            type = "json_schema"
            json_schema = [ordered]@{
                name   = "magic_prompt"
                strict = $true
                schema = (Get-MagicJsonSchema)
            }
        }
    }

    $payloadFallback = [ordered]@{
        model             = "local"
        messages          = @($sysMsg, $usrMsg)
        temperature       = 0.4
        top_p             = 0.85
        rep_pen           = 1.12
        rep_pen_range     = 512
        rep_pen_slope     = 0.7
        frequency_penalty = 0.0
        presence_penalty  = 0.0
        max_tokens        = 1536
        stream            = $false
        response_format   = [ordered]@{ type = "json_object" }
    }

    $jsonStrict   = $payloadStrict   | ConvertTo-Json -Depth 14 -Compress
    $script:MagicLastPayloadNoSchema = $payloadFallback | ConvertTo-Json -Depth 14 -Compress
    $script:MagicRetryNoSchema = $false

    $script:MagicState = "Generating"
    $script:MagicGenStartUtc = [DateTime]::UtcNow
    $script:MagicGenStatusText.Text = "Generating structured prompt... (0.0s)"
    $script:MagicStatusLabel.Text = "STATUS: Generating..."
    Update-MagicUiState

    $script:MagicGenWorker.StartPostJson("$($script:MagicBaseUrl)/v1/chat/completions", $jsonStrict, 180000)
    $script:MagicGenTimer.Start()
}

# ==============================================================================
# RESPONSE PARSING, VALIDATION & PRE-COMMIT REVIEW POPUP
# ==============================================================================
function Extract-MagicJsonFromReply([string]$RawResponse) {
    $envelope = $RawResponse | ConvertFrom-Json
    if ($null -eq $envelope.choices -or $envelope.choices.Count -eq 0) {
        throw "Backend returned no choices."
    }
    $content = [string]$envelope.choices[0].message.content
    $script:MagicLastRawReply = $content
    if ([string]::IsNullOrWhiteSpace($content)) {
        throw "Model returned empty content."
    }

    # Strip accidental <think>...</think> blocks or markdown fences
    $clean = [regex]::Replace($content, '(?s)<think>.*?</think>', '').Trim()
    $clean = [regex]::Replace($clean, '^```(?:json)?\s*', '')
    $clean = [regex]::Replace($clean, '\s*```$', '').Trim()

    $startIdx = $clean.IndexOf('{')
    $endIdx   = $clean.LastIndexOf('}')
    if ($startIdx -lt 0 -or $endIdx -le $startIdx) {
        throw "Model reply did not contain a valid JSON object."
    }
    $jsonSlice = $clean.Substring($startIdx, ($endIdx - $startIdx + 1))
    try {
        return ($jsonSlice | ConvertFrom-Json)
    } catch {
        $repaired = $jsonSlice
        # 1. Remove trailing commas before } or ]
        $repaired = [regex]::Replace($repaired, ',\s*([}\]])', '$1')
        # 2. Collapse extra closing braces right before a property key (e.g., } } "characters":)
        $repaired = [regex]::Replace($repaired, '(?:\}\s*){2,}(?="[^"]+"\s*:)', '}, ')
        # 3. Insert missing comma between } or ] and the next property key
        $repaired = [regex]::Replace($repaired, '([}\]])\s*(?="[^"]+"\s*:)', '$1, ')
        # 4. Insert missing comma between adjacent objects } {
        $repaired = [regex]::Replace($repaired, '\}\s*(?=\{)', '}, ')
        # 5. Clean up any double commas created by overlapping fixes
        $repaired = [regex]::Replace($repaired, ',\s*,+', ',')
        $repaired = [regex]::Replace($repaired, ',\s*([}\]])', '$1')
        # 6. Auto-close any missing ] or } at the end (string-aware)
        $stack = New-Object System.Collections.Generic.List[char]
        $inStr = $false
        $esc = $false
        foreach ($ch in $repaired.ToCharArray()) {
            if ($inStr) {
                if ($esc) { $esc = $false }
                elseif ($ch -eq '\') { $esc = $true }
                elseif ($ch -eq '"') { $inStr = $false }
            } else {
                if ($ch -eq '"') { $inStr = $true }
                elseif ($ch -eq '{') { $stack.Add('}') }
                elseif ($ch -eq '[') { $stack.Add(']') }
                elseif (($ch -eq '}' -or $ch -eq ']') -and $stack.Count -gt 0 -and $stack[$stack.Count - 1] -eq $ch) {
                    $stack.RemoveAt($stack.Count - 1)
                }
            }
        }
        if ($inStr) { $repaired += '"' }
        for ($i = $stack.Count - 1; $i -ge 0; $i--) {
            $repaired += $stack[$i]
        }
        return ($repaired | ConvertFrom-Json)
    }
}

function Validate-MagicTagArray {
    param(
        $RawArray,
        [int]$DefaultCategory = 0,
        [bool]$IsArtist = $false,
        [bool]$AllowBuiltin = $false,
        [System.Collections.Generic.HashSet[string]]$SharedSeen = $null
    )
    $out = New-Object System.Collections.ArrayList
    if ($null -ne $SharedSeen) { $seen = $SharedSeen } else { $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase) }
    $incDep = [bool]$script:Config.IncludeDeprecated
    $strict = [bool]$script:MagicStrictCheck.IsChecked

    foreach ($raw in @($RawArray)) {
        $s = [string]$raw
        if ([string]::IsNullOrWhiteSpace($s)) { continue }
        # Split if model accidentally crammed comma-separated tags into one element
        foreach ($piece in ($s -split ',')) {
            $p = $piece.Trim()
            if ([string]::IsNullOrWhiteSpace($p)) { continue }
            $vr = $script:MagicValidator.Validate($p, $DefaultCategory, $IsArtist, $AllowBuiltin, $incDep)
            if ([string]::IsNullOrWhiteSpace($vr.CanonicalTag)) { continue }
            $dedupKey = Normalize-TagKey $vr.CanonicalTag
            if (-not $seen.Add($dedupKey)) { continue }

            $keepByDefault = if ($vr.IsValid) { $true } else { -not $strict }
            [void]$out.Add([PSCustomObject]@{
                RawTag       = $vr.RawTag
                CanonicalTag = $vr.CanonicalTag
                Category     = $vr.Category
                IsValid      = $vr.IsValid
                MatchType    = $vr.MatchType
                Keep         = $keepByDefault
                CheckBox     = $null
            })
        }
    }
    return $out
}

function Build-ValidatedMagicPlan($ParsedObj) {
    $seenGlobal = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $seenNeg    = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $plan = [PSCustomObject]@{
        Meta = @{
            Quality  = Validate-MagicTagArray -RawArray $ParsedObj.meta.quality   -DefaultCategory 5 -AllowBuiltin $true -SharedSeen $seenGlobal
            MetaTags = Validate-MagicTagArray -RawArray $ParsedObj.meta.meta_tags -DefaultCategory 5 -AllowBuiltin $true -SharedSeen $seenGlobal
            Artists  = Validate-MagicTagArray -RawArray $ParsedObj.meta.artists   -DefaultCategory 1 -IsArtist $true -SharedSeen $seenGlobal
        }
        Characters = (New-Object System.Collections.ArrayList)
        Composition = @{
            Framing    = Validate-MagicTagArray -RawArray $ParsedObj.composition.framing    -DefaultCategory 0 -SharedSeen $seenGlobal
            Background = Validate-MagicTagArray -RawArray $ParsedObj.composition.background -DefaultCategory 0 -SharedSeen $seenGlobal
            NL = @{
                Scene       = if ($ParsedObj.composition.nl) { [string]$ParsedObj.composition.nl.scene } else { "" }
                Lighting    = if ($ParsedObj.composition.nl) { [string]$ParsedObj.composition.nl.lighting } else { "" }
                Atmosphere  = if ($ParsedObj.composition.nl) { [string]$ParsedObj.composition.nl.atmosphere } else { "" }
                Camera      = if ($ParsedObj.composition.nl) { [string]$ParsedObj.composition.nl.camera } else { "" }
                Interaction = if ($ParsedObj.composition.nl) { [string]$ParsedObj.composition.nl.interaction } else { "" }
                Gaze        = if ($ParsedObj.composition.nl) { [string]$ParsedObj.composition.nl.gaze } else { "" }
                Garment     = if ($ParsedObj.composition.nl) { [string]$ParsedObj.composition.nl.garment } else { "" }
                Extra       = if ($ParsedObj.composition.nl) { [string]$ParsedObj.composition.nl.extra } else { "" }
            }
            Description = [string]$ParsedObj.composition.description
        }
        Negative = @{
            Presets = Validate-MagicTagArray -RawArray $ParsedObj.negative.presets -DefaultCategory 0 -AllowBuiltin $true -SharedSeen $seenNeg
            General = Validate-MagicTagArray -RawArray $ParsedObj.negative.general -DefaultCategory 0 -AllowBuiltin $true -SharedSeen $seenNeg
        }
    }

    $rawChars = @($ParsedObj.characters)
    if ($rawChars.Count -eq 0) {
        $rawChars = @([PSCustomObject]@{ name = "Character 1"; gender = "girl"; position = "none"; target_char_index = -1 })
    }

    $idx = 1
    foreach ($rc in $rawChars) {
        $nm = [string]$rc.name
        if ([string]::IsNullOrWhiteSpace($nm)) { $nm = "Character $idx" }
        $gen = [string]$rc.gender
        if ($gen -notin @("girl", "boy", "other", "none")) { $gen = "girl" }
        $pos = [string]$rc.position
        if (-not ($script:PositionOptions -contains $pos)) { $pos = "none" }
        $tgt = -1
        if ($null -ne $rc.target_char_index) { [void][int]::TryParse([string]$rc.target_char_index, [ref]$tgt) }

        $seenChar = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase); $seenChar.UnionWith($seenGlobal)
        [void]$plan.Characters.Add([PSCustomObject]@{
            Name            = $nm
            Gender          = $gen
            Position        = $pos
            TargetCharIndex = $tgt
            Character       = Validate-MagicTagArray -RawArray $rc.character  -DefaultCategory 4 -SharedSeen $seenChar
            Series          = Validate-MagicTagArray -RawArray $rc.series     -DefaultCategory 3 -SharedSeen $seenChar
            Body            = Validate-MagicTagArray -RawArray $rc.body       -DefaultCategory 0 -SharedSeen $seenChar
            Hair            = Validate-MagicTagArray -RawArray $rc.hair       -DefaultCategory 0 -SharedSeen $seenChar
            Face            = Validate-MagicTagArray -RawArray $rc.face       -DefaultCategory 0 -SharedSeen $seenChar
            Outfit          = Validate-MagicTagArray -RawArray $rc.outfit     -DefaultCategory 0 -SharedSeen $seenChar
            Pose            = Validate-MagicTagArray -RawArray $rc.pose       -DefaultCategory 0 -SharedSeen $seenChar
            Expression      = Validate-MagicTagArray -RawArray $rc.expression -DefaultCategory 0 -SharedSeen $seenChar
        })
        $idx++
    }
    return $plan
}

function Show-MagicReviewDialog($Plan) {
    $dlg = New-Object System.Windows.Window
    $dlg.Title = "Magic Prompt - Pre-Commit Review"
    $dlg.Width = 960
    $dlg.Height = 760
    $dlg.MinWidth = 760
    $dlg.MinHeight = 520
    $dlg.WindowStartupLocation = "CenterOwner"
    $dlg.Background = $script:Brushes.BgMain
    $dlg.Foreground = $script:Brushes.TextMain
    if ($script:MainWindow -and $script:MainWindow.IsLoaded) { $dlg.Owner = $script:MainWindow }

    $rootGrid = New-Object System.Windows.Controls.Grid
    $r0 = New-Object System.Windows.Controls.RowDefinition; $r0.Height = "Auto"
    $r1 = New-Object System.Windows.Controls.RowDefinition; $r1.Height = "*"
    $r2 = New-Object System.Windows.Controls.RowDefinition; $r2.Height = "Auto"
    [void]$rootGrid.RowDefinitions.Add($r0)
    [void]$rootGrid.RowDefinitions.Add($r1)
    [void]$rootGrid.RowDefinitions.Add($r2)

    $allValidItems   = New-Object System.Collections.ArrayList
    $allInvalidItems = New-Object System.Collections.ArrayList

    # Helper to render a validated tag group
    $BuildTagGroup = {
        param([string]$GroupLabel, $ItemList, $ParentPanel)
        $subStack = New-Object System.Windows.Controls.StackPanel
        $subStack.Margin = "0,0,0,7"

        $lbl = New-Object System.Windows.Controls.TextBlock
        $lbl.Text = $GroupLabel
        $lbl.Foreground = $script:Brushes.TextMuted
        $lbl.FontSize = 11.5
        $lbl.FontWeight = "SemiBold"
        $lbl.Margin = "0,0,0,4"
        [void]$subStack.Children.Add($lbl)

        $wp = New-Object System.Windows.Controls.WrapPanel
        if ($ItemList.Count -eq 0) {
            $em = New-Object System.Windows.Controls.TextBlock
            $em.Text = "(none)"
            $em.Foreground = $script:Brushes.TextGhost
            $em.FontStyle = "Italic"
            $em.FontSize = 11.5
            [void]$wp.Children.Add($em)
        } else {
            foreach ($it in $ItemList) {
                $pill = New-Object System.Windows.Controls.Border
                $pill.CornerRadius = "4"
                $pill.Padding = "7,3"
                $pill.Margin = "0,0,6,5"
                $pill.BorderThickness = "1"

                $cb = New-Object System.Windows.Controls.CheckBox
                $cb.IsChecked = [bool]$it.Keep
                $cb.FontSize = 11.5
                $cb.VerticalAlignment = "Center"
                $cb.Tag = $it
                $cb.Add_Click({ param($s, $e); $s.Tag.Keep = [bool]$s.IsChecked })
                $it.CheckBox = $cb

                if ($it.IsValid) {
                    $pill.Background = $script:Brushes.BgChip
                    $pill.BorderBrush = if ($it.MatchType -eq "custom") { $script:Brushes.BorderAcc } else { $script:Brushes.BorderSub }
                    $cb.Foreground = $script:Brushes.TextMain
                    $tagText = if ($it.MatchType -eq "custom") { "[CUSTOM] $($it.CanonicalTag)" } else { $it.CanonicalTag }
                    $cb.Content = $tagText
                    $cb.ToolTip = "Validated ($($it.MatchType)) | Raw: $($it.RawTag)"
                    [void]$allValidItems.Add($it)
                } else {
                    $pill.Background = Get-Brush "#2E1C20"
                    $pill.BorderBrush = Get-Brush "#B84A4A"
                    $cb.Foreground = Get-Brush "#FCA5A5"
                    $cb.Content = "[?] $($it.RawTag)"
                    $cb.ToolTip = "Not found in gelbooru_tags.jsonl or custom_tags.csv - check to force-keep anyway"
                    [void]$allInvalidItems.Add($it)
                }

                $pill.Child = $cb
                [void]$wp.Children.Add($pill)
            }
        }
        [void]$subStack.Children.Add($wp)
        [void]$ParentPanel.Children.Add($subStack)
    }

    $BuildCard = {
        param([string]$CardTitle, [string]$AccentHex = "#7C5CFF")
        $b = New-Object System.Windows.Controls.Border
        $b.Background = $script:Brushes.BgCard
        $b.BorderBrush = $script:Brushes.BorderSub
        $b.BorderThickness = "1"
        $b.CornerRadius = "6"
        $b.Padding = "12"
        $b.Margin = "0,0,0,10"

        $sp = New-Object System.Windows.Controls.StackPanel
        $hdr = New-Object System.Windows.Controls.TextBlock
        $hdr.Text = $CardTitle
        $hdr.FontSize = 13.5
        $hdr.FontWeight = "Bold"
        $hdr.Foreground = Get-Brush $AccentHex
        $hdr.Margin = "0,0,0,8"
        [void]$sp.Children.Add($hdr)
        $b.Child = $sp
        return @{ Card = $b; Body = $sp }
    }

    $scroll = New-Object System.Windows.Controls.ScrollViewer
    $scroll.VerticalScrollBarVisibility = "Auto"
    $scroll.Padding = "14"
    $bodyStack = New-Object System.Windows.Controls.StackPanel

    # 1. Meta Card
    if ([bool]$script:MagicFillMetaCheck.IsChecked) {
        $cMeta = & $BuildCard "META & ARTISTS" "#7C5CFF"
        & $BuildTagGroup "Quality / Score / Year / Safety" $Plan.Meta.Quality  $cMeta.Body
        & $BuildTagGroup "Meta Tags"                       $Plan.Meta.MetaTags $cMeta.Body
        & $BuildTagGroup "Artists (auto @)"                $Plan.Meta.Artists  $cMeta.Body
        [void]$bodyStack.Children.Add($cMeta.Card)
    }

    # 2. Characters Cards
    for ($ci = 0; $ci -lt $Plan.Characters.Count; $ci++) {
        $ch = $Plan.Characters[$ci]
        $posTxt = $ch.Position
        if ($ch.TargetCharIndex -ge 0 -and $ch.TargetCharIndex -lt $Plan.Characters.Count -and $ch.TargetCharIndex -ne $ci) {
            $posTxt = "$posTxt -> $($Plan.Characters[$ch.TargetCharIndex].Name)"
        }
        $cChar = & $BuildCard "CHARACTER $($ci + 1): $($ch.Name)  [Subject: $($ch.Gender) | Pos: $posTxt]" "#38BDF8"
        & $BuildTagGroup "Character"  $ch.Character  $cChar.Body
        & $BuildTagGroup "Series"     $ch.Series     $cChar.Body
        & $BuildTagGroup "Body"       $ch.Body       $cChar.Body
        & $BuildTagGroup "Hair"       $ch.Hair       $cChar.Body
        & $BuildTagGroup "Face"       $ch.Face       $cChar.Body
        & $BuildTagGroup "Outfit"     $ch.Outfit     $cChar.Body
        & $BuildTagGroup "Pose"       $ch.Pose       $cChar.Body
        & $BuildTagGroup "Expression" $ch.Expression $cChar.Body
        [void]$bodyStack.Children.Add($cChar.Card)
    }

    # 3. Composition & NL Card
    $cComp = & $BuildCard "COMPOSITION & NATURAL LANGUAGE" "#A78BFA"
    & $BuildTagGroup "Framing / Camera"      $Plan.Composition.Framing    $cComp.Body
    & $BuildTagGroup "Background / Lighting" $Plan.Composition.Background $cComp.Body

    $reviewDescBox = $null
    if ([bool]$script:MagicFillNLCheck.IsChecked) {
        $nlSummary = New-Object System.Collections.Generic.List[string]
        foreach ($k in @("Scene","Lighting","Atmosphere","Camera","Interaction","Gaze","Garment","Extra")) {
            $val = $Plan.Composition.NL[$k]
            if (-not [string]::IsNullOrWhiteSpace($val)) { $nlSummary.Add("${k}: $val") }
        }
        if ($nlSummary.Count -gt 0) {
            $nlTxt = New-Object System.Windows.Controls.TextBlock
            $nlTxt.Text = "NL Fields:  " + ($nlSummary -join "  |  ")
            $nlTxt.TextWrapping = "Wrap"
            $nlTxt.Foreground = $script:Brushes.TextMuted
            $nlTxt.FontSize = 11.5
            $nlTxt.Margin = "0,4,0,6"
            [void]$cComp.Body.Children.Add($nlTxt)
        }

        $dLbl = New-Object System.Windows.Controls.TextBlock
        $dLbl.Text = "Final Description (editable before applying):"
        $dLbl.Foreground = $script:Brushes.TextMuted
        $dLbl.FontSize = 11.5
        $dLbl.Margin = "0,2,0,4"
        [void]$cComp.Body.Children.Add($dLbl)

        $reviewDescBox = New-Object System.Windows.Controls.TextBox
        $reviewDescBox.Text = $Plan.Composition.Description
        $reviewDescBox.AcceptsReturn = $true
        $reviewDescBox.TextWrapping = "Wrap"
        $reviewDescBox.MinHeight = 68
        $reviewDescBox.Background = $script:Brushes.BgInput
        $reviewDescBox.Foreground = $script:Brushes.TextMain
        $reviewDescBox.CaretBrush = $script:Brushes.TextMain
        $reviewDescBox.BorderBrush = $script:Brushes.BorderSub
        $reviewDescBox.Padding = "7,5"
        $reviewDescBox.FontSize = 12
        [void]$cComp.Body.Children.Add($reviewDescBox)
    }
    [void]$bodyStack.Children.Add($cComp.Card)

    # 4. Negative Card
    if ([bool]$script:MagicFillNegCheck.IsChecked) {
        $cNeg = & $BuildCard "NEGATIVE PROMPT" "#F87171"
        & $BuildTagGroup "Negative Presets / Safeguards" $Plan.Negative.Presets $cNeg.Body
        & $BuildTagGroup "General Negative Tags"         $Plan.Negative.General $cNeg.Body
        [void]$bodyStack.Children.Add($cNeg.Card)
    }

    $scroll.Content = $bodyStack
    [System.Windows.Controls.Grid]::SetRow($scroll, 1)
    [void]$rootGrid.Children.Add($scroll)

    # Top Header Banner
    $topBar = New-Object System.Windows.Controls.Border
    $topBar.Background = $script:Brushes.BgCard
    $topBar.BorderBrush = $script:Brushes.BorderSub
    $topBar.BorderThickness = "0,0,0,1"
    $topBar.Padding = "14,10"

    $topDock = New-Object System.Windows.Controls.DockPanel
    $sumText = New-Object System.Windows.Controls.TextBlock
    $sumText.Text = "$($Plan.Characters.Count) Character(s)  |  $($allValidItems.Count) Validated Tag(s)  |  $($allInvalidItems.Count) Unrecognized Tag(s)"
    $sumText.FontWeight = "SemiBold"
    $sumText.FontSize = 13
    $sumText.Foreground = $script:Brushes.TextMain
    $sumText.VerticalAlignment = "Center"
    [System.Windows.Controls.DockPanel]::SetDock($sumText, "Left")
    [void]$topDock.Children.Add($sumText)

    $quickBtns = New-Object System.Windows.Controls.StackPanel
    $quickBtns.Orientation = "Horizontal"
    $btnChkValid   = New-SmallButton -Text "Only Valid" -Height 24
    $btnChkAll     = New-SmallButton -Text "Check All"  -Height 24
    $btnUnchkInval = New-SmallButton -Text "Uncheck Unrecognized" -Height 24
    $btnChkValid.Margin   = "0,0,6,0"
    $btnChkAll.Margin     = "0,0,6,0"

    $btnChkValid.Tag = @{ V = $allValidItems; I = $allInvalidItems }
    $btnChkValid.Add_Click({
        param($s, $e)
        foreach ($x in $s.Tag.V) { $x.Keep = $true;  if ($x.CheckBox) { $x.CheckBox.IsChecked = $true } }
        foreach ($x in $s.Tag.I) { $x.Keep = $false; if ($x.CheckBox) { $x.CheckBox.IsChecked = $false } }
    })
    $btnChkAll.Tag = @{ V = $allValidItems; I = $allInvalidItems }
    $btnChkAll.Add_Click({
        param($s, $e)
        foreach ($x in $s.Tag.V) { $x.Keep = $true; if ($x.CheckBox) { $x.CheckBox.IsChecked = $true } }
        foreach ($x in $s.Tag.I) { $x.Keep = $true; if ($x.CheckBox) { $x.CheckBox.IsChecked = $true } }
    })
    $btnUnchkInval.Tag = $allInvalidItems
    $btnUnchkInval.Add_Click({
        param($s, $e)
        foreach ($x in $s.Tag) { $x.Keep = $false; if ($x.CheckBox) { $x.CheckBox.IsChecked = $false } }
    })

    foreach ($b in @($btnChkValid, $btnChkAll, $btnUnchkInval)) { [void]$quickBtns.Children.Add($b) }
    [System.Windows.Controls.DockPanel]::SetDock($quickBtns, "Right")
    [void]$topDock.Children.Add($quickBtns)
    $topBar.Child = $topDock
    [System.Windows.Controls.Grid]::SetRow($topBar, 0)
    [void]$rootGrid.Children.Add($topBar)

    # Bottom Action Bar
    $botBar = New-Object System.Windows.Controls.Border
    $botBar.Background = $script:Brushes.BgCard
    $botBar.BorderBrush = $script:Brushes.BorderAcc
    $botBar.BorderThickness = "0,1,0,0"
    $botBar.Padding = "14,10"

    $botDock = New-Object System.Windows.Controls.DockPanel
    $hintLbl = New-Object System.Windows.Controls.TextBlock
    $hintLbl.Text = "Applying will populate your workspace tabs with all checked tags."
    $hintLbl.Foreground = $script:Brushes.TextMuted
    $hintLbl.FontSize = 12
    $hintLbl.VerticalAlignment = "Center"
    [System.Windows.Controls.DockPanel]::SetDock($hintLbl, "Left")
    [void]$botDock.Children.Add($hintLbl)

    $actBtns = New-Object System.Windows.Controls.StackPanel
    $actBtns.Orientation = "Horizontal"
    $btnCancel = New-SmallButton -Text "Cancel" -BgHex "#2A2A38" -Height 30 -Padding "16,2"
    $btnApply  = New-SmallButton -Text "Apply to PromptDesigner" -BgHex "#7C5CFF" -Height 30 -Padding "18,2"
    $btnApply.FontWeight = "SemiBold"
    $btnCancel.Margin = "0,0,8,0"
    $btnCancel.IsCancel = $true

    $btnCancel.Add_Click({ $dlg.DialogResult = $false; $dlg.Close() })
    $btnApply.Add_Click({
        if ($null -ne $reviewDescBox) { $Plan.Composition.Description = $reviewDescBox.Text }
        $dlg.DialogResult = $true
        $dlg.Close()
    })

    [void]$actBtns.Children.Add($btnCancel)
    [void]$actBtns.Children.Add($btnApply)
    [System.Windows.Controls.DockPanel]::SetDock($actBtns, "Right")
    [void]$botDock.Children.Add($actBtns)
    $botBar.Child = $botDock
    [System.Windows.Controls.Grid]::SetRow($botBar, 2)
    [void]$rootGrid.Children.Add($botBar)

    $dlg.Content = $rootGrid
    return ($dlg.ShowDialog() -eq $true)
}

function Apply-MagicPlanToWorkspace($Plan) {
    $ApplyValidatedList = {
        param($ValidatedItems, [System.Collections.ArrayList]$TargetList)
        $TargetList.Clear()
        foreach ($it in $ValidatedItems) {
            if (-not $it.Keep) { continue }
            $txt = if ($it.IsValid) { $it.CanonicalTag } else { $it.RawTag }
            if (-not [string]::IsNullOrWhiteSpace($txt)) {
                [void]$TargetList.Add((New-TagChip -Text $txt -Category $it.Category -Weight 1.0))
            }
        }
    }

    # Clear chip selection safely
    $script:SelectedChip   = $null
    $script:SelectedBoxObj = $null
    Update-WeightBarUI

    # 1. Meta
    if ([bool]$script:MagicFillMetaCheck.IsChecked) {
        & $ApplyValidatedList $Plan.Meta.Quality  $script:State.Meta.Quality
        & $ApplyValidatedList $Plan.Meta.MetaTags $script:State.Meta.MetaTags
        & $ApplyValidatedList $Plan.Meta.Artists  $script:State.Meta.Artists
        & $script:MetaBoxes.Quality.RefreshChips  $script:MetaBoxes.Quality
        & $script:MetaBoxes.MetaTags.RefreshChips $script:MetaBoxes.MetaTags
        & $script:MetaBoxes.Artists.RefreshChips  $script:MetaBoxes.Artists
    }

    # 2. Characters (clear existing lists first so Sync-CharacterTabCount doesn't prompt)
    $targetCount = [Math]::Max(1, [Math]::Min(12, $Plan.Characters.Count))
    foreach ($ch in $script:State.Characters) {
        foreach ($l in @($ch.Character, $ch.Series, $ch.Body, $ch.Hair, $ch.Face, $ch.Outfit, $ch.Pose, $ch.Expression)) { $l.Clear() }
    }
    Sync-CharacterTabCount $targetCount

    for ($i = 0; $i -lt $targetCount; $i++) {
        $src = $Plan.Characters[$i]
        $rec = $script:CharTabRecords[$i]
        $m   = $rec.Model

        $m.Name   = $src.Name
        $m.Gender = $src.Gender
        $m.Position = $src.Position
        $m.TargetCharId = ""

        $rec.TabHeaderText.Text        = $m.Name
        $rec.CompSubTab.Header         = $m.Name
        $rec.GenderCombo.SelectedItem  = $m.Gender
        $rec.PosCombo.SelectedItem     = $m.Position

        & $ApplyValidatedList $src.Character  $m.Character
        & $ApplyValidatedList $src.Series     $m.Series
        & $ApplyValidatedList $src.Body       $m.Body
        & $ApplyValidatedList $src.Hair       $m.Hair
        & $ApplyValidatedList $src.Face       $m.Face
        & $ApplyValidatedList $src.Outfit     $m.Outfit
        & $ApplyValidatedList $src.Pose       $m.Pose
        & $ApplyValidatedList $src.Expression $m.Expression

        foreach ($b in $rec.Boxes.Values) { & $b.RefreshChips $b }
    }

    # Map relational TargetCharIndex -> actual TargetCharId now that all character records exist
    for ($i = 0; $i -lt $targetCount; $i++) {
        $src = $Plan.Characters[$i]
        $m   = $script:CharTabRecords[$i].Model
        if ($script:RelationalPositions.Contains($m.Position) -and $src.TargetCharIndex -ge 0 -and $src.TargetCharIndex -lt $targetCount -and $src.TargetCharIndex -ne $i) {
            $m.TargetCharId = $script:CharTabRecords[$src.TargetCharIndex].Model.Id
        }
    }

    # 3. Composition & Natural Language
    & $ApplyValidatedList $Plan.Composition.Framing    $script:State.Composition.Framing
    & $ApplyValidatedList $Plan.Composition.Background $script:State.Composition.Background
    & $script:CompBoxes.Framing.RefreshChips    $script:CompBoxes.Framing
    & $script:CompBoxes.Background.RefreshChips $script:CompBoxes.Background

    if ([bool]$script:MagicFillNLCheck.IsChecked) {
        foreach ($k in $script:NLTextBoxes.Keys) {
            $val = [string]$Plan.Composition.NL[$k]
            $script:State.Composition.NL[$k] = $val
            $script:NLTextBoxes[$k].Text = $val
        }
        if (-not [string]::IsNullOrWhiteSpace($Plan.Composition.Description)) {
            $script:State.Composition.Description = $Plan.Composition.Description.Trim()
            $script:DescTextBox.Text = $script:State.Composition.Description
        } else {
            Invoke-AutoGenerateNL
        }
    }

    # 4. Negative
    if ([bool]$script:MagicFillNegCheck.IsChecked) {
        & $ApplyValidatedList $Plan.Negative.Presets $script:State.Negative.Presets
        & $ApplyValidatedList $Plan.Negative.General $script:State.Negative.General
        & $script:NegBoxes.Presets.RefreshChips $script:NegBoxes.Presets
        & $script:NegBoxes.General.RefreshChips $script:NegBoxes.General
    }

    # Clear manual subject count override so computed counts reflect new characters
    $script:State.ManualSubjectCount = ""
    $script:ManualSubjTextBox.Text   = ""

    Refresh-AllTargetDropdowns
    Update-AllTabView
    Invoke-CompilePrompts

    # Jump to Positive -> All tab to inspect populated prompt
    $parentTc = $script:MainWindow.FindName("ParentTabControl")
    if ($null -ne $parentTc) { $parentTc.SelectedIndex = 0 }
    if ($null -ne $script:PosSubTabs) { $script:PosSubTabs.SelectedIndex = 0 }
}

# ==============================================================================
# ASYNC TIMERS (STARTUP HEALTH POLL & GENERATION COMPLETION POLL)
# ==============================================================================
$script:MagicPollTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:MagicPollTimer.Interval = [TimeSpan]::FromMilliseconds(500)
$script:MagicPollTimer.Add_Tick({
    if ($script:MagicState -ne "Loading") {
        $script:MagicPollTimer.Stop()
        return
    }

    $elapsed = [int]([DateTime]::UtcNow - $script:MagicLoadStartUtc).TotalSeconds
    $mName = if ($script:MagicActiveModel) { $script:MagicActiveModel.Name } else { "model" }
    $script:MagicStatusLabel.Text = "STATUS: Loading $mName into VRAM... (${elapsed}s)"
    $script:MagicLogBox.Text = $script:MagicHost.GetLogs()

    # Catch premature crash / OOM
    if (-not $script:MagicHost.IsRunning) {
        $code = $script:MagicHost.ExitCode
        $logs = $script:MagicHost.GetLogs()
        Stop-MagicBackend
        $script:MagicLogBox.Text = $logs
        $script:MagicLogExpander.IsExpanded = $true
        [System.Windows.MessageBox]::Show(
            "koboldcpp.exe exited unexpectedly while loading (exit code $code).`r`nCheck the Backend Log below for details (e.g., CUDA OOM or mismatched mmproj).",
            "Magic Prompt - Load Failed",
            "OK",
            "Error"
        ) | Out-Null
        return
    }

    if ($script:MagicHealthWorker.IsDone) {
        if ($script:MagicHealthWorker.Success -and $script:MagicHealthWorker.StatusCode -eq 200) {
            $script:MagicPollTimer.Stop()
            $script:MagicState = "Ready"
            Update-MagicGpuInfo
            Update-MagicUiState
            return
        }
    }

    if (-not $script:MagicHealthWorker.IsBusy) {
        $script:MagicHealthWorker.StartGet("$($script:MagicBaseUrl)/v1/models", 800)
    }
})

$script:MagicGenTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:MagicGenTimer.Interval = [TimeSpan]::FromMilliseconds(200)
$script:MagicGenTimer.Add_Tick({
    if ($script:MagicState -ne "Generating") {
        $script:MagicGenTimer.Stop()
        return
    }

    $elapsed = ([DateTime]::UtcNow - $script:MagicGenStartUtc).TotalSeconds
    if ($script:MagicTwoPassStage -eq 1) {
        $script:MagicGenStatusText.Text = "Pass 1/2: Reading reference image... ($($elapsed.ToString('0.0', $script:InvCulture))s)"
    } elseif ($script:MagicTwoPassStage -eq 2) {
        $script:MagicGenStatusText.Text = "Pass 2/2: Applying edits to JSON... ($($elapsed.ToString('0.0', $script:InvCulture))s)"
    } else {
        $script:MagicGenStatusText.Text = "Generating structured prompt... ($($elapsed.ToString('0.0', $script:InvCulture))s)"
    }

    if (-not $script:MagicHost.IsRunning) {
        $script:MagicGenTimer.Stop()
        $logs = $script:MagicHost.GetLogs()
        Stop-MagicBackend
        $script:MagicLogBox.Text = $logs
        $script:MagicLogExpander.IsExpanded = $true
        [System.Windows.MessageBox]::Show("koboldcpp.exe stopped unexpectedly during generation. Check the Backend Log.", "Magic Prompt Error", "OK", "Error") | Out-Null
        return
    }

    if (-not $script:MagicGenWorker.IsDone) { return }
    $script:MagicGenTimer.Stop()
    $script:MagicLogBox.Text = $script:MagicHost.GetLogs()

    # Two-Pass handoff: Pass 1 (vision extraction) -> Pass 2 (text-only edit & JSON)
    if ($script:MagicTwoPassPending -and $script:MagicTwoPassStage -eq 1) {
        $script:MagicTwoPassPending = $false
        if (-not $script:MagicGenWorker.Success) {
            $script:MagicTwoPassStage = 0
            $script:MagicState = "Ready"
            Update-MagicUiState
            $script:MagicGenStatusText.Text = "Pass 1 failed: $($script:MagicGenWorker.ErrorText)"
            if ($script:MagicGenWorker.ErrorText -ne "Request cancelled.") {
                [System.Windows.MessageBox]::Show("Pass 1 (vision extraction) failed:`r`n$($script:MagicGenWorker.ErrorText)", "Magic Prompt Error", "OK", "Error") | Out-Null
            }
            return
        }

        $p1Text = ""
        try {
            $p1Env = $script:MagicGenWorker.ResponseText | ConvertFrom-Json
            $p1Text = [string]$p1Env.choices[0].message.content
        } catch {
            $p1Text = ""
        }

        if ([string]::IsNullOrWhiteSpace($p1Text)) {
            $script:MagicTwoPassStage = 0
            $script:MagicState = "Ready"
            Update-MagicUiState
            $script:MagicGenStatusText.Text = "Pass 1 returned empty description."
            return
        }

        # Deterministic Pass 1 filter: remove conflicting items/sections BEFORE Pass 2 sees them
        $uLow = ([string]$script:MagicTwoPassUserText).ToLowerInvariant()
        $dropAllOutfit  = ($uLow -match '\b(nude|naked|completely bare|no clothes|wearing nothing|full nudity)\b')
        $dropUpper      = ($uLow -match '\b(topless\w*|no top|no shirt|bare chest|exposed breasts|shirtless|bare torso|no upper)\b')
        $dropLower      = ($uLow -match '\b(bottomless|no pants|no skirt|no shorts|no bottoms|no underwear|pantyless)\b')
        $dropExpr       = ($uLow -match '\b(angry|mad|furious|embarrassed|blush|blushing|crying|tears|sad|scared|terrified|shocked|surprised|smug|frowning|frown|pouting|pout|smiling|smile|grin|grinning|laughing|ahegao|annoyed|neutral|stoic|serious|determined|expressionless|scowling|screaming|yelling)\b')
        $dropPose       = ($uLow -match '\b(sitting|standing|kneeling|lying|squatting|leaning|running|jumping|walking|all fours|bent over|arms up|looking back|from behind)\b')
        $dropBg         = ($uLow -match '\b(white background|black background|plain background|transparent background|beach|bedroom|forest|city|park|street|classroom|kitchen|outdoors|indoors)\b')

        $singleRemovals = @()
        foreach ($m in [regex]::Matches($uLow, '\b(?:no|remove|without)\s+([a-z]+)\b')) {
            $w = $m.Groups[1].Value
            if ($w -notin @("top","shirt","pants","skirt","shorts","bottoms","underwear","clothes","expression","pose","background")) {
                $singleRemovals += [regex]::Escape($w)
            }
        }

        $upperRe = '\b(shirt|blouse|turtleneck|sweater|hoodie|jacket|coat|vest|tie|necktie|bra|cardigan|uniform|camisole|tank top|tunic|blazer|polo|tee|t-shirt|top|collar)\b'
        $lowerRe = '\b(pants|trousers|jeans|shorts|skirt|leggings|tights|underwear|panties|bottoms|miniskirt|slacks)\b'
        $exprLeakRe = '\b(smil\w*|grin\w*|laugh\w*|calm|composed|serene|enigmatic|happy|cheerful|frown\w*|scowl\w*)\b'

        $curSec = ""
        $filteredLines = New-Object System.Collections.Generic.List[string]
        foreach ($rawLine in ($p1Text -split "\r?\n")) {
            $t = $rawLine.Trim()
            if ([string]::IsNullOrWhiteSpace($t)) { continue }

            # Detect Pass 1 markdown/plain heading
            if ($t -match '^(?:[-*•]+\s+)?(?:#+\s*|\*\*)?(Character/Series|Body/Build|Hair|Face|Outfit|Nudity/Anatomy/Actions|Pose|Expression|Framing/Angle|Background/Lighting)[^:]*:?\*?\*?\s*(.*)$') {
                $curSec = $Matches[1]
                $inlineRest = $Matches[2].Trim()

                if ($dropAllOutfit -and $curSec -eq "Outfit") { continue }
                if ($dropExpr      -and $curSec -eq "Expression") { continue }
                if ($dropPose      -and $curSec -eq "Pose") { continue }
                if ($dropBg        -and $curSec -eq "Background/Lighting") { continue }

                if ([string]::IsNullOrWhiteSpace($inlineRest)) {
                    $filteredLines.Add("${curSec}:")
                    continue
                }
                $t = $inlineRest
                $isHeadingLine = $true
            } else {
                $isHeadingLine = $false
            }

            if ($dropAllOutfit -and $curSec -eq "Outfit") { continue }
            if ($dropExpr      -and $curSec -eq "Expression") { continue }
            if ($dropPose      -and $curSec -eq "Pose") { continue }
            if ($dropBg        -and $curSec -eq "Background/Lighting") { continue }

            if ($curSec -eq "Outfit") {
                # Filter per comma/semicolon clause so inline outfits keep non-conflicting garments
                $clauses = ($t -split '[,;]') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
                $kept = foreach ($c in $clauses) {
                    if ($dropUpper -and ($c -match $upperRe)) { continue }
                    if ($dropLower -and ($c -match $lowerRe)) { continue }
                    if ($singleRemovals.Count -gt 0 -and ($c -match ('\b(' + ($singleRemovals -join '|') + ')\b'))) { continue }
                    $c
                }
                if (-not $kept -or @($kept).Count -eq 0) { continue }
                $t = (@($kept) -join ', ')
            }

            if ($dropExpr -and $curSec -eq "Face") {
                # Strip transient expression words that sometimes bleed into Face
                $clauses = ($t -split '[,;]') | ForEach-Object { $_.Trim() } | Where-Object { $_ -and ($_ -notmatch $exprLeakRe) }
                if ($clauses.Count -eq 0) { continue }
                $t = ($clauses -join ', ')
            }

            if ($isHeadingLine) {
                $filteredLines.Add("${curSec}: $t")
            } else {
                $filteredLines.Add($t)
            }
        }

        $p1Filtered = if ($script:MagicHasOverrideText) {
            ($filteredLines -join "`r`n").Trim()
        } else {
            $p1Text.Trim()
        }
        [System.IO.File]::WriteAllText("$env:TEMP\pd_pass1_raw.txt", $p1Text, [System.Text.Encoding]::UTF8)
        [System.IO.File]::WriteAllText("$env:TEMP\pd_pass1_filtered.txt", $p1Filtered, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($p1Filtered)) { $p1Filtered = "(All base details overridden by user request.)" }
        $script:MagicPass1Filtered = $p1Filtered

        # PASS 2: Independent vision-only natural language scene description
        $p2Sys = [ordered]@{
            role    = "system"
            content = "You are a literal, objective image describer. Write 1 to 2 detailed paragraphs in plain natural language describing exactly what is visibly shown in the image: every character's body position, orientation, facial expression, clothing or state of dress, spatial placement relative to each other and the frame, physical contact or actions, framing, camera angle, background, and lighting. Be factual and specific without softening or omitting visible details. Do NOT output JSON or bullet lists."
        }
        $p2Usr = [ordered]@{
            role    = "user"
            content = @(
                [ordered]@{ type = "image_url"; image_url = [ordered]@{ url = "data:image/jpeg;base64,$($script:MagicImageB64)" } },
                [ordered]@{ type = "text"; text = "Describe this image literally in natural language prose." }
            )
        }
        $payloadPass2 = [ordered]@{
            model             = "local"
            messages          = @($p2Sys, $p2Usr)
            temperature       = 0.2
            top_p             = 0.85
            rep_pen           = 1.05
            rep_pen_range     = 256
            rep_pen_slope     = 0.7
            frequency_penalty = 0.0
            presence_penalty  = 0.0
            max_tokens        = 700
            stream            = $false
        }
        $jsonPass2 = $payloadPass2 | ConvertTo-Json -Depth 10 -Compress

        $script:MagicTwoPassPending     = $true
        $script:MagicTwoPassStage       = 2
        $script:MagicRetryNoSchema      = $false
        $script:MagicState              = "Generating"
        $script:MagicGenStartUtc        = [DateTime]::UtcNow
        $script:MagicGenStatusText.Text = "Pass 2/3: Reading reference image (natural language)... (0.0s)"
        $script:MagicStatusLabel.Text   = "STATUS: Pass 2/3 (Vision NL)..."
        Update-MagicUiState

        $script:MagicGenWorker.StartPostJson("$($script:MagicBaseUrl)/v1/chat/completions", $jsonPass2, 180000)
        $script:MagicGenTimer.Start()
        return
    }

    # Three-Pass handoff: Pass 2 (vision natural language) -> Pass 3 (text-only JSON synthesis)
    if ($script:MagicTwoPassPending -and $script:MagicTwoPassStage -eq 2) {
        $script:MagicTwoPassPending = $false
        if (-not $script:MagicGenWorker.Success) {
            $script:MagicTwoPassStage = 0
            $script:MagicState = "Ready"
            Update-MagicUiState
            $script:MagicGenStatusText.Text = "Pass 2 failed: $($script:MagicGenWorker.ErrorText)"
            if ($script:MagicGenWorker.ErrorText -ne "Request cancelled.") {
                [System.Windows.MessageBox]::Show("Pass 2 (vision natural language) failed:`r`n$($script:MagicGenWorker.ErrorText)", "Magic Prompt Error", "OK", "Error") | Out-Null
            }
            return
        }

        $p2NlText = ""
        try {
            $p2Env = $script:MagicGenWorker.ResponseText | ConvertFrom-Json
            $p2NlText = [string]$p2Env.choices[0].message.content
        } catch {
            $p2NlText = ""
        }
        $p2NlText = $p2NlText.Trim()
        [System.IO.File]::WriteAllText("$env:TEMP\pd_pass2_nl.txt", $p2NlText, [System.Text.Encoding]::UTF8)

        $sysMsg = [ordered]@{ role = "system"; content = (Get-MagicSystemPrompt) }
        $p3Header = if ($script:MagicHasOverrideText) {
            "PRIMARY USER REQUEST (HIGHEST PRIORITY - OVERRIDES REFERENCE DETAILS BELOW):"
        } else {
            "TASK INSTRUCTION:"
        }
        $p3NlRule = if ($script:MagicHasOverrideText) {
            "- If the natural language description mentions clothing, expressions, or poses that conflict with the primary user request, follow the primary user request."
        } else {
            "- Combine every visible detail from both the structured inventory and the natural language description faithfully into accurate Gelbooru tags and a matching description sentence."
        }
        $p3Prompt = @"
$p3Header
$($script:MagicTwoPassUserText)

PASS 1 - STRUCTURED INVENTORY:
$($script:MagicPass1Filtered)

PASS 2 - NATURAL LANGUAGE SCENE DESCRIPTION:
$p2NlText

TASK:
Output the final JSON object synthesizing the above.
$p3NlRule
- Do NOT invent or re-add any removed shirts, ties, jackets, or old expressions when overridden.
- Ensure the final "description" sentence matches the final tags only.
"@
        $usrMsg = [ordered]@{ role = "user"; content = $p3Prompt }

        $script:MagicTwoPassStage = 3
        $payloadStrict = [ordered]@{
            model             = "local"
            messages          = @($sysMsg, $usrMsg)
            temperature       = 0.4
            top_p             = 0.85
            rep_pen           = 1.05
            rep_pen_range     = 256
            rep_pen_slope     = 0.7
            frequency_penalty = 0.0
            presence_penalty  = 0.0
            max_tokens        = 1536
            stream            = $false
            response_format   = [ordered]@{
                type = "json_schema"
                json_schema = [ordered]@{
                    name   = "magic_prompt"
                    strict = $true
                    schema = (Get-MagicJsonSchema)
                }
            }
        }
        $payloadFallback = [ordered]@{
            model             = "local"
            messages          = @($sysMsg, $usrMsg)
            temperature       = 0.4
            top_p             = 0.85
            rep_pen           = 1.05
            rep_pen_range     = 256
            rep_pen_slope     = 0.7
            frequency_penalty = 0.0
            presence_penalty  = 0.0
            max_tokens        = 1536
            stream            = $false
            response_format   = [ordered]@{ type = "json_object" }
        }

        $jsonStrict = $payloadStrict | ConvertTo-Json -Depth 14 -Compress
        $script:MagicLastPayloadNoSchema = $payloadFallback | ConvertTo-Json -Depth 14 -Compress
        $script:MagicRetryNoSchema = $false
        $script:MagicTwoPassStage  = 2
        $script:MagicStatusLabel.Text = "STATUS: Pass 2/2 (Editing JSON)..."
        $script:MagicGenWorker.StartPostJson("$($script:MagicBaseUrl)/v1/chat/completions", $jsonStrict, 180000)
        $script:MagicGenTimer.Start()
        return
    }

    $script:MagicTwoPassStage = 0

    # Automatic one-time fallback to json_object if json_schema returned HTTP 400
    if (-not $script:MagicGenWorker.Success -and $script:MagicGenWorker.StatusCode -eq 400 -and -not $script:MagicRetryNoSchema) {
        $script:MagicRetryNoSchema = $true
        $script:MagicGenStatusText.Text = "Retrying with standard JSON mode..."
        $script:MagicGenWorker.StartPostJson("$($script:MagicBaseUrl)/v1/chat/completions", $script:MagicLastPayloadNoSchema, 180000)
        $script:MagicGenTimer.Start()
        return
    }

    $script:MagicState = "Ready"
    Update-MagicUiState

    if (-not $script:MagicGenWorker.Success) {
        $script:MagicGenStatusText.Text = "Failed: $($script:MagicGenWorker.ErrorText)"
        if ($script:MagicGenWorker.ErrorText -ne "Request cancelled.") {
            [System.Windows.MessageBox]::Show("Magic Prompt request failed:`r`n$($script:MagicGenWorker.ErrorText)", "Magic Prompt Error", "OK", "Error") | Out-Null
        }
        return
    }

    try {
        $parsed = Extract-MagicJsonFromReply $script:MagicGenWorker.ResponseText
        $script:MagicRawJsonBox.Text = $script:MagicLastRawReply
        $plan = Build-ValidatedMagicPlan $parsed
        $script:MagicGenStatusText.Text = "Generated in $($elapsed.ToString('0.0', $script:InvCulture))s. Reviewing..."

        $accepted = Show-MagicReviewDialog $plan
        if ($accepted) {
            Apply-MagicPlanToWorkspace $plan
            $script:MagicGenStatusText.Text = "Applied to workspace ($($elapsed.ToString('0.0', $script:InvCulture))s)."
        } else {
            $script:MagicGenStatusText.Text = "Generation cancelled at review."
        }
    } catch {
        $script:MagicRawJsonBox.Text = $script:MagicLastRawReply
        $script:MagicLogExpander.IsExpanded = $true
        $script:MagicGenStatusText.Text = "JSON parse error."
        [System.Windows.MessageBox]::Show(
            "Failed to parse model output as Magic Prompt JSON:`r`nLine $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)`r`n$($_.InvocationInfo.Line.Trim())`r`n`r`nInspect 'Last Raw Model Output' in the Backend Log expander below.",
            "Magic Prompt Parse Error",
            "OK",
            "Warning"
        ) | Out-Null
    }
})

# ==============================================================================
# BUILD & INJECT THE "MAGIC PROMPT" TAB INTO PARENT TAB CONTROL
# ==============================================================================
$parentTabControl = $script:MainWindow.FindName("ParentTabControl")
if ($null -eq $parentTabControl) { return }

$magicTab = New-Object System.Windows.Controls.TabItem
$magicTab.Header = "MAGIC PROMPT"

$magicScroll = New-Object System.Windows.Controls.ScrollViewer
$magicScroll.VerticalScrollBarVisibility = "Auto"
$magicScroll.Padding = "12"
$magicStack = New-Object System.Windows.Controls.StackPanel

# --- CARD 1: BACKEND & MODEL CONTROL ---
$bkCard = New-Object System.Windows.Controls.Border
$bkCard.Background = $script:Brushes.BgCard
$bkCard.BorderBrush = $script:Brushes.BorderSub
$bkCard.BorderThickness = "1"
$bkCard.CornerRadius = "6"
$bkCard.Padding = "12"
$bkCard.Margin = "0,0,0,10"

$bkStack = New-Object System.Windows.Controls.StackPanel

$bkHdrDock = New-Object System.Windows.Controls.DockPanel
$bkHdrDock.Margin = "0,0,0,8"
$bkTitle = New-Object System.Windows.Controls.TextBlock
$bkTitle.Text = "Local Magic Backend (MagicBackend\koboldcpp.exe)"
$bkTitle.FontWeight = "SemiBold"
$bkTitle.FontSize = 13
$bkTitle.Foreground = $script:Brushes.TextMain
[System.Windows.Controls.DockPanel]::SetDock($bkTitle, "Left")
[void]$bkHdrDock.Children.Add($bkTitle)

$script:MagicGpuLabel = New-Object System.Windows.Controls.TextBlock
$script:MagicGpuLabel.FontSize = 11.5
$script:MagicGpuLabel.VerticalAlignment = "Center"
[System.Windows.Controls.DockPanel]::SetDock($script:MagicGpuLabel, "Right")
[void]$bkHdrDock.Children.Add($script:MagicGpuLabel)
[void]$bkStack.Children.Add($bkHdrDock)

# Row 1: Model selector + Load Image Input checkbox + Refresh
$modelRow = New-Object System.Windows.Controls.WrapPanel
$modelRow.Orientation = "Horizontal"
$modelRow.Margin = "0,0,0,6"

$lblMod = New-Object System.Windows.Controls.TextBlock
$lblMod.Text = "Model:"
$lblMod.Foreground = $script:Brushes.TextMuted
$lblMod.VerticalAlignment = "Center"
$lblMod.Margin = "0,0,8,4"

$script:MagicModelCombo = New-Object System.Windows.Controls.ComboBox
$script:MagicModelCombo.Width = 410
$script:MagicModelCombo.Height = 28
$script:MagicModelCombo.Margin = "0,0,12,4"
$script:MagicModelCombo.DisplayMemberPath = "Display"

$script:MagicVisionCheck = New-Object System.Windows.Controls.CheckBox
$script:MagicVisionCheck.Content = "Load Image Input"
$script:MagicVisionCheck.IsChecked = $false
$script:MagicVisionCheck.VerticalAlignment = "Center"
$script:MagicVisionCheck.Margin = "0,0,12,4"

$script:MagicRefreshBtn = New-SmallButton -Text "Refresh" -BgHex "#2A2A38" -Height 28 -Padding "10,2"
$script:MagicRefreshBtn.Margin = "0,0,8,4"

$script:MagicOpenModelsBtn = New-SmallButton -Text "Open Models Location" -BgHex "#2A2A38" -Height 28 -Padding "10,2"
$script:MagicOpenModelsBtn.Margin = "0,0,0,4"

foreach ($el in @($lblMod, $script:MagicModelCombo, $script:MagicVisionCheck, $script:MagicRefreshBtn, $script:MagicOpenModelsBtn)) {
    [void]$modelRow.Children.Add($el)
}
[void]$bkStack.Children.Add($modelRow)

# Row 2: Dynamic VRAM Estimate
$script:MagicVramEstLabel = New-Object System.Windows.Controls.TextBlock
$script:MagicVramEstLabel.FontSize = 11.5
$script:MagicVramEstLabel.Margin = "0,0,0,10"
[void]$bkStack.Children.Add($script:MagicVramEstLabel)

# Row 3: Activate / Deactivate + Status
$ctrlRow = New-Object System.Windows.Controls.DockPanel
$actBtnPanel = New-Object System.Windows.Controls.StackPanel
$actBtnPanel.Orientation = "Horizontal"

$script:MagicActivateBtn   = New-SmallButton -Text "Activate Magic Prompt" -BgHex "#7C5CFF" -Height 30 -Padding "14,2"
$script:MagicActivateBtn.FontWeight = "SemiBold"
$script:MagicActivateBtn.Margin = "0,0,8,0"

$script:MagicDeactivateBtn = New-SmallButton -Text "Deactivate" -BgHex "#B83B3B" -Height 30 -Padding "14,2"
$script:MagicDeactivateBtn.FontWeight = "SemiBold"

[void]$actBtnPanel.Children.Add($script:MagicActivateBtn)
[void]$actBtnPanel.Children.Add($script:MagicDeactivateBtn)
[System.Windows.Controls.DockPanel]::SetDock($actBtnPanel, "Left")
[void]$ctrlRow.Children.Add($actBtnPanel)

$script:MagicStatusLabel = New-Object System.Windows.Controls.TextBlock
$script:MagicStatusLabel.FontWeight = "SemiBold"
$script:MagicStatusLabel.FontSize = 12
$script:MagicStatusLabel.VerticalAlignment = "Center"
$script:MagicStatusLabel.Margin = "14,0,0,0"
$script:MagicStatusLabel.TextTrimming = "CharacterEllipsis"
[void]$ctrlRow.Children.Add($script:MagicStatusLabel)
[void]$bkStack.Children.Add($ctrlRow)

$bkCard.Child = $bkStack
[void]$magicStack.Children.Add($bkCard)

# --- CARD 2: SCENE INPUT & IMAGE REFERENCE ---
$inCard = New-Object System.Windows.Controls.Border
$inCard.Background = $script:Brushes.BgCard
$inCard.BorderBrush = $script:Brushes.BorderSub
$inCard.BorderThickness = "1"
$inCard.CornerRadius = "6"
$inCard.Padding = "12"
$inCard.Margin = "0,0,0,10"

$inStack = New-Object System.Windows.Controls.StackPanel

$inLbl = New-Object System.Windows.Controls.TextBlock
$inLbl.Text = "Plain-English Scene Description / Instructions"
$inLbl.FontWeight = "SemiBold"
$inLbl.FontSize = 13
$inLbl.Foreground = $script:Brushes.TextMain
$inLbl.Margin = "0,0,0,6"
[void]$inStack.Children.Add($inLbl)

$promptWm = New-WatermarkTextBox -Placeholder "Describe your scene in plain English (characters, series, outfits, poses, expressions, spatial relations, lighting, art style, NSFW/explicit details, or edits to apply to an attached reference image)..." -MultiLine $true -Height 125
$script:MagicPromptInput = $promptWm.TextBox
[void]$inStack.Children.Add($promptWm.Container)

# Image Drop / Attach Panel
$script:MagicImgDropZone = New-Object System.Windows.Controls.Border
$script:MagicImgDropZone.Background = $script:Brushes.BgInput
$script:MagicImgDropZone.BorderBrush = $script:Brushes.BorderSub
$script:MagicImgDropZone.BorderThickness = "1"
$script:MagicImgDropZone.CornerRadius = "5"
$script:MagicImgDropZone.Padding = "10"
$script:MagicImgDropZone.Margin = "0,10,0,10"

$imgDock = New-Object System.Windows.Controls.DockPanel
$script:MagicImgPreview = New-Object System.Windows.Controls.Image
$script:MagicImgPreview.MaxWidth = 110
$script:MagicImgPreview.MaxHeight = 110
$script:MagicImgPreview.Margin = "0,0,12,0"
$script:MagicImgPreview.Visibility = "Collapsed"
[System.Windows.Controls.DockPanel]::SetDock($script:MagicImgPreview, "Left")
[void]$imgDock.Children.Add($script:MagicImgPreview)

$imgRightStack = New-Object System.Windows.Controls.StackPanel
$imgRightStack.VerticalAlignment = "Center"

$imgBtnRow = New-Object System.Windows.Controls.StackPanel
$imgBtnRow.Orientation = "Horizontal"
$imgBtnRow.Margin = "0,0,0,6"

$script:MagicImgAttachBtn = New-SmallButton -Text "Attach Image..." -BgHex "#2A3648" -Height 26 -Padding "10,2"
$script:MagicImgPasteBtn  = New-SmallButton -Text "Paste Clipboard" -BgHex "#2A3648" -Height 26 -Padding "10,2"
$script:MagicImgClearBtn  = New-SmallButton -Text "Clear Image"     -BgHex "#332228" -Height 26 -Padding "10,2"
$script:MagicImgAttachBtn.Margin = "0,0,6,0"
$script:MagicImgPasteBtn.Margin  = "0,0,6,0"

foreach ($b in @($script:MagicImgAttachBtn, $script:MagicImgPasteBtn, $script:MagicImgClearBtn)) {
    [void]$imgBtnRow.Children.Add($b)
}
[void]$imgRightStack.Children.Add($imgBtnRow)

$script:MagicImgHintText = New-Object System.Windows.Controls.TextBlock
$script:MagicImgHintText.Foreground = $script:Brushes.TextMuted
$script:MagicImgHintText.FontSize = 11.5
$script:MagicImgHintText.TextWrapping = "Wrap"
[void]$imgRightStack.Children.Add($script:MagicImgHintText)

[void]$imgDock.Children.Add($imgRightStack)
$script:MagicImgDropZone.Child = $imgDock
[void]$inStack.Children.Add($script:MagicImgDropZone)

# Processing Mode Selector (Tagger / AI / Both)
$modeRow = New-Object System.Windows.Controls.StackPanel
$modeRow.Orientation = "Horizontal"
$modeRow.Margin = "0,0,0,10"

$modeLbl = New-Object System.Windows.Controls.TextBlock
$modeLbl.Text = "Image Mode:"
$modeLbl.Foreground = $script:Brushes.TextMain
$modeLbl.FontWeight = "SemiBold"
$modeLbl.FontSize = 12
$modeLbl.VerticalAlignment = "Center"
$modeLbl.Margin = "0,0,12,0"
[void]$modeRow.Children.Add($modeLbl)

$script:MagicModeTaggerRadio = New-Object System.Windows.Controls.RadioButton
$script:MagicModeTaggerRadio.Content = "Tagger Only"
$script:MagicModeTaggerRadio.GroupName = "MagicImageMode"
$script:MagicModeTaggerRadio.IsChecked = $false
$script:MagicModeTaggerRadio.Foreground = $script:Brushes.TextMain
$script:MagicModeTaggerRadio.Margin = "0,0,16,0"
$script:MagicModeTaggerRadio.VerticalAlignment = "Center"

$script:MagicModeAiRadio = New-Object System.Windows.Controls.RadioButton
$script:MagicModeAiRadio.Content = "AI Model Only"
$script:MagicModeAiRadio.GroupName = "MagicImageMode"
$script:MagicModeAiRadio.IsEnabled = $false
$script:MagicModeAiRadio.Foreground = $script:Brushes.TextMain
$script:MagicModeAiRadio.Margin = "0,0,0,0"
$script:MagicModeAiRadio.VerticalAlignment = "Center"

$script:MagicModeBothRadio = New-Object System.Windows.Controls.RadioButton
$script:MagicModeBothRadio.Content = "Tagger + AI Combined"
$script:MagicModeBothRadio.GroupName = "MagicImageMode"
$script:MagicModeBothRadio.IsEnabled = $false
$script:MagicModeBothRadio.Foreground = $script:Brushes.TextMain
$script:MagicModeBothRadio.Margin = "0,0,16,0"
$script:MagicModeBothRadio.VerticalAlignment = "Center"

foreach ($rb in @($script:MagicModeBothRadio, $script:MagicModeTaggerRadio, $script:MagicModeAiRadio)) {
    [void]$modeRow.Children.Add($rb)
}
[void]$inStack.Children.Add($modeRow)

# Generation Options Checkboxes
$optWrap = New-Object System.Windows.Controls.WrapPanel
$optWrap.Margin = "0,0,0,10"

$script:MagicFillMetaCheck = New-Object System.Windows.Controls.CheckBox
$script:MagicFillMetaCheck.Content = "Fill Meta / Quality"
$script:MagicFillMetaCheck.IsChecked = $true
$script:MagicFillMetaCheck.Margin = "0,0,16,4"

$script:MagicFillNegCheck = New-Object System.Windows.Controls.CheckBox
$script:MagicFillNegCheck.Content = "Fill Negative Prompt"
$script:MagicFillNegCheck.IsChecked = $true
$script:MagicFillNegCheck.Margin = "0,0,16,4"

$script:MagicFillNLCheck = New-Object System.Windows.Controls.CheckBox
$script:MagicFillNLCheck.Content = "Fill Natural Language & Description"
$script:MagicFillNLCheck.IsChecked = $true
$script:MagicFillNLCheck.Margin = "0,0,16,4"

$script:MagicStrictCheck = New-Object System.Windows.Controls.CheckBox
$script:MagicStrictCheck.Content = "Strict Gelbooru Validation (uncheck unknown tags)"
$script:MagicStrictCheck.IsChecked = $true
$script:MagicStrictCheck.Margin = "0,0,0,4"

foreach ($chk in @($script:MagicFillMetaCheck, $script:MagicFillNegCheck, $script:MagicFillNLCheck, $script:MagicStrictCheck)) {
    [void]$optWrap.Children.Add($chk)
}
[void]$inStack.Children.Add($optWrap)

# Run Bar
$runRow = New-Object System.Windows.Controls.StackPanel
$runRow.Orientation = "Horizontal"

$script:MagicRunBtn = New-SmallButton -Text "Run Magic Prompt" -BgHex "#7C5CFF" -Height 34 -Padding "20,2"
$script:MagicRunBtn.FontSize = 13
$script:MagicRunBtn.FontWeight = "Bold"
$script:MagicRunBtn.Margin = "0,0,8,0"

$script:MagicCancelRunBtn = New-SmallButton -Text "Cancel Generation" -BgHex "#B83B3B" -Height 34 -Padding "14,2"
$script:MagicCancelRunBtn.Margin = "0,0,10,0"
$script:MagicCancelRunBtn.Visibility = "Collapsed"

$script:MagicGenStatusText = New-Object System.Windows.Controls.TextBlock
$script:MagicGenStatusText.Foreground = $script:Brushes.TextMuted
$script:MagicGenStatusText.FontSize = 12
$script:MagicGenStatusText.VerticalAlignment = "Center"

foreach ($el in @($script:MagicRunBtn, $script:MagicCancelRunBtn, $script:MagicGenStatusText)) {
    [void]$runRow.Children.Add($el)
}
[void]$inStack.Children.Add($runRow)

$inCard.Child = $inStack
[void]$magicStack.Children.Add($inCard)

# --- CARD 3: DIAGNOSTIC LOG EXPANDER ---
$script:MagicLogExpander = New-Object System.Windows.Controls.Expander
$script:MagicLogExpander.Header = "Backend Log & Last Raw Model Output"
$script:MagicLogExpander.Foreground = $script:Brushes.TextMuted
$script:MagicLogExpander.Background = $script:Brushes.BgCard
$script:MagicLogExpander.BorderBrush = $script:Brushes.BorderSub
$script:MagicLogExpander.BorderThickness = "1"
$script:MagicLogExpander.Padding = "8"
$script:MagicLogExpander.IsExpanded = $false

$logGrid = New-Object System.Windows.Controls.Grid
$lc0 = New-Object System.Windows.Controls.ColumnDefinition; $lc0.Width = "*"
$lc1 = New-Object System.Windows.Controls.ColumnDefinition; $lc1.Width = "8"
$lc2 = New-Object System.Windows.Controls.ColumnDefinition; $lc2.Width = "*"
[void]$logGrid.ColumnDefinitions.Add($lc0)
[void]$logGrid.ColumnDefinitions.Add($lc1)
[void]$logGrid.ColumnDefinitions.Add($lc2)

$script:MagicLogBox = New-Object System.Windows.Controls.TextBox
$script:MagicLogBox.IsReadOnly = $true
$script:MagicLogBox.Height = 160
$script:MagicLogBox.TextWrapping = "Wrap"
$script:MagicLogBox.VerticalScrollBarVisibility = "Auto"
$script:MagicLogBox.Background = $script:Brushes.BgMain
$script:MagicLogBox.Foreground = $script:Brushes.TextMuted
$script:MagicLogBox.BorderBrush = $script:Brushes.BorderSub
$script:MagicLogBox.FontFamily = "Consolas"
$script:MagicLogBox.FontSize = 11
[System.Windows.Controls.Grid]::SetColumn($script:MagicLogBox, 0)
[void]$logGrid.Children.Add($script:MagicLogBox)

$script:MagicRawJsonBox = New-Object System.Windows.Controls.TextBox
$script:MagicRawJsonBox.IsReadOnly = $true
$script:MagicRawJsonBox.Height = 160
$script:MagicRawJsonBox.TextWrapping = "Wrap"
$script:MagicRawJsonBox.VerticalScrollBarVisibility = "Auto"
$script:MagicRawJsonBox.Background = $script:Brushes.BgMain
$script:MagicRawJsonBox.Foreground = $script:Brushes.TextMuted
$script:MagicRawJsonBox.BorderBrush = $script:Brushes.BorderSub
$script:MagicRawJsonBox.FontFamily = "Consolas"
$script:MagicRawJsonBox.FontSize = 11
[System.Windows.Controls.Grid]::SetColumn($script:MagicRawJsonBox, 2)
[void]$logGrid.Children.Add($script:MagicRawJsonBox)

$script:MagicLogExpander.Content = $logGrid
[void]$magicStack.Children.Add($script:MagicLogExpander)

$magicScroll.Content = $magicStack
$magicTab.Content = $magicScroll
[void]$parentTabControl.Items.Add($magicTab)

# ==============================================================================
# WIRE EVENTS & CLEAN SHUTDOWN HOOK
# ==============================================================================
$script:MagicModelCombo.Add_SelectionChanged({ Update-MagicVramEstimate })
$script:MagicVisionCheck.Add_Click({ Update-MagicVramEstimate })
$script:MagicRefreshBtn.Add_Click({ Scan-MagicModels })
$script:MagicOpenModelsBtn.Add_Click({
    $modelsDir = Join-Path (Split-Path -Parent $script:MagicKoboldExe) "Models"
    if (-not (Test-Path -LiteralPath $modelsDir)) {
        New-Item -ItemType Directory -Path $modelsDir -Force | Out-Null
    }
    Start-Process -FilePath "explorer.exe" -ArgumentList "`"$modelsDir`""
})
$script:MagicActivateBtn.Add_Click({ Start-MagicBackend })
$script:MagicDeactivateBtn.Add_Click({ Stop-MagicBackend })
$script:MagicRunBtn.Add_Click({ Invoke-RunMagicPrompt })
$script:MagicCancelRunBtn.Add_Click({ $script:MagicGenWorker.Cancel() })

$script:MagicImgAttachBtn.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = "Images (*.png;*.jpg;*.jpeg;*.webp;*.bmp)|*.png;*.jpg;*.jpeg;*.webp;*.bmp|All Files (*.*)|*.*"
    if ($dlg.ShowDialog() -eq $true) { Load-MagicImageFromFile $dlg.FileName }
})

$script:MagicImgPasteBtn.Add_Click({
    if ([System.Windows.Clipboard]::ContainsImage()) {
        $bmp = [System.Windows.Clipboard]::GetImage()
        Set-MagicAttachedBitmap -Bitmap $bmp -LabelText "Clipboard Image"
    } else {
        [System.Windows.MessageBox]::Show("No image found on the clipboard.", "Paste Image", "OK", "Information") | Out-Null
    }
})

$script:MagicImgClearBtn.Add_Click({ Clear-MagicImage })

$script:MagicImgDropZone.Add_Drop({
    param($s, $e)
    if ($e.Data.GetDataPresent([System.Windows.DataFormats]::FileDrop)) {
        $files = $e.Data.GetData([System.Windows.DataFormats]::FileDrop)
        if ($files.Length -gt 0) { Load-MagicImageFromFile $files[0] }
    }
})

# Guarantee hidden koboldcpp.exe dies and frees VRAM whenever PromptDesigner closes
# Managed by unified PromptDesigner.ps1 closing prompt

# Initial model & GPU scan
Scan-MagicModels
