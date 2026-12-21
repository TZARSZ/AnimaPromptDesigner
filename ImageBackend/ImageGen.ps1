# ==============================================================================
# ImageGen.ps1
# Portable Modular ComfyUI Image Generation & Gallery Module for Prompt Designer
# ==============================================================================

Add-Type -AssemblyName System.Windows.Forms

$ImgGenCoreSource = @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Text;
using System.Threading;
using System.Runtime.InteropServices;

namespace PromptDesignerImageGen
{
    public class ImgProcessHost
    {
        private Process _proc;
        private readonly object _lock = new object();
        private readonly Queue<string> _logs = new Queue<string>();
        private const int MaxLogs = 200;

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

    public class ImgHttpWorker
    {
        private readonly object _lock = new object();
        private HttpWebRequest _activeReq;
        private bool _cancelled;

        public bool IsBusy { get; private set; }
        public bool IsDone { get; private set; }
        public bool Success { get; private set; }
        public int StatusCode { get; private set; }
        public string ResponseText { get; private set; }
        public byte[] ResponseBytes { get; private set; }
        public string ErrorText { get; private set; }

        public void StartGet(string url, int timeoutMs)
        {
            BeginRequest("GET", url, null, timeoutMs, false);
        }

        public void StartGetBytes(string url, int timeoutMs)
        {
            BeginRequest("GET", url, null, timeoutMs, true);
        }

        public void StartPostJson(string url, string jsonBody, int timeoutMs)
        {
            BeginRequest("POST", url, jsonBody, timeoutMs, false);
        }

        private void BeginRequest(string method, string url, string jsonBody, int timeoutMs, bool asBytes)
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
                ResponseBytes = null;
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

                    if (method == "POST")
                    {
                        byte[] bytes = jsonBody == null ? new byte[0] : new UTF8Encoding(false).GetBytes(jsonBody);
                        req.ContentType = "application/json; charset=utf-8";
                        req.ContentLength = bytes.Length;
                        if (bytes.Length > 0)
                        {
                            using (Stream reqStream = req.GetRequestStream())
                            {
                                reqStream.Write(bytes, 0, bytes.Length);
                            }
                        }
                    }

                    using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                    using (Stream respStream = resp.GetResponseStream())
                    {
                        if (asBytes)
                        {
                            using (MemoryStream ms = new MemoryStream())
                            {
                                byte[] buf = new byte[65536];
                                int read;
                                while ((read = respStream.Read(buf, 0, buf.Length)) > 0)
                                {
                                    ms.Write(buf, 0, read);
                                }
                                lock (_lock)
                                {
                                    StatusCode = (int)resp.StatusCode;
                                    ResponseBytes = ms.ToArray();
                                    Success = true;
                                }
                            }
                        }
                        else
                        {
                            using (StreamReader sr = new StreamReader(respStream, Encoding.UTF8))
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

    public static class PngMetaHelper
    {
        public static Dictionary<string, string> ReadTextChunks(string path)
        {
            Dictionary<string, string> res = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (string.IsNullOrEmpty(path) || !File.Exists(path)) return res;

            try
            {
                using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                {
                    byte[] sig = new byte[8];
                    if (fs.Read(sig, 0, 8) < 8) return res;
                    if (sig[0] != 137 || sig[1] != 80 || sig[2] != 78 || sig[3] != 71) return res;

                    byte[] hdr = new byte[8];
                    while (fs.Read(hdr, 0, 8) == 8)
                    {
                        int len = (hdr[0] << 24) | (hdr[1] << 16) | (hdr[2] << 8) | hdr[3];
                        string chunkType = Encoding.ASCII.GetString(hdr, 4, 4);
                        if (len < 0 || len > 16777216) break;

                        if (chunkType == "tEXt" && len > 0)
                        {
                            byte[] data = new byte[len];
                            int read = fs.Read(data, 0, len);
                            if (read == len)
                            {
                                int nul = Array.IndexOf(data, (byte)0);
                                if (nul > 0 && nul < len - 1)
                                {
                                    string key = Encoding.ASCII.GetString(data, 0, nul);
                                    string val = Encoding.UTF8.GetString(data, nul + 1, len - nul - 1);
                                    res[key] = val;
                                }
                            }
                            fs.Seek(4, SeekOrigin.Current);
                        }
                        else if (chunkType == "IEND")
                        {
                            break;
                        }
                        else
                        {
                            fs.Seek((long)len + 4L, SeekOrigin.Current);
                        }
                    }
                }
            }
            catch { }
            return res;
        }
    }

    public static class ModernFolderDialog
    {
        private const uint FOS_PICKFOLDERS = 0x00000020;
        private const uint FOS_FORCEFILESYSTEM = 0x00000040;
        private const uint FOS_PATHMUSTEXIST = 0x00000800;
        private const uint SIGDN_FILESYSPATH = 0x80058000;

        [ComImport]
        [Guid("42f85136-db7e-439c-85f1-e4075d135fc8")]
        [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IFileDialog
        {
            [PreserveSig] int Show(IntPtr hwndOwner);
            [PreserveSig] int SetFileTypes(uint cFileTypes, IntPtr rgFilterSpec);
            [PreserveSig] int SetFileTypeIndex(uint iFileType);
            [PreserveSig] int GetFileTypeIndex(out uint piFileType);
            [PreserveSig] int Advise(IntPtr pfde, out uint pdwCookie);
            [PreserveSig] int Unadvise(uint dwCookie);
            [PreserveSig] int SetOptions(uint fos);
            [PreserveSig] int GetOptions(out uint pfos);
            [PreserveSig] int SetDefaultFolder(IShellItem psi);
            [PreserveSig] int SetFolder(IShellItem psi);
            [PreserveSig] int GetFolder(out IShellItem ppsi);
            [PreserveSig] int GetCurrentSelection(out IShellItem ppsi);
            [PreserveSig] int SetFileName([MarshalAs(UnmanagedType.LPWStr)] string pszName);
            [PreserveSig] int GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string pszName);
            [PreserveSig] int SetTitle([MarshalAs(UnmanagedType.LPWStr)] string pszTitle);
            [PreserveSig] int SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string pszText);
            [PreserveSig] int SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string pszLabel);
            [PreserveSig] int GetResult(out IShellItem ppsi);
            [PreserveSig] int AddPlace(IShellItem psi, int alignment);
            [PreserveSig] int SetDefaultExtension([MarshalAs(UnmanagedType.LPWStr)] string pszDefaultExtension);
            [PreserveSig] int Close(int hr);
            [PreserveSig] int SetClientGuid(ref Guid guid);
            [PreserveSig] int ClearClientData();
            [PreserveSig] int SetFilter(IntPtr pFilter);
        }

        [ComImport]
        [Guid("43826d1e-e718-42ee-bc55-a1e261c37bfe")]
        [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellItem
        {
            [PreserveSig] int BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
            [PreserveSig] int GetParent(out IShellItem ppsi);
            [PreserveSig] int GetDisplayName(uint sigdnName, out IntPtr ppszName);
            [PreserveSig] int GetAttributes(uint sfgaoMask, out uint psfgaoAttribs);
            [PreserveSig] int Compare(IShellItem psi, uint hint, out int piOrder);
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        private static extern int SHCreateItemFromParsingName(
            [MarshalAs(UnmanagedType.LPWStr)] string pszPath,
            IntPtr pbc,
            ref Guid riid,
            out IShellItem ppv);

        public static string Show(string title, string initialDir, IntPtr ownerHwnd)
        {
            IFileDialog dlg = null;
            IShellItem initItem = null;
            IShellItem resItem = null;
            IntPtr pszPath = IntPtr.Zero;
            try
            {
                Type t = Type.GetTypeFromCLSID(new Guid("DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7"));
                dlg = (IFileDialog)Activator.CreateInstance(t);

                uint opts = 0;
                dlg.GetOptions(out opts);
                dlg.SetOptions(opts | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST);

                if (!string.IsNullOrEmpty(title))
                {
                    dlg.SetTitle(title);
                }

                if (!string.IsNullOrEmpty(initialDir) && Directory.Exists(initialDir))
                {
                    Guid shellItemGuid = new Guid("43826d1e-e718-42ee-bc55-a1e261c37bfe");
                    if (SHCreateItemFromParsingName(initialDir, IntPtr.Zero, ref shellItemGuid, out initItem) == 0 && initItem != null)
                    {
                        dlg.SetFolder(initItem);
                    }
                }

                int hr = dlg.Show(ownerHwnd);
                if (hr != 0) return null;

                if (dlg.GetResult(out resItem) == 0 && resItem != null)
                {
                    if (resItem.GetDisplayName(SIGDN_FILESYSPATH, out pszPath) == 0 && pszPath != IntPtr.Zero)
                    {
                        return Marshal.PtrToStringUni(pszPath);
                    }
                }
                return null;
            }
            finally
            {
                if (pszPath != IntPtr.Zero) Marshal.FreeCoTaskMem(pszPath);
                if (resItem != null) Marshal.ReleaseComObject(resItem);
                if (initItem != null) Marshal.ReleaseComObject(initItem);
                if (dlg != null) Marshal.ReleaseComObject(dlg);
            }
        }
    }
}
"@

if (-not ("PromptDesignerImageGen.ImgProcessHost" -as [type])) {
    try {
        Add-Type -TypeDefinition $ImgGenCoreSource -Language CSharp
    } catch {
        [System.Windows.MessageBox]::Show("Failed to compile ImageGen core:`r`n$($_.Exception.Message)", "Image Gen Error", "OK", "Error") | Out-Null
        return
    }
}

# ==============================================================================
# 1. MODULE STATE & PERSISTENT CONFIG (imagegen_config.json)
# ==============================================================================
$script:ImgConfigPath       = Join-Path $script:CoreDir "imagegen_config.json"
$script:ImgDefaultOutputDir = Join-Path $script:SavesRoot "Outputs"
if (-not (Test-Path $script:ImgDefaultOutputDir)) {
    New-Item -ItemType Directory -Path $script:ImgDefaultOutputDir -Force | Out-Null
}

function Load-ImgConfig {
    $cfg = @{
        ComfyDir       = ""
        PythonExe      = ""
        WorkflowJson   = ""
        ModelFile      = ""
        ClipFile       = ""
        VaeFile        = ""
        LoraFile       = ""
        OutputDir      = $script:ImgDefaultOutputDir
        Port           = 8188
        ExtraArgs      = ""
        AutoFreeVram   = $true
        GallerySize    = 200
        GallerySort    = "Newest"
    }
    if (Test-Path $script:ImgConfigPath) {
        try {
            $raw = [System.IO.File]::ReadAllText($script:ImgConfigPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            foreach ($k in @($cfg.Keys)) {
                if ($null -ne $raw.$k) { $cfg[$k] = $raw.$k }
            }
        } catch { }
    }
    if ([string]::IsNullOrWhiteSpace($cfg.OutputDir)) { $cfg.OutputDir = $script:ImgDefaultOutputDir }
    if ([int]$cfg.Port -lt 1024 -or [int]$cfg.Port -gt 65535) { $cfg.Port = 8188 }
    if ([int]$cfg.GallerySize -lt 110 -or [int]$cfg.GallerySize -gt 420) { $cfg.GallerySize = 200 }
    return $cfg
}

function Save-ImgConfig {
    try {
        $json = $script:ImgConfig | ConvertTo-Json -Depth 6
        [System.IO.File]::WriteAllText($script:ImgConfigPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

$script:ImgConfig            = Load-ImgConfig
$script:ImgHost              = New-Object PromptDesignerImageGen.ImgProcessHost
$script:ImgHealthWorker      = New-Object PromptDesignerImageGen.ImgHttpWorker
$script:ImgSubmitWorker      = New-Object PromptDesignerImageGen.ImgHttpWorker
$script:ImgHistoryWorker     = New-Object PromptDesignerImageGen.ImgHttpWorker
$script:ImgDownloadWorker    = New-Object PromptDesignerImageGen.ImgHttpWorker

$script:ImgState             = "Off"     # Off | Loading | Ready | Generating
$script:ImgExternalServer    = $false
$script:ImgClientId          = [guid]::NewGuid().ToString()
$script:ImgLoadStartUtc      = [DateTime]::UtcNow
$script:ImgGenStartUtc       = [DateTime]::UtcNow
$script:ImgActivePromptId    = ""
$script:ImgActiveGenMeta     = $null
$script:ImgPendingDownloads  = New-Object System.Collections.ArrayList
$script:ImgCurrentDlItem     = $null
$script:ImgCurrentSavedFiles = New-Object System.Collections.ArrayList
$script:ImgLastSeedUsed      = ""
$script:ImgLastPreviewPath   = ""
$script:ImgLastSubmittedJson = ""
$script:ImgWorkflowInfo      = $null
$script:ImgSessionOutputs    = New-Object System.Collections.ArrayList

# Gallery state
$script:ImgGalleryAllItems   = New-Object System.Collections.ArrayList
$script:ImgGalleryFiltered   = New-Object System.Collections.ArrayList
$script:ImgGalleryTiles      = New-Object System.Collections.ArrayList
$script:ImgGalleryDirty      = $true
$script:ImgGalleryPage       = 0
$script:ImgGalleryPageSize   = 80
$script:ImgRenderQueueIdx    = 0
$script:ImgSuppressPathSave  = $false

$script:ImgResPresets = [ordered]@{
    "(Use Workflow)"        = $null
    "1024 x 1024 (1:1)"     = @(1024, 1024)
    "832 x 1216 (Portrait)" = @(832, 1216)
    "1216 x 832 (Landscape)"= @(1216, 832)
    "896 x 1152 (3:4)"      = @(896, 1152)
    "1152 x 896 (4:3)"      = @(1152, 896)
    "768 x 1344 (9:16)"     = @(768, 1344)
    "1344 x 768 (16:9)"     = @(1344, 768)
    "1024 x 1536 (2:3)"     = @(1024, 1536)
    "1536 x 1024 (3:2)"     = @(1536, 1024)
    "Custom"                = @(-1, -1)
}

$script:ImgSamplers = @(
    "(Use Workflow)", "euler", "euler_ancestral", "heun", "dpm_2", "dpm_2_ancestral",
    "lms", "dpm_fast", "dpm_adaptive", "dpmpp_2s_ancestral", "dpmpp_sde",
    "dpmpp_2m", "dpmpp_2m_sde", "dpmpp_3m_sde", "ddim", "uni_pc", "lcm", "res_multistep"
)

$script:ImgSchedulers = @(
    "(Use Workflow)", "normal", "karras", "exponential", "sgm_uniform",
    "simple", "ddim_uniform", "beta", "linear_quadratic"
)

function Get-ImgBaseUrl {
    return "http://127.0.0.1:$($script:ImgConfig.Port)"
}

# ==============================================================================
# 2. WORKFLOW GRAPH INSPECTOR & MODULAR PATCHER (ZERO HARDCODED NODE IDS)
# ==============================================================================
function Set-JsonProp {
    param($Obj, [string]$Name, $Value)
    if ($null -eq $Obj) { return }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -ne $prop) {
        $prop.Value = $Value
    } else {
        $Obj | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
    }
}

function Get-JsonProp {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function Test-ComfyLink($Val) {
    if ($null -eq $Val) { return $false }
    if ($Val -is [System.Array] -and $Val.Count -eq 2) {
        return ($Val[0] -is [string] -or $Val[0] -is [int])
    }
    return $false
}

function Resolve-ComfyTextNode {
    param($Graph, $InputVal, [int]$Depth = 0)
    if ($Depth -gt 8 -or -not (Test-ComfyLink $InputVal)) { return $null }
    $nid = [string]$InputVal[0]
    $node = Get-JsonProp $Graph $nid
    if ($null -eq $node -or $null -eq $node.inputs) { return $null }

    $ct = [string]$node.class_type
    if ($ct -match 'CLIPTextEncode' -or ($null -ne (Get-JsonProp $node.inputs "text"))) {
        return $nid
    }
    foreach ($k in @("conditioning", "conditioning_1", "positive", "negative", "on_true", "on_false", "input")) {
        $sub = Get-JsonProp $node.inputs $k
        if (Test-ComfyLink $sub) {
            $found = Resolve-ComfyTextNode -Graph $Graph -InputVal $sub -Depth ($Depth + 1)
            if ($found) { return $found }
        }
    }
    return $null
}

function Resolve-ComfyScalarValue {
    param($Graph, $InputVal, $SwitchOverrides = @{}, [int]$Depth = 0)
    if ($Depth -gt 8 -or $null -eq $InputVal) { return $null }
    if (-not (Test-ComfyLink $InputVal)) { return $InputVal }

    $nid = [string]$InputVal[0]
    $node = Get-JsonProp $Graph $nid
    if ($null -eq $node -or $null -eq $node.inputs) { return $null }
    $ct = [string]$node.class_type

    if ($ct -match '^Primitive(Int|Float|Boolean|String)' -or $null -ne (Get-JsonProp $node.inputs "value")) {
        if ($SwitchOverrides.ContainsKey($nid)) { return $SwitchOverrides[$nid] }
        return (Get-JsonProp $node.inputs "value")
    }
    if ($ct -match 'Switch') {
        $swVal = Resolve-ComfyScalarValue -Graph $Graph -InputVal (Get-JsonProp $node.inputs "switch") -SwitchOverrides $SwitchOverrides -Depth ($Depth + 1)
        $branchKey = if ([bool]$swVal) { "on_true" } else { "on_false" }
        return Resolve-ComfyScalarValue -Graph $Graph -InputVal (Get-JsonProp $node.inputs $branchKey) -SwitchOverrides $SwitchOverrides -Depth ($Depth + 1)
    }
    return $null
}

function Inspect-ImgWorkflow([string]$JsonPath) {
    $info = [PSCustomObject]@{
        Valid             = $false
        Error             = ""
        SamplerId         = ""
        SamplerClass      = ""
        SeedNodeId        = ""
        SeedField         = "seed"
        PosNodeId         = ""
        NegNodeId         = ""
        ModelNodeId       = ""
        ModelField        = ""
        ModelDefault      = ""
        ClipNodeId        = ""
        ClipField         = ""
        ClipDefault       = ""
        VaeNodeId         = ""
        VaeField          = ""
        VaeDefault        = ""
        LoraNodeId        = ""
        LoraClass         = ""
        LoraDefault       = ""
        LoraStrengthDef   = $null
        LatentNodeId      = ""
        ResSelectorId     = ""
        SaveNodeId        = ""
        SwitchBoolId      = ""
        SwitchBoolTitle   = ""
        SwitchBoolDefault = $false
        StepsDefault      = $null
        CfgDefault        = $null
        SamplerDefault    = ""
        SchedulerDefault  = ""
        ResDefaultText    = ""
        RawGraph          = $null
    }

    if ([string]::IsNullOrWhiteSpace($JsonPath) -or -not (Test-Path $JsonPath)) {
        $info.Error = "Workflow JSON not found."
        return $info
    }

    try {
        $raw = [System.IO.File]::ReadAllText($JsonPath, [System.Text.Encoding]::UTF8)
        $g = $raw | ConvertFrom-Json
        if ($null -eq $g) { throw "Empty JSON." }
        $info.RawGraph = $g

        # Verify API format (nodes have class_type)
        $nodeProps = @($g.PSObject.Properties | Where-Object { $null -ne $_.Value -and $null -ne (Get-JsonProp $_.Value "class_type") })
        if ($nodeProps.Count -eq 0) {
            throw "Not a ComfyUI API format JSON. Use Graph -> Export (API) in ComfyUI."
        }

        $clipTextNodes = New-Object System.Collections.ArrayList
        $switchNodes   = New-Object System.Collections.ArrayList
        $boolNodes     = New-Object System.Collections.ArrayList

        foreach ($np in $nodeProps) {
            $id = [string]$np.Name
            $n  = $np.Value
            $ct = [string]$n.class_type
            $inp = $n.inputs

            if ($ct -eq "KSampler" -and -not $info.SamplerId) {
                $info.SamplerId = $id; $info.SamplerClass = $ct
            } elseif ($ct -in @("KSamplerAdvanced", "SamplerCustom", "SamplerCustomAdvanced") -and -not $info.SamplerId) {
                $info.SamplerId = $id; $info.SamplerClass = $ct
            }

            if ($ct -eq "RandomNoise" -and -not $info.SeedNodeId) {
                $info.SeedNodeId = $id; $info.SeedField = "noise_seed"
            }

            if ($ct -match 'CLIPTextEncode') { [void]$clipTextNodes.Add($id) }
            if ($ct -match 'Switch')         { [void]$switchNodes.Add($id) }
            if ($ct -eq "PrimitiveBoolean")  { [void]$boolNodes.Add($id) }

            if (-not $info.ModelNodeId) {
                if ($ct -in @("CheckpointLoaderSimple", "CheckpointLoader")) {
                    $info.ModelNodeId = $id; $info.ModelField = "ckpt_name"; $info.ModelDefault = [string](Get-JsonProp $inp "ckpt_name")
                } elseif ($ct -in @("UNETLoader", "DiffusionModelLoader")) {
                    $fld = if ($null -ne (Get-JsonProp $inp "unet_name")) { "unet_name" } else { "model_name" }
                    $info.ModelNodeId = $id; $info.ModelField = $fld; $info.ModelDefault = [string](Get-JsonProp $inp $fld)
                }
            }

            if (-not $info.ClipNodeId) {
                if ($ct -eq "CLIPLoader") {
                    $info.ClipNodeId = $id; $info.ClipField = "clip_name"; $info.ClipDefault = [string](Get-JsonProp $inp "clip_name")
                } elseif ($ct -eq "DualCLIPLoader") {
                    $info.ClipNodeId = $id; $info.ClipField = "clip_name1"; $info.ClipDefault = [string](Get-JsonProp $inp "clip_name1")
                }
            }

            if (-not $info.VaeNodeId -and $ct -eq "VAELoader") {
                $info.VaeNodeId = $id; $info.VaeField = "vae_name"; $info.VaeDefault = [string](Get-JsonProp $inp "vae_name")
            }

            if (-not $info.LoraNodeId -and $ct -in @("LoraLoader", "LoraLoaderModelOnly")) {
                $info.LoraNodeId = $id
                $info.LoraClass  = $ct
                $info.LoraDefault = [string](Get-JsonProp $inp "lora_name")
                $info.LoraStrengthDef = Get-JsonProp $inp "strength_model"
            }

            if (-not $info.LatentNodeId -and $ct -in @("EmptyLatentImage", "EmptySD3LatentImage", "EmptyFlux2LatentImage")) {
                $info.LatentNodeId = $id
            }

            if (-not $info.ResSelectorId -and $ct -match 'ResolutionSelector') {
                $info.ResSelectorId = $id
            }

            if (-not $info.SaveNodeId -and $ct -in @("SaveImage", "PreviewImage")) {
                $info.SaveNodeId = $id
            }
        }

        # Resolve Prompt, Seed, Latent, Steps, CFG from primary sampler
        if ($info.SamplerId) {
            $sNode = Get-JsonProp $g $info.SamplerId
            $sInp  = $sNode.inputs

            if (-not $info.SeedNodeId) {
                if ($null -ne (Get-JsonProp $sInp "seed")) {
                    $info.SeedNodeId = $info.SamplerId; $info.SeedField = "seed"
                } elseif ($null -ne (Get-JsonProp $sInp "noise_seed")) {
                    $info.SeedNodeId = $info.SamplerId; $info.SeedField = "noise_seed"
                }
            }

            $info.PosNodeId = Resolve-ComfyTextNode -Graph $g -InputVal (Get-JsonProp $sInp "positive")
            $info.NegNodeId = Resolve-ComfyTextNode -Graph $g -InputVal (Get-JsonProp $sInp "negative")

            $latLink = Get-JsonProp $sInp "latent_image"
            if (Test-ComfyLink $latLink) {
                $candLat = Get-JsonProp $g ([string]$latLink[0])
                if ($null -ne $candLat -and $candLat.class_type -match 'Empty.*Latent') {
                    $info.LatentNodeId = [string]$latLink[0]
                }
            }

            $info.StepsDefault     = Resolve-ComfyScalarValue -Graph $g -InputVal (Get-JsonProp $sInp "steps")
            $info.CfgDefault       = Resolve-ComfyScalarValue -Graph $g -InputVal (Get-JsonProp $sInp "cfg")
            $info.SamplerDefault   = [string](Get-JsonProp $sInp "sampler_name")
            $info.SchedulerDefault = [string](Get-JsonProp $sInp "scheduler")
        }

        # Fallback positive / negative detection by title or order
        if (-not $info.PosNodeId -or -not $info.NegNodeId) {
            foreach ($cid in $clipTextNodes) {
                $cn = Get-JsonProp $g $cid
                $title = if ($cn._meta -and $cn._meta.title) { [string]$cn._meta.title } else { "" }
                if (-not $info.NegNodeId -and $title -match '(?i)neg') { $info.NegNodeId = $cid }
                elseif (-not $info.PosNodeId -and $title -match '(?i)pos') { $info.PosNodeId = $cid }
            }
            foreach ($cid in $clipTextNodes) {
                if (-not $info.PosNodeId -and $cid -ne $info.NegNodeId) { $info.PosNodeId = $cid }
                elseif (-not $info.NegNodeId -and $cid -ne $info.PosNodeId) { $info.NegNodeId = $cid }
            }
        }

        # Detect master PrimitiveBoolean switch feeding ComfySwitchNode(s)
        foreach ($bid in $boolNodes) {
            $usedBySwitch = $false
            foreach ($sid in $switchNodes) {
                $sn = Get-JsonProp $g $sid
                $swIn = Get-JsonProp $sn.inputs "switch"
                if ((Test-ComfyLink $swIn) -and ([string]$swIn[0] -eq $bid)) {
                    $usedBySwitch = $true; break
                }
            }
            if ($usedBySwitch) {
                $bn = Get-JsonProp $g $bid
                $info.SwitchBoolId = $bid
                $info.SwitchBoolTitle = if ($bn._meta -and $bn._meta.title) { [string]$bn._meta.title } else { "Switch #$bid" }
                $info.SwitchBoolDefault = [bool](Get-JsonProp $bn.inputs "value")
                break
            }
        }

        # Resolution default text
        if ($info.LatentNodeId) {
            $ln = Get-JsonProp $g $info.LatentNodeId
            $wVal = Get-JsonProp $ln.inputs "width"
            $hVal = Get-JsonProp $ln.inputs "height"
            if (-not (Test-ComfyLink $wVal) -and -not (Test-ComfyLink $hVal)) {
                $info.ResDefaultText = "${wVal}x${hVal}"
            } elseif ($info.ResSelectorId) {
                $rn = Get-JsonProp $g $info.ResSelectorId
                $ar = Get-JsonProp $rn.inputs "aspect_ratio"
                $mp = Get-JsonProp $rn.inputs "megapixels"
                $info.ResDefaultText = "$ar (${mp}MP)"
            } else {
                $info.ResDefaultText = "Linked"
            }
        }

        $info.Valid = $true
    } catch {
        $info.Error = $_.Exception.Message
    }
    return $info
}

function Get-ComfyRelativeModelName {
    param([string]$FilePath, [string]$ComfyDir, [string[]]$SubFolders)
    if ([string]::IsNullOrWhiteSpace($FilePath)) { return "" }
    try {
        $fullFile = [System.IO.Path]::GetFullPath($FilePath)
        if (-not [string]::IsNullOrWhiteSpace($ComfyDir) -and (Test-Path $ComfyDir)) {
            $modelsRoot = Join-Path ([System.IO.Path]::GetFullPath($ComfyDir)) "models"
            foreach ($sub in $SubFolders) {
                $base = (Join-Path $modelsRoot $sub).TrimEnd('\') + '\'
                if ($fullFile.StartsWith($base, [System.StringComparison]::OrdinalIgnoreCase)) {
                    return $fullFile.Substring($base.Length)
                }
            }
        }
        return [System.IO.Path]::GetFileName($fullFile)
    } catch {
        return [System.IO.Path]::GetFileName($FilePath)
    }
}

# ==============================================================================
# 3. GPU / IMAGE / WORKSPACE HELPERS
# ==============================================================================
function Load-BitmapUnlocked {
    param([string]$Path, [int]$DecodeWidth = 0)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path $Path)) { return $null }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        $ms = New-Object System.IO.MemoryStream(,$bytes)
        $bi = New-Object System.Windows.Media.Imaging.BitmapImage
        $bi.BeginInit()
        $bi.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        if ($DecodeWidth -gt 0) { $bi.DecodePixelWidth = $DecodeWidth }
        $bi.StreamSource = $ms
        $bi.EndInit()
        $bi.Freeze()
        $ms.Dispose()
        return $bi
    } catch {
        return $null
    }
}

function Update-ImgGpuReadout {
    if ($null -eq $script:ImgGpuLabel) { return }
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
        $p.WaitForExit(1500) | Out-Null

        $first = ($out -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1)
        if ($first) {
            $parts = $first -split ','
            if ($parts.Count -ge 3) {
                $fMb = 0.0; $tMb = 0.0
                [void][double]::TryParse($parts[1].Trim(), [System.Globalization.NumberStyles]::Float, $script:InvCulture, [ref]$fMb)
                [void][double]::TryParse($parts[2].Trim(), [System.Globalization.NumberStyles]::Float, $script:InvCulture, [ref]$tMb)
                $fGb = [Math]::Round($fMb / 1024.0, 1).ToString("0.0", $script:InvCulture)
                $tGb = [Math]::Round($tMb / 1024.0, 1).ToString("0.0", $script:InvCulture)
                $script:ImgGpuLabel.Text = "$($parts[0].Trim())  |  $fGb / $tGb GB free"
                $script:ImgGpuLabel.Foreground = $script:Brushes.TextMuted
                return
            }
        }
    } catch { }
    $script:ImgGpuLabel.Text = "GPU VRAM: unavailable"
    $script:ImgGpuLabel.Foreground = $script:Brushes.TextGhost
}

function Get-CurrentWorkspaceSnapshot {
    $charsOut = @()
    $flatTags = New-Object System.Collections.Generic.List[string]

    foreach ($l in @($script:State.Meta.Quality, $script:State.Meta.MetaTags, $script:State.Meta.Artists, $script:State.Composition.Framing, $script:State.Composition.Background)) {
        foreach ($c in $l) { if ($c.Text) { $flatTags.Add($c.Text) } }
    }

    foreach ($ch in $script:State.Characters) {
        if ($ch.Name) { $flatTags.Add($ch.Name) }
        foreach ($l in @($ch.Character, $ch.Series, $ch.Body, $ch.Hair, $ch.Face, $ch.Outfit, $ch.Pose, $ch.Expression)) {
            foreach ($c in $l) { if ($c.Text) { $flatTags.Add($c.Text) } }
        }
        $charsOut += [ordered]@{
            Id           = $ch.Id
            Name         = $ch.Name
            Gender       = $ch.Gender
            Position     = $ch.Position
            TargetCharId = $ch.TargetCharId
            Character    = (Convert-TagListToRaw $ch.Character)
            Series       = (Convert-TagListToRaw $ch.Series)
            Body         = (Convert-TagListToRaw $ch.Body)
            Hair         = (Convert-TagListToRaw $ch.Hair)
            Face         = (Convert-TagListToRaw $ch.Face)
            Outfit       = (Convert-TagListToRaw $ch.Outfit)
            Pose         = (Convert-TagListToRaw $ch.Pose)
            Expression   = (Convert-TagListToRaw $ch.Expression)
        }
    }

    $snap = [ordered]@{
        Type               = "FullPrompt"
        ManualSubjectCount = $script:State.ManualSubjectCount
        AutoSolo           = $script:Config.AutoSolo
        Meta = [ordered]@{
            Quality  = (Convert-TagListToRaw $script:State.Meta.Quality)
            MetaTags = (Convert-TagListToRaw $script:State.Meta.MetaTags)
            Artists  = (Convert-TagListToRaw $script:State.Meta.Artists)
        }
        Characters  = $charsOut
        Composition = [ordered]@{
            Framing     = (Convert-TagListToRaw $script:State.Composition.Framing)
            Background  = (Convert-TagListToRaw $script:State.Composition.Background)
            Description = $script:State.Composition.Description
            NL          = [ordered]@{
                Scene       = $script:State.Composition.NL.Scene
                Lighting    = $script:State.Composition.NL.Lighting
                Atmosphere  = $script:State.Composition.NL.Atmosphere
                Camera      = $script:State.Composition.NL.Camera
                Interaction = $script:State.Composition.NL.Interaction
                Gaze        = $script:State.Composition.NL.Gaze
                Garment     = $script:State.Composition.NL.Garment
                Extra       = $script:State.Composition.NL.Extra
            }
        }
        Negative = [ordered]@{
            Presets = (Convert-TagListToRaw $script:State.Negative.Presets)
            General = (Convert-TagListToRaw $script:State.Negative.General)
        }
    }
    return @{ Snapshot = $snap; FlatTags = $flatTags.ToArray() }
}

function Restore-WorkspaceSnapshot($Loaded) {
    if ($null -eq $Loaded) { return }

    $script:SelectedChip   = $null
    $script:SelectedBoxObj = $null
    Update-WeightBarUI

    if ($null -ne $Loaded.Meta) {
        Load-RawIntoTagList -RawItems $Loaded.Meta.Quality  -TargetList $script:State.Meta.Quality
        Load-RawIntoTagList -RawItems $Loaded.Meta.MetaTags -TargetList $script:State.Meta.MetaTags
        Load-RawIntoTagList -RawItems $Loaded.Meta.Artists  -TargetList $script:State.Meta.Artists
        & $script:MetaBoxes.Quality.RefreshChips  $script:MetaBoxes.Quality
        & $script:MetaBoxes.MetaTags.RefreshChips $script:MetaBoxes.MetaTags
        & $script:MetaBoxes.Artists.RefreshChips  $script:MetaBoxes.Artists
    }

    $loadedChars = @($Loaded.Characters)
    $targetCount = [Math]::Max(1, $loadedChars.Count)
    foreach ($ch in $script:State.Characters) {
        foreach ($l in @($ch.Character, $ch.Series, $ch.Body, $ch.Hair, $ch.Face, $ch.Outfit, $ch.Pose, $ch.Expression)) { $l.Clear() }
    }
    Sync-CharacterTabCount $targetCount

    for ($i = 0; $i -lt $loadedChars.Count; $i++) {
        $src = $loadedChars[$i]
        $rec = $script:CharTabRecords[$i]
        $m   = $rec.Model
        if ($src.Id)     { $m.Id = [string]$src.Id }
        if ($src.Name)   { $m.Name = [string]$src.Name; $rec.TabHeaderText.Text = $m.Name; $rec.CompSubTab.Header = $m.Name }
        if ($src.Gender) { $m.Gender = [string]$src.Gender; $rec.GenderCombo.SelectedItem = $m.Gender }
        if ($src.Position -and ($script:PositionOptions -contains $src.Position)) {
            $m.Position = [string]$src.Position
            $rec.PosCombo.SelectedItem = $m.Position
        }
        $m.TargetCharId = [string]$src.TargetCharId

        Load-RawIntoTagList -RawItems $src.Character  -TargetList $m.Character
        Load-RawIntoTagList -RawItems $src.Series     -TargetList $m.Series
        Load-RawIntoTagList -RawItems $src.Body       -TargetList $m.Body
        Load-RawIntoTagList -RawItems $src.Hair       -TargetList $m.Hair
        Load-RawIntoTagList -RawItems $src.Face       -TargetList $m.Face
        Load-RawIntoTagList -RawItems $src.Outfit     -TargetList $m.Outfit
        Load-RawIntoTagList -RawItems $src.Pose       -TargetList $m.Pose
        Load-RawIntoTagList -RawItems $src.Expression -TargetList $m.Expression

        foreach ($b in $rec.Boxes.Values) { & $b.RefreshChips $b }
    }

    if ($null -ne $Loaded.Composition) {
        Load-RawIntoTagList -RawItems $Loaded.Composition.Framing    -TargetList $script:State.Composition.Framing
        Load-RawIntoTagList -RawItems $Loaded.Composition.Background -TargetList $script:State.Composition.Background
        & $script:CompBoxes.Framing.RefreshChips    $script:CompBoxes.Framing
        & $script:CompBoxes.Background.RefreshChips $script:CompBoxes.Background

        if ($null -ne $Loaded.Composition.NL) {
            foreach ($k in $script:NLTextBoxes.Keys) {
                $v = [string]$Loaded.Composition.NL.$k
                $script:State.Composition.NL[$k] = $v
                $script:NLTextBoxes[$k].Text = $v
            }
        }
        $script:State.Composition.Description = [string]$Loaded.Composition.Description
        $script:DescTextBox.Text = $script:State.Composition.Description
    }

    if ($null -ne $Loaded.Negative) {
        Load-RawIntoTagList -RawItems $Loaded.Negative.Presets -TargetList $script:State.Negative.Presets
        Load-RawIntoTagList -RawItems $Loaded.Negative.General -TargetList $script:State.Negative.General
        & $script:NegBoxes.Presets.RefreshChips $script:NegBoxes.Presets
        & $script:NegBoxes.General.RefreshChips $script:NegBoxes.General
    }

    $script:State.ManualSubjectCount = [string]$Loaded.ManualSubjectCount
    $script:ManualSubjTextBox.Text   = $script:State.ManualSubjectCount

    Refresh-AllTargetDropdowns
    Update-AllTabView
    Invoke-CompilePrompts

    $parentTc = $script:MainWindow.FindName("ParentTabControl")
    if ($null -ne $parentTc) { $parentTc.SelectedIndex = 0 }
    if ($null -ne $script:PosSubTabs) { $script:PosSubTabs.SelectedIndex = 0 }
}

function Send-ImagePathToMagicPrompt([string]$ImagePath) {
    if ([string]::IsNullOrWhiteSpace($ImagePath) -or -not (Test-Path $ImagePath)) { return }
    if (-not (Get-Command Load-MagicImageFromFile -ErrorAction SilentlyContinue)) {
        [System.Windows.MessageBox]::Show("MagicPrompt module is not loaded.", "Send to Magic Prompt", "OK", "Information") | Out-Null
        return
    }
    Load-MagicImageFromFile $ImagePath
    $parentTc = $script:MainWindow.FindName("ParentTabControl")
    if ($null -ne $parentTc) {
        for ($i = 0; $i -lt $parentTc.Items.Count; $i++) {
            if ([string]$parentTc.Items[$i].Header -eq "MAGIC PROMPT") {
                $parentTc.SelectedIndex = $i
                break
            }
        }
    }
}

# ==============================================================================
# 4. PATH VALIDATION, UI STATE & COMFYUI LIFECYCLE
# ==============================================================================
function Sync-ImgWorkflowDefaultsUI {
    $wi = $script:ImgWorkflowInfo
    if ($null -eq $wi -or -not $wi.Valid) {
        $msg = if ($wi -and $wi.Error) { "Workflow: $($wi.Error)" } else { "Select a ComfyUI API JSON (Graph -> Export (API)) to inspect nodes." }
        $script:ImgWorkflowSummaryLbl.Text = $msg
        $script:ImgWorkflowSummaryLbl.Foreground = Get-Brush "#F87171"
        $script:ImgSwitchCheck.Visibility = "Collapsed"
        return
    }

    # If a master boolean switch exists, resolve Steps/CFG using the checkbox's active value
    $swMap = @{}
    if ($wi.SwitchBoolId) {
        if ($script:ImgSwitchCheck.Tag -ne $wi.SwitchBoolId) {
            $script:ImgSwitchCheck.Tag = $wi.SwitchBoolId
            $script:ImgSwitchCheck.IsChecked = [bool]$wi.SwitchBoolDefault
        }
        $script:ImgSwitchCheck.Content = "Workflow Switch (#$($wi.SwitchBoolId) $($wi.SwitchBoolTitle))"
        $script:ImgSwitchCheck.Visibility = "Visible"
        $swMap[$wi.SwitchBoolId] = [bool]$script:ImgSwitchCheck.IsChecked
    } else {
        $script:ImgSwitchCheck.Visibility = "Collapsed"
    }

    $activeSteps = $wi.StepsDefault
    $activeCfg   = $wi.CfgDefault
    if ($wi.SamplerId -and $wi.RawGraph) {
        $sn = Get-JsonProp $wi.RawGraph $wi.SamplerId
        $activeSteps = Resolve-ComfyScalarValue -Graph $wi.RawGraph -InputVal (Get-JsonProp $sn.inputs "steps") -SwitchOverrides $swMap
        $activeCfg   = Resolve-ComfyScalarValue -Graph $wi.RawGraph -InputVal (Get-JsonProp $sn.inputs "cfg") -SwitchOverrides $swMap
    }

    $parts = New-Object System.Collections.Generic.List[string]
    if ($wi.SamplerId)   { $parts.Add("Sampler #$($wi.SamplerId)") }
    if ($wi.PosNodeId)   { $parts.Add("Pos #$($wi.PosNodeId)") }
    if ($wi.NegNodeId)   { $parts.Add("Neg #$($wi.NegNodeId)") }
    if ($wi.ModelNodeId) { $parts.Add("Model #$($wi.ModelNodeId)") }
    if ($wi.ClipNodeId)  { $parts.Add("CLIP #$($wi.ClipNodeId)") }
    if ($wi.VaeNodeId)   { $parts.Add("VAE #$($wi.VaeNodeId)") }
    if ($wi.LoraNodeId)  { $parts.Add("LoRA #$($wi.LoraNodeId)") }
    if ($wi.LatentNodeId){ $parts.Add("Latent #$($wi.LatentNodeId)") }
    if ($wi.SwitchBoolId){ $parts.Add("Switch #$($wi.SwitchBoolId)") }

    $defParts = New-Object System.Collections.Generic.List[string]
    if ($null -ne $activeSteps) { $defParts.Add("Steps=$activeSteps") }
    if ($null -ne $activeCfg)   { $defParts.Add("CFG=$activeCfg") }
    if ($wi.SamplerDefault)     { $defParts.Add("$($wi.SamplerDefault)/$($wi.SchedulerDefault)") }
    if ($wi.ResDefaultText)     { $defParts.Add("Res=$($wi.ResDefaultText)") }
    if ($wi.LoraDefault) {
        $ls = if ($null -ne $wi.LoraStrengthDef) { [Math]::Round([double]$wi.LoraStrengthDef, 2).ToString("0.00", $script:InvCulture) } else { "1.00" }
        $defParts.Add("LoRA=$($wi.LoraDefault) ($ls)")
    }

    $script:ImgWorkflowSummaryLbl.Text = "Detected: " + ($parts -join " | ") + "`r`nActive Defaults: " + ($defParts -join " | ")
    $script:ImgWorkflowSummaryLbl.Foreground = Get-Brush "#5EEAD4"

    # Update field watermarks so user sees current workflow defaults
    $script:ImgStepsWm.Watermark.Text = if ($null -ne $activeSteps) { "Workflow ($activeSteps)" } else { "Workflow" }
    $script:ImgCfgWm.Watermark.Text   = if ($null -ne $activeCfg)   { "Workflow ($activeCfg)" }   else { "Workflow" }
    if ($null -ne $wi.LoraStrengthDef) {
        $script:ImgLoraStrWm.Watermark.Text = "Workflow ($([Math]::Round([double]$wi.LoraStrengthDef, 2).ToString('0.00', $script:InvCulture)))"
    } else {
        $script:ImgLoraStrWm.Watermark.Text = "Workflow"
    }
}

function Validate-ImgPaths {
    if ($script:ImgSuppressPathSave) { return }

    $script:ImgConfig.ComfyDir     = $script:ImgPathBoxes.ComfyDir.Text.Trim()
    $script:ImgConfig.PythonExe    = $script:ImgPathBoxes.PythonExe.Text.Trim()
    $script:ImgConfig.WorkflowJson = $script:ImgPathBoxes.WorkflowJson.Text.Trim()
    $script:ImgConfig.ModelFile    = $script:ImgPathBoxes.ModelFile.Text.Trim()
    $script:ImgConfig.ClipFile     = $script:ImgPathBoxes.ClipFile.Text.Trim()
    $script:ImgConfig.VaeFile      = $script:ImgPathBoxes.VaeFile.Text.Trim()
    $script:ImgConfig.LoraFile     = $script:ImgPathBoxes.LoraFile.Text.Trim()
    $script:ImgConfig.OutputDir    = $script:ImgPathBoxes.OutputDir.Text.Trim()
    $script:ImgConfig.ExtraArgs    = $script:ImgExtraArgsBox.Text.Trim()

    $pVal = 8188
    if ([int]::TryParse($script:ImgPortBox.Text.Trim(), [ref]$pVal) -and $pVal -ge 1024 -and $pVal -le 65535) {
        $script:ImgConfig.Port = $pVal
    }
    Save-ImgConfig

    $SetBadge = {
        param($Lbl, [bool]$Ok, [string]$OkText, [string]$BadText, [bool]$Optional = $false, [bool]$Empty = $false)
        if ($Optional -and $Empty) {
            $Lbl.Text = "Workflow"
            $Lbl.Foreground = $script:Brushes.TextGhost
        } elseif ($Ok) {
            $Lbl.Text = $OkText
            $Lbl.Foreground = Get-Brush "#4ADE80"
        } else {
            $Lbl.Text = $BadText
            $Lbl.Foreground = Get-Brush "#F87171"
        }
    }

    $comfyOk  = (-not [string]::IsNullOrWhiteSpace($script:ImgConfig.ComfyDir)) -and (Test-Path (Join-Path $script:ImgConfig.ComfyDir "main.py"))
    $pyOk     = (-not [string]::IsNullOrWhiteSpace($script:ImgConfig.PythonExe)) -and (Test-Path $script:ImgConfig.PythonExe)
    $wfPath   = $script:ImgConfig.WorkflowJson
    $script:ImgWorkflowInfo = Inspect-ImgWorkflow $wfPath
    $wfOk     = ($null -ne $script:ImgWorkflowInfo -and $script:ImgWorkflowInfo.Valid)
    $outOk    = (-not [string]::IsNullOrWhiteSpace($script:ImgConfig.OutputDir))

    $modEmpty = [string]::IsNullOrWhiteSpace($script:ImgConfig.ModelFile)
    $modOk    = (-not $modEmpty) -and (Test-Path $script:ImgConfig.ModelFile)
    $clpEmpty = [string]::IsNullOrWhiteSpace($script:ImgConfig.ClipFile)
    $clpOk    = (-not $clpEmpty) -and (Test-Path $script:ImgConfig.ClipFile)
    $vaeEmpty = [string]::IsNullOrWhiteSpace($script:ImgConfig.VaeFile)
    $vaeOk    = (-not $vaeEmpty) -and (Test-Path $script:ImgConfig.VaeFile)
    $lorEmpty = [string]::IsNullOrWhiteSpace($script:ImgConfig.LoraFile)
    $lorOk    = (-not $lorEmpty) -and (Test-Path $script:ImgConfig.LoraFile)

    & $SetBadge $script:ImgPathBadges.ComfyDir     $comfyOk "OK" "Missing main.py"
    & $SetBadge $script:ImgPathBadges.PythonExe    $pyOk    "OK" "Missing"
    & $SetBadge $script:ImgPathBadges.WorkflowJson $wfOk    "OK" "Invalid/Missing"
    & $SetBadge $script:ImgPathBadges.ModelFile    $modOk   "Override" "Missing" $true $modEmpty
    & $SetBadge $script:ImgPathBadges.ClipFile     $clpOk   "Override" "Missing" $true $clpEmpty
    & $SetBadge $script:ImgPathBadges.VaeFile      $vaeOk   "Override" "Missing" $true $vaeEmpty
    & $SetBadge $script:ImgPathBadges.LoraFile     $lorOk   "Override" "Missing" $true $lorEmpty
    & $SetBadge $script:ImgPathBadges.OutputDir    $outOk   "OK" "Required"

    Sync-ImgWorkflowDefaultsUI
    $script:ImgPathsReadyForLaunch = ($comfyOk -and $pyOk)
    $script:ImgPathsReadyForGen    = ($wfOk -and $outOk)
    Update-ImgUiState
}

function Update-ImgUiState {
    switch ($script:ImgState) {
        "Off" {
            $script:ImgActivateBtn.IsEnabled   = $true
            $script:ImgDeactivateBtn.IsEnabled = $false
            $script:ImgFreeVramBtn.IsEnabled   = $false
            $script:ImgGenBtn.IsEnabled        = $false
            $script:ImgCancelBtn.Visibility    = "Collapsed"

            if (-not $script:ImgPathsReadyForLaunch) {
                $script:ImgStatusLabel.Text = "STATUS: Set ComfyUI Folder & Python Executable in Paths & Files (or start ComfyUI externally)"
                $script:ImgStatusLabel.Foreground = Get-Brush "#FBBF24"
            } elseif (-not $script:ImgPathsReadyForGen) {
                $script:ImgStatusLabel.Text = "STATUS: Inactive (Select an API Workflow JSON to generate)"
                $script:ImgStatusLabel.Foreground = Get-Brush "#FBBF24"
            } else {
                $script:ImgStatusLabel.Text = "STATUS: Inactive (VRAM free)"
                $script:ImgStatusLabel.Foreground = $script:Brushes.TextMuted
            }
        }
        "Loading" {
            $script:ImgActivateBtn.IsEnabled   = $false
            $script:ImgDeactivateBtn.IsEnabled = $true
            $script:ImgFreeVramBtn.IsEnabled   = $false
            $script:ImgGenBtn.IsEnabled        = $false
            $script:ImgCancelBtn.Visibility    = "Collapsed"
            $script:ImgStatusLabel.Foreground  = Get-Brush "#FBBF24"
        }
        "Ready" {
            $script:ImgActivateBtn.IsEnabled   = $false
            $script:ImgDeactivateBtn.IsEnabled = $true
            $script:ImgFreeVramBtn.IsEnabled   = $true
            $script:ImgGenBtn.IsEnabled        = $script:ImgPathsReadyForGen
            $script:ImgCancelBtn.Visibility    = "Collapsed"

            $modeTxt = if ($script:ImgExternalServer) { "Connected to external ComfyUI" } else { "Managed ComfyUI Ready" }
            $script:ImgStatusLabel.Text = "STATUS: $modeTxt (127.0.0.1:$($script:ImgConfig.Port))"
            $script:ImgStatusLabel.Foreground = Get-Brush "#4ADE80"
        }
        "Generating" {
            $script:ImgActivateBtn.IsEnabled   = $false
            $script:ImgDeactivateBtn.IsEnabled = $true
            $script:ImgFreeVramBtn.IsEnabled   = $false
            $script:ImgGenBtn.IsEnabled        = $false
            $script:ImgCancelBtn.Visibility    = "Visible"
            $script:ImgStatusLabel.Foreground  = Get-Brush "#A78BFA"
        }
    }
}

function Invoke-ImgFreeVramSync {
    if ($script:ImgState -ne "Ready") { return }
    try {
        $req = [System.Net.HttpWebRequest]::Create("$(Get-ImgBaseUrl)/free")
        $req.Method = "POST"
        $req.Timeout = 2000
        $req.ReadWriteTimeout = 2000
        $req.Proxy = $null
        $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes('{"unload_models":true,"free_memory":true}')
        $req.ContentType = "application/json"
        $req.ContentLength = $bytes.Length
        $st = $req.GetRequestStream()
        $st.Write($bytes, 0, $bytes.Length)
        $st.Close()
        $resp = $req.GetResponse()
        $resp.Close()
    } catch { }
    Update-ImgGpuReadout
}

function Start-ImgGenBackend {
    if ($script:ImgState -ne "Off") { return }

    # First check if ComfyUI is already running on the configured port
    try {
        $req = [System.Net.HttpWebRequest]::Create("$(Get-ImgBaseUrl)/system_stats")
        $req.Method = "GET"
        $req.Timeout = 700
        $req.Proxy = $null
        $resp = $req.GetResponse()
        $code = [int]$resp.StatusCode
        $resp.Close()
        if ($code -eq 200) {
            $script:ImgExternalServer = $true
            $script:ImgState = "Ready"
            Update-ImgGpuReadout
            Update-ImgUiState
            return
        }
    } catch { }

    if (-not $script:ImgPathsReadyForLaunch) {
        $script:ImgPathsExpander.IsExpanded = $true
        [System.Windows.MessageBox]::Show(
            "ComfyUI is not running on port $($script:ImgConfig.Port), and ComfyUI Folder or Python Executable is not configured.`r`nFill those in under Paths & Files first.",
            "ComfyUI Launch",
            "OK",
            "Warning"
        ) | Out-Null
        return
    }

    $mainPy = Join-Path $script:ImgConfig.ComfyDir "main.py"
    $argsList = New-Object System.Collections.Generic.List[string]
    $argsList.Add("-s")
    $argsList.Add("`"$mainPy`"")
    $argsList.Add("--listen 127.0.0.1")
    $argsList.Add("--port $($script:ImgConfig.Port)")
    $argsList.Add("--disable-auto-launch")
    if (-not [string]::IsNullOrWhiteSpace($script:ImgConfig.ExtraArgs)) {
        $argsList.Add($script:ImgConfig.ExtraArgs.Trim())
    }

    try {
        $script:ImgHost.Start($script:ImgConfig.PythonExe, ($argsList -join " "), $script:ImgConfig.ComfyDir)
    } catch {
        [System.Windows.MessageBox]::Show("Failed to start ComfyUI:`r`n$($_.Exception.Message)", "ComfyUI Error", "OK", "Error") | Out-Null
        return
    }

    $script:ImgExternalServer = $false
    $script:ImgState          = "Loading"
    $script:ImgLoadStartUtc   = [DateTime]::UtcNow
    $script:ImgStatusLabel.Text = "STATUS: Starting ComfyUI server... (0s)"
    Update-ImgUiState
    $script:ImgPollTimer.Start()
}

function Stop-ImgGenBackend {
    try { $script:ImgPollTimer.Stop() } catch { }
    try { $script:ImgGenTimer.Stop() } catch { }
    try { $script:ImgHealthWorker.Cancel() } catch { }
    try { $script:ImgSubmitWorker.Cancel() } catch { }
    try { $script:ImgHistoryWorker.Cancel() } catch { }
    try { $script:ImgDownloadWorker.Cancel() } catch { }

    if (-not $script:ImgExternalServer) {
        try { $script:ImgHost.Stop() } catch { }
    } else {
        # External server: just free VRAM if user clicked Deactivate
        Invoke-ImgFreeVramSync
    }

    $script:ImgState          = "Off"
    $script:ImgExternalServer = $false
    $script:ImgActivePromptId = ""
    if ($null -ne $script:ImgGenStatusText) { $script:ImgGenStatusText.Text = "" }
    if ($null -ne $script:ImgLogBox) { $script:ImgLogBox.Text = $script:ImgHost.GetLogs() }

    Update-ImgGpuReadout
    Update-ImgUiState
}

# ==============================================================================
# 5. GENERATION SUBMISSION, POLLING & OUTPUT SAVING
# ==============================================================================
function Build-PatchedWorkflowPayload {
    $wi = $script:ImgWorkflowInfo
    if ($null -eq $wi -or -not $wi.Valid) { throw "No valid API Workflow JSON loaded." }

    $rawText = [System.IO.File]::ReadAllText($script:ImgConfig.WorkflowJson, [System.Text.Encoding]::UTF8)
    $graph = $rawText | ConvertFrom-Json

    $posPrompt = if ($script:PosOutputBox) { $script:PosOutputBox.Text.Trim() } else { "" }
    $negPrompt = if ($script:NegOutputBox) { $script:NegOutputBox.Text.Trim() } else { "" }

    # 1. Inject Positive & Negative Prompts
    if ($wi.PosNodeId) {
        $pNode = Get-JsonProp $graph $wi.PosNodeId
        if ($pNode -and $pNode.inputs) { Set-JsonProp $pNode.inputs "text" $posPrompt }
    }
    if ($wi.NegNodeId) {
        $nNode = Get-JsonProp $graph $wi.NegNodeId
        if ($nNode -and $nNode.inputs) { Set-JsonProp $nNode.inputs "text" $negPrompt }
    }

    # 2. Optional Model / CLIP / VAE / LoRA File Overrides
    $usedModel = $wi.ModelDefault
    if ($wi.ModelNodeId -and -not [string]::IsNullOrWhiteSpace($script:ImgConfig.ModelFile)) {
        $rel = Get-ComfyRelativeModelName -FilePath $script:ImgConfig.ModelFile -ComfyDir $script:ImgConfig.ComfyDir -SubFolders @("checkpoints", "diffusion_models", "unet")
        $mNode = Get-JsonProp $graph $wi.ModelNodeId
        Set-JsonProp $mNode.inputs $wi.ModelField $rel
        $usedModel = $rel
    }

    $usedClip = $wi.ClipDefault
    if ($wi.ClipNodeId -and -not [string]::IsNullOrWhiteSpace($script:ImgConfig.ClipFile)) {
        $rel = Get-ComfyRelativeModelName -FilePath $script:ImgConfig.ClipFile -ComfyDir $script:ImgConfig.ComfyDir -SubFolders @("clip", "text_encoders")
        $cNode = Get-JsonProp $graph $wi.ClipNodeId
        Set-JsonProp $cNode.inputs $wi.ClipField $rel
        $usedClip = $rel
    }

    $usedVae = $wi.VaeDefault
    if ($wi.VaeNodeId -and -not [string]::IsNullOrWhiteSpace($script:ImgConfig.VaeFile)) {
        $rel = Get-ComfyRelativeModelName -FilePath $script:ImgConfig.VaeFile -ComfyDir $script:ImgConfig.ComfyDir -SubFolders @("vae")
        $vNode = Get-JsonProp $graph $wi.VaeNodeId
        Set-JsonProp $vNode.inputs $wi.VaeField $rel
        $usedVae = $rel
    }

    $usedLora = $wi.LoraDefault
    $usedLoraStr = $wi.LoraStrengthDef
    if ($wi.LoraNodeId) {
        $lNode = Get-JsonProp $graph $wi.LoraNodeId
        if (-not [string]::IsNullOrWhiteSpace($script:ImgConfig.LoraFile)) {
            $rel = Get-ComfyRelativeModelName -FilePath $script:ImgConfig.LoraFile -ComfyDir $script:ImgConfig.ComfyDir -SubFolders @("loras")
            Set-JsonProp $lNode.inputs "lora_name" $rel
            $usedLora = $rel
        }
        $strTxt = $script:ImgLoraStrBox.Text.Trim()
        if (-not [string]::IsNullOrWhiteSpace($strTxt)) {
            $sv = 1.0
            if ([double]::TryParse($strTxt, [System.Globalization.NumberStyles]::Float, $script:InvCulture, [ref]$sv)) {
                Set-JsonProp $lNode.inputs "strength_model" $sv
                if ($wi.LoraClass -eq "LoraLoader") { Set-JsonProp $lNode.inputs "strength_clip" $sv }
                $usedLoraStr = $sv
            }
        }
    }

    # 3. Workflow Master Boolean Switch (e.g. Node 110 in image_anima_base_v1.json)
    $swMap = @{}
    $usedSwitch = $null
    if ($wi.SwitchBoolId) {
        $bNode = Get-JsonProp $graph $wi.SwitchBoolId
        $swBool = [bool]$script:ImgSwitchCheck.IsChecked
        Set-JsonProp $bNode.inputs "value" $swBool
        $swMap[$wi.SwitchBoolId] = $swBool
        $usedSwitch = $swBool
    }

    # 4. Seed
    $seedVal = 0L
    if ([bool]$script:ImgRandomSeedCheck.IsChecked -or [string]::IsNullOrWhiteSpace($script:ImgSeedBox.Text)) {
        $rng = New-Object System.Random
        $hi = [int64]$rng.Next(1, 999999)
        $lo = [int64]$rng.Next(0, 999999999)
        $seedVal = ($hi * 1000000000L) + $lo
    } else {
        if (-not [int64]::TryParse($script:ImgSeedBox.Text.Trim(), [ref]$seedVal)) {
            throw "Seed must be a whole number."
        }
    }
    if ($wi.SeedNodeId) {
        $sdNode = Get-JsonProp $graph $wi.SeedNodeId
        Set-JsonProp $sdNode.inputs $wi.SeedField $seedVal
    }
    $script:ImgLastSeedUsed = $seedVal.ToString($script:InvCulture)

    # 5. Steps, CFG, Sampler, Scheduler Overrides
    $usedSteps = $wi.StepsDefault
    $usedCfg   = $wi.CfgDefault
    $usedSampler = $wi.SamplerDefault
    $usedSched   = $wi.SchedulerDefault

    if ($wi.SamplerId) {
        $sNode = Get-JsonProp $graph $wi.SamplerId
        $usedSteps = Resolve-ComfyScalarValue -Graph $graph -InputVal (Get-JsonProp $sNode.inputs "steps") -SwitchOverrides $swMap
        $usedCfg   = Resolve-ComfyScalarValue -Graph $graph -InputVal (Get-JsonProp $sNode.inputs "cfg") -SwitchOverrides $swMap

        $stTxt = $script:ImgStepsBox.Text.Trim()
        if (-not [string]::IsNullOrWhiteSpace($stTxt)) {
            $iv = 20
            if ([int]::TryParse($stTxt, [ref]$iv) -and $iv -ge 1) {
                Set-JsonProp $sNode.inputs "steps" $iv
                $usedSteps = $iv
            }
        }
        $cfgTxt = $script:ImgCfgBox.Text.Trim()
        if (-not [string]::IsNullOrWhiteSpace($cfgTxt)) {
            $fv = 4.0
            if ([double]::TryParse($cfgTxt, [System.Globalization.NumberStyles]::Float, $script:InvCulture, [ref]$fv) -and $fv -ge 0) {
                Set-JsonProp $sNode.inputs "cfg" $fv
                $usedCfg = $fv
            }
        }
        $selSamp = [string]$script:ImgSamplerCombo.SelectedItem
        if (-not [string]::IsNullOrWhiteSpace($selSamp) -and $selSamp -ne "(Use Workflow)") {
            Set-JsonProp $sNode.inputs "sampler_name" $selSamp
            $usedSampler = $selSamp
        }
        $selSch = [string]$script:ImgSchedulerCombo.SelectedItem
        if (-not [string]::IsNullOrWhiteSpace($selSch) -and $selSch -ne "(Use Workflow)") {
            Set-JsonProp $sNode.inputs "scheduler" $selSch
            $usedSched = $selSch
        }
    }

    # 6. Resolution & Batch Size Overrides
    $usedWidth = 0
    $usedHeight = 0
    if ($wi.LatentNodeId) {
        $latNode = Get-JsonProp $graph $wi.LatentNodeId
        $wTxt = $script:ImgWidthBox.Text.Trim()
        $hTxt = $script:ImgHeightBox.Text.Trim()
        $presetKey = [string]$script:ImgResCombo.SelectedItem
        if ($presetKey -ne "(Use Workflow)" -and -not [string]::IsNullOrWhiteSpace($wTxt) -and -not [string]::IsNullOrWhiteSpace($hTxt)) {
            $wv = 0; $hv = 0
            if ([int]::TryParse($wTxt, [ref]$wv) -and [int]::TryParse($hTxt, [ref]$hv) -and $wv -ge 64 -and $hv -ge 64) {
                Set-JsonProp $latNode.inputs "width" $wv
                Set-JsonProp $latNode.inputs "height" $hv
                $usedWidth = $wv; $usedHeight = $hv
            }
        }
        $bVal = 1
        if ([int]::TryParse([string]$script:ImgBatchCombo.SelectedItem, [ref]$bVal) -and $bVal -ge 1) {
            Set-JsonProp $latNode.inputs "batch_size" $bVal
        }
    }

    $snapPack = Get-CurrentWorkspaceSnapshot
    $meta = [ordered]@{
        GeneratedUtc      = [DateTime]::UtcNow.ToString("o")
        PositivePrompt    = $posPrompt
        NegativePrompt    = $negPrompt
        Seed              = $script:ImgLastSeedUsed
        Steps             = $usedSteps
        Cfg               = $usedCfg
        Sampler           = $usedSampler
        Scheduler         = $usedSched
        Width             = $usedWidth
        Height            = $usedHeight
        Model             = $usedModel
        Clip              = $usedClip
        Vae               = $usedVae
        Lora              = $usedLora
        LoraStrength      = $usedLoraStr
        WorkflowFile      = [System.IO.Path]::GetFileName($script:ImgConfig.WorkflowJson)
        SwitchValue       = $usedSwitch
        TagsFlat          = $snapPack.FlatTags
        WorkspaceSnapshot = $snapPack.Snapshot
    }

    $envelope = [ordered]@{
        prompt    = $graph
        client_id = $script:ImgClientId
    }
    return @{ PayloadJson = ($envelope | ConvertTo-Json -Depth 20 -Compress); Meta = $meta }
}

function Invoke-ImgGenGenerate {
    if ($script:ImgState -ne "Ready") { return }

    # Auto-unload Magic Prompt if enabled and active
    if ([bool]$script:ImgAutoFreeCheck.IsChecked) {
        if ((Get-Command Stop-MagicBackend -ErrorAction SilentlyContinue) -and $script:MagicState -and $script:MagicState -ne "Off") {
            Stop-MagicBackend
        }
    }

    try {
        $built = Build-PatchedWorkflowPayload
    } catch {
        [System.Windows.MessageBox]::Show("Could not prepare workflow:`r`n$($_.Exception.Message)", "Generate Image", "OK", "Warning") | Out-Null
        return
    }

    $script:ImgLastSubmittedJson = $built.PayloadJson
    $script:ImgPayloadBox.Text   = $built.PayloadJson
    $script:ImgActiveGenMeta     = $built.Meta
    $script:ImgActivePromptId    = ""
    $script:ImgPendingDownloads.Clear()
    $script:ImgCurrentSavedFiles.Clear()
    $script:ImgCurrentDlItem     = $null

    $script:ImgState        = "Generating"
    $script:ImgGenStartUtc  = [DateTime]::UtcNow
    $script:ImgGenStatusText.Text = "Submitting prompt to ComfyUI..."
    $script:ImgStatusLabel.Text   = "STATUS: Generating..."
    Update-ImgUiState

    $script:ImgSubmitWorker.StartPostJson("$(Get-ImgBaseUrl)/prompt", $built.PayloadJson, 30000)
    $script:ImgGenTimer.Start()
}

function Invoke-ImgCancelGeneration {
    try {
        $req = [System.Net.HttpWebRequest]::Create("$(Get-ImgBaseUrl)/interrupt")
        $req.Method = "POST"
        $req.Timeout = 2000
        $req.Proxy = $null
        $req.ContentLength = 0
        $resp = $req.GetResponse()
        $resp.Close()
    } catch { }

    $script:ImgGenTimer.Stop()
    $script:ImgSubmitWorker.Cancel()
    $script:ImgHistoryWorker.Cancel()
    $script:ImgDownloadWorker.Cancel()

    $script:ImgState = "Ready"
    $script:ImgActivePromptId = ""
    $script:ImgGenStatusText.Text = "Generation cancelled."
    Update-ImgUiState
}

function Add-ImgToSessionStrip([string]$FilePath) {
    if ([string]::IsNullOrWhiteSpace($FilePath) -or -not (Test-Path $FilePath)) { return }
    [void]$script:ImgSessionOutputs.Insert(0, $FilePath)

    $bmp = Load-BitmapUnlocked -Path $FilePath -DecodeWidth 120
    if ($null -eq $bmp) { return }

    $btn = New-Object System.Windows.Controls.Button
    $btn.Width = 76
    $btn.Height = 76
    $btn.Padding = "2"
    $btn.Margin = "0,0,6,0"
    $btn.Background = $script:Brushes.BgInput
    $btn.BorderBrush = $script:Brushes.BorderSub
    $btn.Cursor = "Hand"
    $btn.ToolTip = [System.IO.Path]::GetFileName($FilePath)
    $btn.Tag = $FilePath

    $img = New-Object System.Windows.Controls.Image
    $img.Source = $bmp
    $img.Stretch = "UniformToFill"
    $btn.Content = $img

    $btn.Add_Click({
        param($s, $e)
        Show-ImgInMainPreview $s.Tag
    })

    $script:ImgSessionStrip.Children.Insert(0, $btn)
    while ($script:ImgSessionStrip.Children.Count -gt 24) {
        $script:ImgSessionStrip.Children.RemoveAt($script:ImgSessionStrip.Children.Count - 1)
    }
}

function Show-ImgInMainPreview([string]$FilePath) {
    if ([string]::IsNullOrWhiteSpace($FilePath) -or -not (Test-Path $FilePath)) { return }
    $bmp = Load-BitmapUnlocked -Path $FilePath
    if ($null -eq $bmp) { return }

    $script:ImgLastPreviewPath = $FilePath
    $script:ImgPreviewImage.Source = $bmp
    $script:ImgPreviewPlaceholder.Visibility = "Collapsed"
    $script:ImgPreviewImage.Visibility = "Visible"

    $caption = "$([System.IO.Path]::GetFileName($FilePath))  |  $($bmp.PixelWidth)x$($bmp.PixelHeight)"
    $sidecar = [System.IO.Path]::ChangeExtension($FilePath, ".json")
    if (Test-Path $sidecar) {
        try {
            $m = [System.IO.File]::ReadAllText($sidecar, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($m.Seed) { $caption += "  |  Seed: $($m.Seed)" }
            if ($m.Steps) { $caption += "  |  Steps: $($m.Steps)" }
            if ($null -ne $m.Cfg) { $caption += "  |  CFG: $($m.Cfg)" }
            if ($m.Model) { $caption += "  |  $($m.Model)" }
        } catch { }
    }
    $script:ImgPreviewCaption.Text = $caption
    $script:ImgCopyImgBtn.IsEnabled     = $true
    $script:ImgSaveCopyBtn.IsEnabled    = $true
    $script:ImgSendMagicBtn.IsEnabled   = $true
    $script:ImgCopySeedBtn.IsEnabled    = $true
    $script:ImgInspectCurBtn.IsEnabled  = $true
}

function Save-DownloadedOutputImage {
    param([byte[]]$Bytes, [string]$ComfyFileName, [string]$ComfySubfolder, [string]$ComfyType, [int]$Index)
    $outDir = $script:ImgConfig.OutputDir
    if ([string]::IsNullOrWhiteSpace($outDir)) { $outDir = $script:ImgDefaultOutputDir }
    if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

    $destPath = ""
    # Avoid duplicating PNG if OutputDir IS ComfyUI's own output folder
    if ($ComfyType -eq "output" -and -not [string]::IsNullOrWhiteSpace($script:ImgConfig.ComfyDir)) {
        $comfyOutRoot = [System.IO.Path]::GetFullPath((Join-Path $script:ImgConfig.ComfyDir "output")).TrimEnd('\')
        $targetRoot   = [System.IO.Path]::GetFullPath($outDir).TrimEnd('\')
        if ($comfyOutRoot.Equals($targetRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            $cand = if ([string]::IsNullOrWhiteSpace($ComfySubfolder)) { Join-Path $comfyOutRoot $ComfyFileName } else { Join-Path (Join-Path $comfyOutRoot $ComfySubfolder) $ComfyFileName }
            if (Test-Path $cand) { $destPath = $cand }
        }
    }

    if ([string]::IsNullOrEmpty($destPath)) {
        $stamp = Get-Date -Format "yyyyMMdd_HHmmss"
        $ext = [System.IO.Path]::GetExtension($ComfyFileName)
        if ([string]::IsNullOrWhiteSpace($ext)) { $ext = ".png" }
        $baseName = "PD_${stamp}_$($Index.ToString('00'))$ext"
        $destPath = Join-Path $outDir $baseName
        $c = 1
        while (Test-Path $destPath) {
            $destPath = Join-Path $outDir "PD_${stamp}_$($Index.ToString('00'))_$c$ext"
            $c++
        }
        [System.IO.File]::WriteAllBytes($destPath, $Bytes)
    }

    # Measure actual PNG dimensions and write sidecar JSON
    $bmp = Load-BitmapUnlocked -Path $destPath
    if ($null -ne $script:ImgActiveGenMeta) {
        $metaCopy = [ordered]@{}
        foreach ($k in $script:ImgActiveGenMeta.Keys) { $metaCopy[$k] = $script:ImgActiveGenMeta[$k] }
        $metaCopy["ImageFile"] = [System.IO.Path]::GetFileName($destPath)
        if ($null -ne $bmp) {
            $metaCopy["Width"]  = $bmp.PixelWidth
            $metaCopy["Height"] = $bmp.PixelHeight
        }
        $sidecarPath = [System.IO.Path]::ChangeExtension($destPath, ".json")
        $json = $metaCopy | ConvertTo-Json -Depth 14
        [System.IO.File]::WriteAllText($sidecarPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    }

    return $destPath
}

# ==============================================================================
# 6. ASYNC TIMERS (COMFYUI STARTUP & GENERATION POLLING)
# ==============================================================================
$script:ImgPollTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:ImgPollTimer.Interval = [TimeSpan]::FromMilliseconds(600)
$script:ImgPollTimer.Add_Tick({
    if ($script:ImgState -ne "Loading") {
        $script:ImgPollTimer.Stop()
        return
    }

    $elapsed = [int]([DateTime]::UtcNow - $script:ImgLoadStartUtc).TotalSeconds
    $script:ImgStatusLabel.Text = "STATUS: Starting ComfyUI server... (${elapsed}s)"
    $script:ImgLogBox.Text = $script:ImgHost.GetLogs()

    if (-not $script:ImgHost.IsRunning) {
        $code = $script:ImgHost.ExitCode
        $logs = $script:ImgHost.GetLogs()
        Stop-ImgGenBackend
        $script:ImgLogBox.Text = $logs
        $script:ImgLogExpander.IsExpanded = $true
        [System.Windows.MessageBox]::Show(
            "ComfyUI exited unexpectedly during startup (exit code $code).`r`nCheck the ComfyUI Backend Log expander below.",
            "ComfyUI Startup Error",
            "OK",
            "Error"
        ) | Out-Null
        return
    }

    if ($script:ImgHealthWorker.IsDone -and $script:ImgHealthWorker.Success -and $script:ImgHealthWorker.StatusCode -eq 200) {
        $script:ImgPollTimer.Stop()
        $script:ImgState = "Ready"
        Update-ImgGpuReadout
        Update-ImgUiState
        return
    }

    if (-not $script:ImgHealthWorker.IsBusy) {
        $script:ImgHealthWorker.StartGet("$(Get-ImgBaseUrl)/system_stats", 900)
    }
})

$script:ImgGenTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:ImgGenTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$script:ImgGenTimer.Add_Tick({
    if ($script:ImgState -ne "Generating") {
        $script:ImgGenTimer.Stop()
        return
    }

    $elapsed = ([DateTime]::UtcNow - $script:ImgGenStartUtc).TotalSeconds
    if (-not $script:ImgExternalServer) {
        $script:ImgLogBox.Text = $script:ImgHost.GetLogs()
        if (-not $script:ImgHost.IsRunning) {
            $script:ImgGenTimer.Stop()
            $logs = $script:ImgHost.GetLogs()
            Stop-ImgGenBackend
            $script:ImgLogBox.Text = $logs
            $script:ImgLogExpander.IsExpanded = $true
            [System.Windows.MessageBox]::Show("ComfyUI stopped unexpectedly during generation. Check the Backend Log.", "Image Gen Error", "OK", "Error") | Out-Null
            return
        }
    }

    # Phase A: Wait for POST /prompt to return prompt_id
    if ([string]::IsNullOrEmpty($script:ImgActivePromptId)) {
        if (-not $script:ImgSubmitWorker.IsDone) {
            $script:ImgGenStatusText.Text = "Submitting workflow... ($($elapsed.ToString('0.0', $script:InvCulture))s)"
            return
        }
        if (-not $script:ImgSubmitWorker.Success) {
            $script:ImgGenTimer.Stop()
            $script:ImgState = "Ready"
            Update-ImgUiState
            $script:ImgLogExpander.IsExpanded = $true
            $script:ImgGenStatusText.Text = "Submit failed."
            [System.Windows.MessageBox]::Show("ComfyUI rejected workflow:`r`n$($script:ImgSubmitWorker.ErrorText)", "ComfyUI Error", "OK", "Error") | Out-Null
            return
        }
        try {
            $respObj = $script:ImgSubmitWorker.ResponseText | ConvertFrom-Json
            if ($respObj.prompt_id) {
                $script:ImgActivePromptId = [string]$respObj.prompt_id
                $script:ImgGenStatusText.Text = "Queued ($($script:ImgActivePromptId.Substring(0,8)))... ($($elapsed.ToString('0.0', $script:InvCulture))s)"
            } else {
                throw "No prompt_id returned: $($script:ImgSubmitWorker.ResponseText)"
            }
        } catch {
            $script:ImgGenTimer.Stop()
            $script:ImgState = "Ready"
            Update-ImgUiState
            [System.Windows.MessageBox]::Show("Invalid response from ComfyUI:`r`n$($_.Exception.Message)", "ComfyUI Error", "OK", "Error") | Out-Null
            return
        }
        return
    }

    # Phase C: Downloading finished images one by one
    if ($script:ImgPendingDownloads.Count -gt 0 -or $null -ne $script:ImgCurrentDlItem) {
        if ($null -ne $script:ImgCurrentDlItem) {
            if (-not $script:ImgDownloadWorker.IsDone) { return }
            $item = $script:ImgCurrentDlItem
            $script:ImgCurrentDlItem = $null
            if ($script:ImgDownloadWorker.Success -and $null -ne $script:ImgDownloadWorker.ResponseBytes) {
                $savedPath = Save-DownloadedOutputImage -Bytes $script:ImgDownloadWorker.ResponseBytes -ComfyFileName $item.Filename -ComfySubfolder $item.Subfolder -ComfyType $item.Type -Index $item.Index
                [void]$script:ImgCurrentSavedFiles.Add($savedPath)
                Add-ImgToSessionStrip $savedPath
                if ($script:ImgCurrentSavedFiles.Count -eq 1) {
                    Show-ImgInMainPreview $savedPath
                }
            }
        }

        if ($script:ImgPendingDownloads.Count -gt 0) {
            $next = $script:ImgPendingDownloads[0]
            $script:ImgPendingDownloads.RemoveAt(0)
            $script:ImgCurrentDlItem = $next
            $fnEsc  = [System.Uri]::EscapeDataString($next.Filename)
            $subEsc = [System.Uri]::EscapeDataString($next.Subfolder)
            $typEsc = [System.Uri]::EscapeDataString($next.Type)
            $url = "$(Get-ImgBaseUrl)/view?filename=$fnEsc&subfolder=$subEsc&type=$typEsc"
            $script:ImgGenStatusText.Text = "Downloading image $($next.Index)..."
            $script:ImgDownloadWorker.StartGetBytes($url, 30000)
            return
        }

        # All downloads finished
        $script:ImgGenTimer.Stop()
        $script:ImgState = "Ready"
        $script:ImgActivePromptId = ""
        $script:ImgGalleryDirty = $true
        $script:ImgGenStatusText.Text = "Done in $($elapsed.ToString('0.0', $script:InvCulture))s ($($script:ImgCurrentSavedFiles.Count) image(s), Seed $($script:ImgLastSeedUsed))."
        Update-ImgGpuReadout
        Update-ImgUiState
        return
    }

    # Phase B: Poll /history/{prompt_id}
    $script:ImgGenStatusText.Text = "Generating... ($($elapsed.ToString('0.0', $script:InvCulture))s)"
    if ($script:ImgHistoryWorker.IsBusy) { return }

    if ($script:ImgHistoryWorker.IsDone -and $script:ImgHistoryWorker.Success -and -not [string]::IsNullOrWhiteSpace($script:ImgHistoryWorker.ResponseText)) {
        try {
            $histObj = $script:ImgHistoryWorker.ResponseText | ConvertFrom-Json
            $entry = Get-JsonProp $histObj $script:ImgActivePromptId
            if ($null -ne $entry) {
                $statusStr = if ($entry.status) { [string]$entry.status.status_str } else { "" }
                if ($statusStr -eq "error") {
                    $script:ImgGenTimer.Stop()
                    $script:ImgState = "Ready"
                    $script:ImgActivePromptId = ""
                    Update-ImgUiState
                    $script:ImgLogExpander.IsExpanded = $true
                    $script:ImgGenStatusText.Text = "ComfyUI execution error."
                    [System.Windows.MessageBox]::Show("ComfyUI reported an execution error. Check the ComfyUI Backend Log below.", "Generation Failed", "OK", "Error") | Out-Null
                    return
                }

                $foundImgs = New-Object System.Collections.ArrayList
                if ($null -ne $entry.outputs) {
                    $idx = 1
                    foreach ($op in $entry.outputs.PSObject.Properties) {
                        $imgs = Get-JsonProp $op.Value "images"
                        if ($null -ne $imgs) {
                            foreach ($im in @($imgs)) {
                                if ($im.filename) {
                                    [void]$foundImgs.Add([PSCustomObject]@{
                                        Filename  = [string]$im.filename
                                        Subfolder = if ($im.subfolder) { [string]$im.subfolder } else { "" }
                                        Type      = if ($im.type) { [string]$im.type } else { "output" }
                                        Index     = $idx
                                    })
                                    $idx++
                                }
                            }
                        }
                    }
                }

                if ($foundImgs.Count -gt 0) {
                    foreach ($fi in $foundImgs) { [void]$script:ImgPendingDownloads.Add($fi) }
                    return
                } elseif ($entry.status -and $entry.status.completed) {
                    $script:ImgGenTimer.Stop()
                    $script:ImgState = "Ready"
                    $script:ImgActivePromptId = ""
                    Update-ImgUiState
                    $script:ImgGenStatusText.Text = "Completed with no output images."
                    return
                }
            }
        } catch { }
    }

    $script:ImgHistoryWorker.StartGet("$(Get-ImgBaseUrl)/history/$($script:ImgActivePromptId)", 3000)
})

# ==============================================================================
# 7. GALLERY SCANNER, SEARCH FILTER, RESIZABLE GRID & INSPECTOR POPUP
# ==============================================================================
function Scan-ImgGalleryFolder {
    $script:ImgGalleryAllItems.Clear()
    $dir = $script:ImgConfig.OutputDir
    if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path $dir)) {
        $script:ImgGalleryCountLbl.Text = "Output folder not found"
        $script:ImgGalleryWrap.Children.Clear()
        return
    }

    $files = @(Get-ChildItem -Path $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -match '^\.(png|jpg|jpeg|webp)$' })

    foreach ($f in $files) {
        $sidecarPath = [System.IO.Path]::ChangeExtension($f.FullName, ".json")
        $pos = ""; $neg = ""; $seed = ""; $model = ""; $lora = ""; $steps = ""; $cfg = ""; $sampler = ""; $res = ""
        $hasSnap = $false
        $tagsText = ""

        if (Test-Path $sidecarPath) {
            try {
                $m = [System.IO.File]::ReadAllText($sidecarPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                if ($m.PositivePrompt) { $pos = [string]$m.PositivePrompt }
                if ($m.NegativePrompt) { $neg = [string]$m.NegativePrompt }
                if ($m.Seed)           { $seed = [string]$m.Seed }
                if ($m.Model)          { $model = [string]$m.Model }
                if ($m.Lora)           { $lora = [string]$m.Lora }
                if ($m.Steps)          { $steps = [string]$m.Steps }
                if ($null -ne $m.Cfg)  { $cfg = [string]$m.Cfg }
                if ($m.Sampler)        { $sampler = [string]$m.Sampler }
                if ($m.Width -and $m.Height) { $res = "$($m.Width)x$($m.Height)" }
                if ($null -ne $m.TagsFlat) { $tagsText = (@($m.TagsFlat) -join " ") }
                $hasSnap = ($null -ne $m.WorkspaceSnapshot)
            } catch { }
        } elseif ($f.Extension -ieq ".png") {
            # Fallback: inspect embedded ComfyUI PNG metadata chunk
            $chunks = [PromptDesignerImageGen.PngMetaHelper]::ReadTextChunks($f.FullName)
            if ($chunks.ContainsKey("prompt")) {
                $rawP = $chunks["prompt"]
                $tagsText = $rawP
                try {
                    $g = $rawP | ConvertFrom-Json
                    foreach ($np in $g.PSObject.Properties) {
                        $ct = [string](Get-JsonProp $np.Value "class_type")
                        $inp = Get-JsonProp $np.Value "inputs"
                        if ($ct -match 'CLIPTextEncode' -and $inp) {
                            $t = [string](Get-JsonProp $inp "text")
                            $title = if ($np.Value._meta -and $np.Value._meta.title) { [string]$np.Value._meta.title } else { "" }
                            if ($title -match '(?i)neg') { if (-not $neg) { $neg = $t } }
                            elseif (-not $pos) { $pos = $t }
                        } elseif ($ct -eq "KSampler" -and $inp) {
                            if (-not $seed) { $seed = [string](Get-JsonProp $inp "seed") }
                        } elseif ($ct -in @("UNETLoader", "CheckpointLoaderSimple") -and $inp) {
                            $mn = Get-JsonProp $inp "unet_name"
                            if (-not $mn) { $mn = Get-JsonProp $inp "ckpt_name" }
                            if ($mn -and -not $model) { $model = [string]$mn }
                        } elseif ($ct -in @("LoraLoader", "LoraLoaderModelOnly") -and $inp) {
                            $ln = Get-JsonProp $inp "lora_name"
                            if ($ln -and -not $lora) { $lora = [string]$ln }
                        }
                    }
                } catch { }
            }
        }

        $haystack = ("$($f.Name) $pos $neg $tagsText $model $lora $seed $res $sampler").ToLowerInvariant()
        [void]$script:ImgGalleryAllItems.Add([PSCustomObject]@{
            FilePath      = $f.FullName
            FileName      = $f.Name
            SidecarPath   = $sidecarPath
            HasSidecar    = (Test-Path $sidecarPath)
            HasSnapshot   = $hasSnap
            LastWriteUtc  = $f.LastWriteTimeUtc
            DisplayDate   = $f.LastWriteTime.ToString("yyyy-MM-dd HH:mm")
            Positive      = $pos
            Negative      = $neg
            Seed          = $seed
            Model         = $model
            Lora          = $lora
            Steps         = $steps
            Cfg           = $cfg
            Sampler       = $sampler
            Resolution    = $res
            Haystack      = $haystack
        })
    }

    $script:ImgGalleryDirty = $false
    $script:ImgGalleryPage = 0
    Apply-ImgGalleryFilter
}

function Parse-ImgSearchTerms([string]$Query) {
    $inc = New-Object System.Collections.Generic.List[string]
    $exc = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($Query)) { return @{ Include = $inc; Exclude = $exc } }

    $matches = [regex]::Matches($Query, '(-?"[^"]+"|\S+)')
    foreach ($m in $matches) {
        $tok = $m.Value.Trim()
        if ([string]::IsNullOrWhiteSpace($tok)) { continue }
        $isNeg = $false
        if ($tok.StartsWith("-") -and $tok.Length -gt 1) {
            $isNeg = $true
            $tok = $tok.Substring(1)
        }
        $tok = $tok.Trim('"').ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($tok)) { continue }
        if ($isNeg) { $exc.Add($tok) } else { $inc.Add($tok) }
    }
    return @{ Include = $inc; Exclude = $exc }
}

function Apply-ImgGalleryFilter {
    $script:ImgRenderTimer.Stop()
    $script:ImgGalleryFiltered.Clear()

    $q = if ($script:ImgSearchBox) { $script:ImgSearchBox.Text.Trim() } else { "" }
    $terms = Parse-ImgSearchTerms $q

    $arr = @($script:ImgGalleryAllItems)
    $sortMode = if ($script:ImgSortCombo -and $script:ImgSortCombo.SelectedItem) { [string]$script:ImgSortCombo.SelectedItem } else { "Newest First" }
    switch ($sortMode) {
        "Oldest First" { $arr = @($arr | Sort-Object LastWriteUtc) }
        "Filename A-Z" { $arr = @($arr | Sort-Object FileName) }
        default        { $arr = @($arr | Sort-Object LastWriteUtc -Descending) }
    }

    foreach ($it in $arr) {
        $ok = $true
        foreach ($t in $terms.Include) {
            if ($it.Haystack.IndexOf($t, [System.StringComparison]::Ordinal) -lt 0) { $ok = $false; break }
        }
        if ($ok) {
            foreach ($t in $terms.Exclude) {
                if ($it.Haystack.IndexOf($t, [System.StringComparison]::Ordinal) -ge 0) { $ok = $false; break }
            }
        }
        if ($ok) { [void]$script:ImgGalleryFiltered.Add($it) }
    }

    $totalPages = [Math]::Max(1, [int][Math]::Ceiling($script:ImgGalleryFiltered.Count / [double]$script:ImgGalleryPageSize))
    if ($script:ImgGalleryPage -ge $totalPages) { $script:ImgGalleryPage = $totalPages - 1 }
    if ($script:ImgGalleryPage -lt 0) { $script:ImgGalleryPage = 0 }

    Render-ImgGalleryPage
}

function Render-ImgGalleryPage {
    $script:ImgRenderTimer.Stop()
    $script:ImgGalleryWrap.Children.Clear()
    $script:ImgGalleryTiles.Clear()

    $total = $script:ImgGalleryFiltered.Count
    $allCnt = $script:ImgGalleryAllItems.Count
    $totalPages = [Math]::Max(1, [int][Math]::Ceiling($total / [double]$script:ImgGalleryPageSize))

    $script:ImgGalleryCountLbl.Text = "Showing $total of $allCnt image(s)"
    $script:ImgPageLabel.Text = "Page $($script:ImgGalleryPage + 1) / $totalPages"
    $script:ImgPrevPageBtn.IsEnabled = ($script:ImgGalleryPage -gt 0)
    $script:ImgNextPageBtn.IsEnabled = ($script:ImgGalleryPage -lt ($totalPages - 1))

    if ($total -eq 0) {
        $emptyLbl = New-Object System.Windows.Controls.TextBlock
        $emptyLbl.Text = if ($allCnt -eq 0) { "No images found in the configured Output Folder yet." } else { "No images match the current search filter." }
        $emptyLbl.Foreground = $script:Brushes.TextGhost
        $emptyLbl.FontStyle = "Italic"
        $emptyLbl.Margin = "8"
        [void]$script:ImgGalleryWrap.Children.Add($emptyLbl)
        return
    }

    $script:ImgRenderStartIdx = $script:ImgGalleryPage * $script:ImgGalleryPageSize
    $script:ImgRenderEndIdx   = [Math]::Min($total, $script:ImgRenderStartIdx + $script:ImgGalleryPageSize)
    $script:ImgRenderQueueIdx = $script:ImgRenderStartIdx
    $script:ImgRenderTimer.Start()
}

function Update-ImgGalleryTileSizes([double]$NewSize) {
    $imgH = [Math]::Max(80, [int]($NewSize - 12))
    foreach ($tileRec in $script:ImgGalleryTiles) {
        $tileRec.Card.Width = $NewSize
        $tileRec.ImageHost.Height = $imgH
    }
}

function Show-ImgInspectorDialog($Item) {
    if ($null -eq $Item -or -not (Test-Path $Item.FilePath)) { return }

    $dlg = New-Object System.Windows.Window
    $dlg.Title = "Image Inspector - $($Item.FileName)"
    $dlg.Width = 1120
    $dlg.Height = 760
    $dlg.MinWidth = 820
    $dlg.MinHeight = 540
    $dlg.WindowStartupLocation = "CenterOwner"
    $dlg.Background = $script:Brushes.BgMain
    $dlg.Foreground = $script:Brushes.TextMain
    if ($script:MainWindow -and $script:MainWindow.IsLoaded) { $dlg.Owner = $script:MainWindow }

    $grid = New-Object System.Windows.Controls.Grid
    $grid.Margin = "12"
    $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = New-Object System.Windows.GridLength(1.4, [System.Windows.GridUnitType]::Star)
    $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = New-Object System.Windows.GridLength(12)
    $c2 = New-Object System.Windows.Controls.ColumnDefinition; $c2.Width = New-Object System.Windows.GridLength(1.0, [System.Windows.GridUnitType]::Star)
    [void]$grid.ColumnDefinitions.Add($c0)
    [void]$grid.ColumnDefinitions.Add($c1)
    [void]$grid.ColumnDefinitions.Add($c2)

    # Left: Full-resolution image preview
    $imgCard = New-Object System.Windows.Controls.Border
    $imgCard.Background = $script:Brushes.BgCard
    $imgCard.BorderBrush = $script:Brushes.BorderSub
    $imgCard.BorderThickness = "1"
    $imgCard.CornerRadius = "6"
    $imgCard.Padding = "8"

    $bmp = Load-BitmapUnlocked -Path $Item.FilePath
    $img = New-Object System.Windows.Controls.Image
    $img.Source = $bmp
    $img.Stretch = "Uniform"
    $imgCard.Child = $img
    [System.Windows.Controls.Grid]::SetColumn($imgCard, 0)
    [void]$grid.Children.Add($imgCard)

    # Right: Metadata + Prompts + Actions
    $rightGrid = New-Object System.Windows.Controls.Grid
    $rr0 = New-Object System.Windows.Controls.RowDefinition; $rr0.Height = "Auto"
    $rr1 = New-Object System.Windows.Controls.RowDefinition; $rr1.Height = "*"
    $rr2 = New-Object System.Windows.Controls.RowDefinition; $rr2.Height = "Auto"
    [void]$rightGrid.RowDefinitions.Add($rr0)
    [void]$rightGrid.RowDefinitions.Add($rr1)
    [void]$rightGrid.RowDefinitions.Add($rr2)

    $metaCard = New-Object System.Windows.Controls.Border
    $metaCard.Background = $script:Brushes.BgCard
    $metaCard.BorderBrush = $script:Brushes.BorderSub
    $metaCard.BorderThickness = "1"
    $metaCard.CornerRadius = "6"
    $metaCard.Padding = "10"
    $metaCard.Margin = "0,0,0,8"

    $metaLines = New-Object System.Collections.Generic.List[string]
    $dimTxt = if ($bmp) { "$($bmp.PixelWidth) x $($bmp.PixelHeight)" } else { $Item.Resolution }
    $metaLines.Add("File: $($Item.FileName)  ($($Item.DisplayDate))")
    $metaLines.Add("Dimensions: $dimTxt")
    if ($Item.Seed)    { $metaLines.Add("Seed: $($Item.Seed)") }
    if ($Item.Steps -or $Item.Cfg -or $Item.Sampler) {
        $metaLines.Add("Steps: $($Item.Steps)  |  CFG: $($Item.Cfg)  |  Sampler: $($Item.Sampler)")
    }
    if ($Item.Model)   { $metaLines.Add("Model: $($Item.Model)") }
    if ($Item.Lora)    { $metaLines.Add("LoRA: $($Item.Lora)") }

    $metaTb = New-Object System.Windows.Controls.TextBlock
    $metaTb.Text = ($metaLines -join "`r`n")
    $metaTb.Foreground = $script:Brushes.TextMain
    $metaTb.FontSize = 12
    $metaTb.TextWrapping = "Wrap"
    $metaCard.Child = $metaTb
    [System.Windows.Controls.Grid]::SetRow($metaCard, 0)
    [void]$rightGrid.Children.Add($metaCard)

    # Prompt display boxes
    $pGrid = New-Object System.Windows.Controls.Grid
    $pr0 = New-Object System.Windows.Controls.RowDefinition; $pr0.Height = "Auto"
    $pr1 = New-Object System.Windows.Controls.RowDefinition; $pr1.Height = New-Object System.Windows.GridLength(2, [System.Windows.GridUnitType]::Star)
    $pr2 = New-Object System.Windows.Controls.RowDefinition; $pr2.Height = "Auto"
    $pr3 = New-Object System.Windows.Controls.RowDefinition; $pr3.Height = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    [void]$pGrid.RowDefinitions.Add($pr0)
    [void]$pGrid.RowDefinitions.Add($pr1)
    [void]$pGrid.RowDefinitions.Add($pr2)
    [void]$pGrid.RowDefinitions.Add($pr3)

    $lblP = New-Object System.Windows.Controls.TextBlock
    $lblP.Text = "Positive Prompt"
    $lblP.Foreground = $script:Brushes.Accent
    $lblP.FontWeight = "SemiBold"
    $lblP.Margin = "0,0,0,4"
    [System.Windows.Controls.Grid]::SetRow($lblP, 0)
    [void]$pGrid.Children.Add($lblP)

    $tbP = New-Object System.Windows.Controls.TextBox
    $tbP.Text = $Item.Positive
    $tbP.IsReadOnly = $true
    $tbP.TextWrapping = "Wrap"
    $tbP.VerticalScrollBarVisibility = "Auto"
    $tbP.Background = $script:Brushes.BgCard
    $tbP.Foreground = $script:Brushes.TextMain
    $tbP.BorderBrush = $script:Brushes.BorderSub
    $tbP.Padding = "7,5"
    $tbP.FontFamily = "Consolas"
    $tbP.FontSize = 11.5
    $tbP.Margin = "0,0,0,8"
    [System.Windows.Controls.Grid]::SetRow($tbP, 1)
    [void]$pGrid.Children.Add($tbP)

    $lblN = New-Object System.Windows.Controls.TextBlock
    $lblN.Text = "Negative Prompt"
    $lblN.Foreground = Get-Brush "#FF6B6B"
    $lblN.FontWeight = "SemiBold"
    $lblN.Margin = "0,0,0,4"
    [System.Windows.Controls.Grid]::SetRow($lblN, 2)
    [void]$pGrid.Children.Add($lblN)

    $tbN = New-Object System.Windows.Controls.TextBox
    $tbN.Text = $Item.Negative
    $tbN.IsReadOnly = $true
    $tbN.TextWrapping = "Wrap"
    $tbN.VerticalScrollBarVisibility = "Auto"
    $tbN.Background = $script:Brushes.BgCard
    $tbN.Foreground = $script:Brushes.TextMain
    $tbN.BorderBrush = $script:Brushes.BorderSub
    $tbN.Padding = "7,5"
    $tbN.FontFamily = "Consolas"
    $tbN.FontSize = 11.5
    $tbN.Margin = "0,0,0,10"
    [System.Windows.Controls.Grid]::SetRow($tbN, 3)
    [void]$pGrid.Children.Add($tbN)

    [System.Windows.Controls.Grid]::SetRow($pGrid, 1)
    [void]$rightGrid.Children.Add($pGrid)


    # Action buttons
    $actWrap = New-Object System.Windows.Controls.WrapPanel
    $btnLoadWs   = New-SmallButton -Text "Load Prompt into Workspace" -BgHex "#7C5CFF" -Height 28 -Padding "10,2"
    $btnToMagic  = New-SmallButton -Text "Send to Magic Prompt"       -BgHex "#342E54" -Height 28 -Padding "10,2"
    $btnCopyImg  = New-SmallButton -Text "Copy Image"                 -BgHex "#2A3648" -Height 28 -Padding "10,2"
    $btnCopyPos  = New-SmallButton -Text "Copy Positive"              -BgHex "#2A3648" -Height 28 -Padding "10,2"
    $btnCopySeed = New-SmallButton -Text "Copy Seed"                  -BgHex "#2A3648" -Height 28 -Padding "10,2"
    $btnUseSeed  = New-SmallButton -Text "Lock Seed in Generate"      -BgHex "#2A3648" -Height 28 -Padding "10,2"
    $btnExplorer = New-SmallButton -Text "Show in Explorer"           -BgHex "#2A2A38" -Height 28 -Padding "10,2"
    $btnDel      = New-SmallButton -Text "Delete Image"               -BgHex "#B83B3B" -Height 28 -Padding "10,2"

    $btnLoadWs.IsEnabled   = $Item.HasSnapshot
    $btnCopySeed.IsEnabled = (-not [string]::IsNullOrWhiteSpace($Item.Seed))
    $btnUseSeed.IsEnabled  = (-not [string]::IsNullOrWhiteSpace($Item.Seed))
    foreach ($b in @($btnLoadWs, $btnToMagic, $btnCopyImg, $btnCopyPos, $btnCopySeed, $btnUseSeed, $btnExplorer, $btnDel)) {
        $b.Margin = "0,0,6,6"
        [void]$actWrap.Children.Add($b)
    }

    $btnLoadWs.Add_Click({
        try {
            $raw = [System.IO.File]::ReadAllText($Item.SidecarPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($null -ne $raw.WorkspaceSnapshot) {
                Restore-WorkspaceSnapshot $raw.WorkspaceSnapshot
                $dlg.Close()
            }
        } catch {
            [System.Windows.MessageBox]::Show("Could not restore snapshot:`r`n$($_.Exception.Message)", "Load Prompt", "OK", "Error") | Out-Null
        }
    })
    $btnToMagic.Add_Click({
        Send-ImagePathToMagicPrompt $Item.FilePath
        $dlg.Close()
    })
    $btnCopyImg.Add_Click({
        Copy-ImageFileToClipboard -FilePath $Item.FilePath
    })
    $btnCopyPos.Add_Click({
        if (-not [string]::IsNullOrEmpty($Item.Positive)) { [System.Windows.Clipboard]::SetText($Item.Positive) }
    })
    $btnCopySeed.Add_Click({
        if (-not [string]::IsNullOrEmpty($Item.Seed)) { [System.Windows.Clipboard]::SetText($Item.Seed) }
    })
    $btnUseSeed.Add_Click({
        if (-not [string]::IsNullOrEmpty($Item.Seed)) {
            $script:ImgRandomSeedCheck.IsChecked = $false
            $script:ImgSeedBox.Text = $Item.Seed
            $script:ImgSubTabs.SelectedIndex = 0
            $dlg.Close()
        }
    })
    $btnExplorer.Add_Click({
        Start-Process "explorer.exe" -ArgumentList "/select,`"$($Item.FilePath)`""
    })
    $btnDel.Add_Click({
        $ans = [System.Windows.MessageBox]::Show(
            "Permanently delete '$($Item.FileName)' (and its metadata file)?",
            "Delete Image",
            "YesNo",
            "Warning"
        )
        if ($ans -eq "Yes") {
            try {
                if (Test-Path $Item.FilePath) { Remove-Item -Path $Item.FilePath -Force }
                if (Test-Path $Item.SidecarPath) { Remove-Item -Path $Item.SidecarPath -Force }
                $script:ImgGalleryDirty = $true
                $dlg.Close()
                Scan-ImgGalleryFolder
            } catch {
                [System.Windows.MessageBox]::Show("Delete failed:`r`n$($_.Exception.Message)", "Delete Error", "OK", "Error") | Out-Null
            }
        }
    })

    [System.Windows.Controls.Grid]::SetRow($actWrap, 2)
    [void]$rightGrid.Children.Add($actWrap)

    [System.Windows.Controls.Grid]::SetColumn($rightGrid, 2)
    [void]$grid.Children.Add($rightGrid)
    $dlg.Content = $grid
    [void]$dlg.ShowDialog()
}

# Chunked gallery tile renderer (keeps WPF UI smooth on large folders)
$script:ImgRenderTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:ImgRenderTimer.Interval = [TimeSpan]::FromMilliseconds(15)
$script:ImgRenderTimer.Add_Tick({
    $batch = 12
    $size = [double]$script:ImgSizeSlider.Value
    $imgH = [Math]::Max(80, [int]($size - 12))

    while ($batch -gt 0 -and $script:ImgRenderQueueIdx -lt $script:ImgRenderEndIdx) {
        $item = $script:ImgGalleryFiltered[$script:ImgRenderQueueIdx]
        $script:ImgRenderQueueIdx++
        $batch--

        $card = New-Object System.Windows.Controls.Border
        $card.Width = $size
        $card.Background = $script:Brushes.BgCard
        $card.BorderBrush = $script:Brushes.BorderSub
        $card.BorderThickness = "1"
        $card.CornerRadius = "5"
        $card.Padding = "5"
        $card.Margin = "0,0,8,8"
        $card.Cursor = "Hand"
        $card.Tag = $item

        $sp = New-Object System.Windows.Controls.StackPanel

        $imgHost = New-Object System.Windows.Controls.Border
        $imgHost.Height = $imgH
        $imgHost.Background = $script:Brushes.BgMain
        $imgHost.CornerRadius = "3"
        $imgHost.ClipToBounds = $true

        $bmp = Load-BitmapUnlocked -Path $item.FilePath -DecodeWidth 380
        $img = New-Object System.Windows.Controls.Image
        $img.Source = $bmp
        $img.Stretch = "Uniform"
        $imgHost.Child = $img
        [void]$sp.Children.Add($imgHost)

        $cap = New-Object System.Windows.Controls.TextBlock
        $cap.Text = $item.FileName
        $cap.Foreground = $script:Brushes.TextMain
        $cap.FontSize = 11
        $cap.FontWeight = "SemiBold"
        $cap.TextTrimming = "CharacterEllipsis"
        $cap.Margin = "0,5,0,1"
        [void]$sp.Children.Add($cap)

        $subCap = New-Object System.Windows.Controls.TextBlock
        $subTxt = if ($item.Positive) { $item.Positive } else { $item.DisplayDate }
        if ($subTxt.Length -gt 80) { $subTxt = $subTxt.Substring(0, 80) + "..." }
        $subCap.Text = $subTxt
        $subCap.Foreground = $script:Brushes.TextMuted
        $subCap.FontSize = 10.5
        $subCap.TextTrimming = "CharacterEllipsis"
        [void]$sp.Children.Add($subCap)

        $tt = "$($item.FileName) ($($item.DisplayDate))"
        if ($item.Seed) { $tt += "`r`nSeed: $($item.Seed)" }
        if ($item.Model) { $tt += "`r`nModel: $($item.Model)" }
        if ($item.Positive) {
            $pClip = if ($item.Positive.Length -gt 280) { $item.Positive.Substring(0, 280) + "..." } else { $item.Positive }
            $tt += "`r`n`r`n$pClip"
        }
        $card.ToolTip = $tt

        $card.Add_MouseLeftButtonUp({
            param($s, $e)
            Show-ImgInspectorDialog $s.Tag
        })

        $card.Child = $sp
        [void]$script:ImgGalleryWrap.Children.Add($card)
        [void]$script:ImgGalleryTiles.Add([PSCustomObject]@{ Card = $card; ImageHost = $imgHost })
    }

    if ($script:ImgRenderQueueIdx -ge $script:ImgRenderEndIdx) {
        $script:ImgRenderTimer.Stop()
    }
})

$script:ImgSearchDebounce = New-Object System.Windows.Threading.DispatcherTimer
$script:ImgSearchDebounce.Interval = [TimeSpan]::FromMilliseconds(220)
$script:ImgSearchDebounce.Add_Tick({
    $script:ImgSearchDebounce.Stop()
    $script:ImgGalleryPage = 0
    Apply-ImgGalleryFilter
})

# ==============================================================================
# 8. BUILD & INJECT THE "IMAGE OUTPUT" TAB (GENERATE + GALLERY/OUTPUTS)
# ==============================================================================
$parentTabControl = $script:MainWindow.FindName("ParentTabControl")
if ($null -eq $parentTabControl) { return }

$imgParentTab = New-Object System.Windows.Controls.TabItem
$imgParentTab.Header = "IMAGE OUTPUT"

$script:ImgSubTabs = New-Object System.Windows.Controls.TabControl
$script:ImgSubTabs.Margin = "0,6,0,0"

# ------------------------------------------------------------------------------
# SUB-TAB 1: GENERATE
# ------------------------------------------------------------------------------
$genTab = New-Object System.Windows.Controls.TabItem
$genTab.Header = "Generate"

$genScroll = New-Object System.Windows.Controls.ScrollViewer
$genScroll.VerticalScrollBarVisibility = "Auto"
$genScroll.Padding = "12"
$genStack = New-Object System.Windows.Controls.StackPanel

# --- EXPANDER 1: PATHS & FILES ---
$script:ImgPathsExpander = New-Object System.Windows.Controls.Expander
$script:ImgPathsExpander.Header = "Paths & Files (ComfyUI, Modular Workflow, Optional Model/LoRA Overrides)"
$script:ImgPathsExpander.Foreground = $script:Brushes.TextMain
$script:ImgPathsExpander.FontWeight = "SemiBold"
$script:ImgPathsExpander.Background = $script:Brushes.BgCard
$script:ImgPathsExpander.BorderBrush = $script:Brushes.BorderSub
$script:ImgPathsExpander.BorderThickness = "1"
$script:ImgPathsExpander.Padding = "10"
$script:ImgPathsExpander.Margin = "0,0,0,10"

$pathsStack = New-Object System.Windows.Controls.StackPanel
$pathsStack.Margin = "0,8,0,0"

$script:ImgPathBoxes  = @{}
$script:ImgPathBadges = @{}

$AddPathRow = {
    param([string]$Key, [string]$Label, [string]$Placeholder, [string]$Mode, [string]$Filter = "", [bool]$Optional = $false)
    $g = New-Object System.Windows.Controls.Grid
    $g.Margin = "0,0,0,6"
    $gc0 = New-Object System.Windows.Controls.ColumnDefinition; $gc0.Width = New-Object System.Windows.GridLength(155)
    $gc1 = New-Object System.Windows.Controls.ColumnDefinition; $gc1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $gc2 = New-Object System.Windows.Controls.ColumnDefinition; $gc2.Width = "Auto"
    $gc3 = New-Object System.Windows.Controls.ColumnDefinition; $gc3.Width = New-Object System.Windows.GridLength(96)
    [void]$g.ColumnDefinitions.Add($gc0)
    [void]$g.ColumnDefinitions.Add($gc1)
    [void]$g.ColumnDefinitions.Add($gc2)
    [void]$g.ColumnDefinitions.Add($gc3)

    $lbl = New-Object System.Windows.Controls.TextBlock
    $lbl.Text = $Label
    $lbl.Foreground = $script:Brushes.TextMuted
    $lbl.FontWeight = "Normal"
    $lbl.FontSize = 12
    $lbl.VerticalAlignment = "Center"
    [System.Windows.Controls.Grid]::SetColumn($lbl, 0)
    [void]$g.Children.Add($lbl)

    $wm = New-WatermarkTextBox -Placeholder $Placeholder -Height 26
    $wm.TextBox.FontSize = 12
    $wm.TextBox.FontWeight = "Normal"
    $wm.TextBox.Add_LostFocus({ Validate-ImgPaths })
    $wm.TextBox.Add_KeyDown({
        param($s, $e)
        if ($e.Key -eq [System.Windows.Input.Key]::Enter) { Validate-ImgPaths; $e.Handled = $true }
    })
    $script:ImgPathBoxes[$Key] = $wm.TextBox
    [System.Windows.Controls.Grid]::SetColumn($wm.Container, 1)
    [void]$g.Children.Add($wm.Container)

    $btnPanel = New-Object System.Windows.Controls.StackPanel
    $btnPanel.Orientation = "Horizontal"
    $btnPanel.Margin = "6,0,6,0"

    $btnBrowse = New-SmallButton -Text "Browse..." -BgHex "#2A3648" -Height 26 -Padding "8,1"
    $btnBrowse.Tag = @{ Key = $Key; Mode = $Mode; Filter = $Filter }
    $btnBrowse.Add_Click({
        param($s, $e)
        $info = $s.Tag
        $k = $info.Key
        $cur = $script:ImgPathBoxes[$k].Text.Trim()
        if ($info.Mode -eq "Folder") {
            $hwnd = if ($script:MainWindow) { (New-Object System.Windows.Interop.WindowInteropHelper($script:MainWindow)).Handle } else { [IntPtr]::Zero }
            $dlgTitle = if ($k -eq "ComfyDir") { "Select ComfyUI Folder" } else { "Select Output Folder" }
            $picked = [PromptDesignerImageGen.ModernFolderDialog]::Show($dlgTitle, $cur, $hwnd)
            if (-not [string]::IsNullOrWhiteSpace($picked)) {
                $script:ImgPathBoxes[$k].Text = $picked
                # Smart auto-fill Python when ComfyUI Folder is chosen
                if ($k -eq "ComfyDir" -and [string]::IsNullOrWhiteSpace($script:ImgPathBoxes.PythonExe.Text)) {
                    $parentDir = Split-Path $picked -Parent
                    $cands = @(
                        (Join-Path $parentDir "python_embeded\python.exe"),
                        (Join-Path $picked "python_embeded\python.exe"),
                        (Join-Path $picked ".venv\Scripts\python.exe"),
                        (Join-Path $picked "venv\Scripts\python.exe")
                    )
                    foreach ($c in $cands) {
                        if (Test-Path $c) { $script:ImgPathBoxes.PythonExe.Text = $c; break }
                    }
                }
                Validate-ImgPaths
                if ($k -eq "OutputDir") { $script:ImgGalleryDirty = $true }
            }
        } else {
            $ofd = New-Object Microsoft.Win32.OpenFileDialog
            $ofd.Filter = $info.Filter
            if ($cur -and (Test-Path (Split-Path $cur -Parent))) {
                $ofd.InitialDirectory = Split-Path $cur -Parent
            } elseif ($script:ImgConfig.ComfyDir -and (Test-Path $script:ImgConfig.ComfyDir)) {
                $subMap = @{
                    ModelFile = "models\diffusion_models"
                    ClipFile  = "models\text_encoders"
                    VaeFile   = "models\vae"
                    LoraFile  = "models\loras"
                }
                if ($subMap.ContainsKey($k)) {
                    $candDir = Join-Path $script:ImgConfig.ComfyDir $subMap[$k]
                    if (Test-Path $candDir) { $ofd.InitialDirectory = $candDir }
                }
            }
            if ($ofd.ShowDialog() -eq $true) {
                $script:ImgPathBoxes[$k].Text = $ofd.FileName
                Validate-ImgPaths
            }
        }
    })
    [void]$btnPanel.Children.Add($btnBrowse)

    if ($Optional) {
        $btnClr = New-SmallButton -Text "X" -BgHex "#332228" -Height 26 -Padding "7,1"
        $btnClr.Margin = "4,0,0,0"
        $btnClr.ToolTip = "Clear override (use workflow default)"
        $btnClr.Tag = $Key
        $btnClr.Add_Click({
            param($s, $e)
            $script:ImgPathBoxes[$s.Tag].Text = ""
            Validate-ImgPaths
        })
        [void]$btnPanel.Children.Add($btnClr)
    }

    [System.Windows.Controls.Grid]::SetColumn($btnPanel, 2)
    [void]$g.Children.Add($btnPanel)

    $badge = New-Object System.Windows.Controls.TextBlock
    $badge.FontSize = 11
    $badge.FontWeight = "SemiBold"
    $badge.VerticalAlignment = "Center"
    $badge.TextAlignment = "Right"
    $script:ImgPathBadges[$Key] = $badge
    [System.Windows.Controls.Grid]::SetColumn($badge, 3)
    [void]$g.Children.Add($badge)

    [void]$pathsStack.Children.Add($g)
}

& $AddPathRow "ComfyDir"     "ComfyUI Folder *:"    "Folder containing main.py (e.g., C:\ComfyUI)"                  "Folder" "" $false
& $AddPathRow "PythonExe"    "Python Executable *:" "python_embeded\python.exe or venv\Scripts\python.exe"                     "File"   "Python (python.exe)|python.exe|Executables (*.exe)|*.exe" $false
& $AddPathRow "WorkflowJson" "API Workflow JSON *:" "Exported via ComfyUI Graph -> Export (API) (*.json)"                      "File"   "JSON Workflow (*.json)|*.json|All Files (*.*)|*.*" $false
& $AddPathRow "ModelFile"    "Base Model / UNET:"   "Optional override (.safetensors / .ckpt) - leave blank for workflow"      "File"   "Models (*.safetensors;*.ckpt;*.gguf)|*.safetensors;*.ckpt;*.gguf|All Files (*.*)|*.*" $true
& $AddPathRow "ClipFile"     "CLIP / Text Encoder:" "Optional override (.safetensors) - leave blank for workflow"              "File"   "CLIP (*.safetensors;*.bin;*.pt)|*.safetensors;*.bin;*.pt|All Files (*.*)|*.*" $true
& $AddPathRow "VaeFile"      "VAE File:"            "Optional override (.safetensors) - leave blank for workflow"              "File"   "VAE (*.safetensors;*.pt;*.ckpt)|*.safetensors;*.pt;*.ckpt|All Files (*.*)|*.*" $true
& $AddPathRow "LoraFile"     "LoRA File:"           "Optional override (.safetensors) - leave blank for workflow"              "File"   "LoRA (*.safetensors;*.pt)|*.safetensors;*.pt|All Files (*.*)|*.*" $true
& $AddPathRow "OutputDir"    "Output Folder *:"     "Folder where generated PNGs and metadata sidecars are saved"              "Folder" "" $false

# Extra args & Port row
$miscRow = New-Object System.Windows.Controls.StackPanel
$miscRow.Orientation = "Horizontal"
$miscRow.Margin = "0,4,0,6"

$lblPort = New-Object System.Windows.Controls.TextBlock
$lblPort.Text = "ComfyUI Port:"
$lblPort.Foreground = $script:Brushes.TextMuted
$lblPort.FontWeight = "Normal"
$lblPort.FontSize = 12
$lblPort.VerticalAlignment = "Center"
$lblPort.Margin = "0,0,8,0"

$script:ImgPortBox = New-Object System.Windows.Controls.TextBox
$script:ImgPortBox.Width = 68
$script:ImgPortBox.Height = 26
$script:ImgPortBox.Background = $script:Brushes.BgInput
$script:ImgPortBox.Foreground = $script:Brushes.TextMain
$script:ImgPortBox.CaretBrush = $script:Brushes.TextMain
$script:ImgPortBox.BorderBrush = $script:Brushes.BorderSub
$script:ImgPortBox.VerticalContentAlignment = "Center"
$script:ImgPortBox.TextAlignment = "Center"
$script:ImgPortBox.FontWeight = "Normal"
$script:ImgPortBox.Margin = "0,0,16,0"
$script:ImgPortBox.Add_LostFocus({ Validate-ImgPaths })

$lblExtra = New-Object System.Windows.Controls.TextBlock
$lblExtra.Text = "Extra Launch Args:"
$lblExtra.Foreground = $script:Brushes.TextMuted
$lblExtra.FontWeight = "Normal"
$lblExtra.FontSize = 12
$lblExtra.VerticalAlignment = "Center"
$lblExtra.Margin = "0,0,8,0"

$extraWm = New-WatermarkTextBox -Placeholder "Optional (e.g., --fast --lowvram --normalvram)" -Height 26
$extraWm.Container.Width = 340
$script:ImgExtraArgsBox = $extraWm.TextBox
$script:ImgExtraArgsBox.FontWeight = "Normal"
$script:ImgExtraArgsBox.Add_LostFocus({ Validate-ImgPaths })

foreach ($el in @($lblPort, $script:ImgPortBox, $lblExtra, $extraWm.Container)) { [void]$miscRow.Children.Add($el) }
[void]$pathsStack.Children.Add($miscRow)

# Workflow auto-detection summary line
$script:ImgWorkflowSummaryLbl = New-Object System.Windows.Controls.TextBlock
$script:ImgWorkflowSummaryLbl.FontSize = 11.5
$script:ImgWorkflowSummaryLbl.FontWeight = "Normal"
$script:ImgWorkflowSummaryLbl.TextWrapping = "Wrap"
$script:ImgWorkflowSummaryLbl.Margin = "0,2,0,0"
[void]$pathsStack.Children.Add($script:ImgWorkflowSummaryLbl)

$script:ImgPathsExpander.Content = $pathsStack
[void]$genStack.Children.Add($script:ImgPathsExpander)

# --- CARD 2: COMFYUI BACKEND CONTROL ---
$bkCard = New-Object System.Windows.Controls.Border
$bkCard.Background = $script:Brushes.BgCard
$bkCard.BorderBrush = $script:Brushes.BorderSub
$bkCard.BorderThickness = "1"
$bkCard.CornerRadius = "6"
$bkCard.Padding = "12"
$bkCard.Margin = "0,0,0,10"

$bkStack = New-Object System.Windows.Controls.StackPanel

$bkHdr = New-Object System.Windows.Controls.DockPanel
$bkHdr.Margin = "0,0,0,8"
$bkTitle = New-Object System.Windows.Controls.TextBlock
$bkTitle.Text = "ComfyUI Backend"
$bkTitle.FontWeight = "SemiBold"
$bkTitle.FontSize = 13
$bkTitle.Foreground = $script:Brushes.TextMain
[System.Windows.Controls.DockPanel]::SetDock($bkTitle, "Left")
[void]$bkHdr.Children.Add($bkTitle)

$script:ImgGpuLabel = New-Object System.Windows.Controls.TextBlock
$script:ImgGpuLabel.FontSize = 11.5
$script:ImgGpuLabel.VerticalAlignment = "Center"
[System.Windows.Controls.DockPanel]::SetDock($script:ImgGpuLabel, "Right")
[void]$bkHdr.Children.Add($script:ImgGpuLabel)
[void]$bkStack.Children.Add($bkHdr)

$bkRow = New-Object System.Windows.Controls.DockPanel
$bkBtns = New-Object System.Windows.Controls.StackPanel
$bkBtns.Orientation = "Horizontal"

$script:ImgActivateBtn   = New-SmallButton -Text "Activate ComfyUI" -BgHex "#7C5CFF" -Height 30 -Padding "14,2"
$script:ImgActivateBtn.FontWeight = "SemiBold"
$script:ImgActivateBtn.Margin = "0,0,8,0"

$script:ImgFreeVramBtn   = New-SmallButton -Text "Free VRAM" -BgHex "#2A3648" -Height 30 -Padding "12,2"
$script:ImgFreeVramBtn.Margin = "0,0,8,0"

$script:ImgDeactivateBtn = New-SmallButton -Text "Deactivate" -BgHex "#B83B3B" -Height 30 -Padding "14,2"
$script:ImgDeactivateBtn.FontWeight = "SemiBold"
$script:ImgDeactivateBtn.Margin = "0,0,14,0"

$script:ImgAutoFreeCheck = New-Object System.Windows.Controls.CheckBox
$script:ImgAutoFreeCheck.Content = "Auto-free VRAM (swap w/ Magic Prompt)"
$script:ImgAutoFreeCheck.IsChecked = [bool]$script:ImgConfig.AutoFreeVram
$script:ImgAutoFreeCheck.VerticalAlignment = "Center"
$script:ImgAutoFreeCheck.Add_Click({
    $script:ImgConfig.AutoFreeVram = [bool]$script:ImgAutoFreeCheck.IsChecked
    Save-ImgConfig
})

foreach ($el in @($script:ImgActivateBtn, $script:ImgFreeVramBtn, $script:ImgDeactivateBtn, $script:ImgAutoFreeCheck)) {
    [void]$bkBtns.Children.Add($el)
}
[System.Windows.Controls.DockPanel]::SetDock($bkBtns, "Left")
[void]$bkRow.Children.Add($bkBtns)

$script:ImgStatusLabel = New-Object System.Windows.Controls.TextBlock
$script:ImgStatusLabel.FontWeight = "SemiBold"
$script:ImgStatusLabel.FontSize = 12
$script:ImgStatusLabel.VerticalAlignment = "Center"
$script:ImgStatusLabel.HorizontalAlignment = "Right"
$script:ImgStatusLabel.Margin = "12,0,0,0"
$script:ImgStatusLabel.TextTrimming = "CharacterEllipsis"
[void]$bkRow.Children.Add($script:ImgStatusLabel)
[void]$bkStack.Children.Add($bkRow)

$bkCard.Child = $bkStack
[void]$genStack.Children.Add($bkCard)

# --- CARD 3: GENERATION PARAMETERS & RUN BAR ---
$parCard = New-Object System.Windows.Controls.Border
$parCard.Background = $script:Brushes.BgCard
$parCard.BorderBrush = $script:Brushes.BorderSub
$parCard.BorderThickness = "1"
$parCard.CornerRadius = "6"
$parCard.Padding = "12"
$parCard.Margin = "0,0,0,10"

$parStack = New-Object System.Windows.Controls.StackPanel

$parHdr = New-Object System.Windows.Controls.TextBlock
$parHdr.Text = "Generation Overrides (leave blank or '(Use Workflow)' to keep JSON defaults)"
$parHdr.FontWeight = "SemiBold"
$parHdr.FontSize = 13
$parHdr.Foreground = $script:Brushes.TextMain
$parHdr.Margin = "0,0,0,8"
[void]$parStack.Children.Add($parHdr)

# Row 1: Resolution + W/H + Batch
$row1 = New-Object System.Windows.Controls.WrapPanel
$row1.Margin = "0,0,0,8"

$AddInlineLbl = {
    param([string]$Txt, $Parent)
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = $Txt
    $t.Foreground = $script:Brushes.TextMuted
    $t.FontSize = 12
    $t.VerticalAlignment = "Center"
    $t.Margin = "0,0,6,4"
    [void]$Parent.Children.Add($t)
}

& $AddInlineLbl "Resolution:" $row1
$script:ImgResCombo = New-Object System.Windows.Controls.ComboBox
$script:ImgResCombo.Width = 175
$script:ImgResCombo.Height = 26
$script:ImgResCombo.Margin = "0,0,10,4"
foreach ($k in $script:ImgResPresets.Keys) { [void]$script:ImgResCombo.Items.Add($k) }
$script:ImgResCombo.SelectedIndex = 0
[void]$row1.Children.Add($script:ImgResCombo)

& $AddInlineLbl "W:" $row1
$wWm = New-WatermarkTextBox -Placeholder "Workflow" -Height 26
$wWm.Container.Width = 74
$wWm.Container.Margin = "0,0,8,4"
$script:ImgWidthBox = $wWm.TextBox
$script:ImgWidthBox.IsEnabled = $false
[void]$row1.Children.Add($wWm.Container)

& $AddInlineLbl "H:" $row1
$hWm = New-WatermarkTextBox -Placeholder "Workflow" -Height 26
$hWm.Container.Width = 74
$hWm.Container.Margin = "0,0,14,4"
$script:ImgHeightBox = $hWm.TextBox
$script:ImgHeightBox.IsEnabled = $false
[void]$row1.Children.Add($hWm.Container)

& $AddInlineLbl "Batch:" $row1
$script:ImgBatchCombo = New-Object System.Windows.Controls.ComboBox
$script:ImgBatchCombo.Width = 56
$script:ImgBatchCombo.Height = 26
$script:ImgBatchCombo.Margin = "0,0,0,4"
foreach ($b in @("1", "2", "3", "4")) { [void]$script:ImgBatchCombo.Items.Add($b) }
$script:ImgBatchCombo.SelectedIndex = 0
[void]$row1.Children.Add($script:ImgBatchCombo)
[void]$parStack.Children.Add($row1)

$script:ImgResCombo.Add_SelectionChanged({
    $k = [string]$script:ImgResCombo.SelectedItem
    if ([string]::IsNullOrEmpty($k)) { return }
    $val = $script:ImgResPresets[$k]
    if ($null -eq $val) {
        $script:ImgWidthBox.Text = ""
        $script:ImgHeightBox.Text = ""
        $script:ImgWidthBox.IsEnabled = $false
        $script:ImgHeightBox.IsEnabled = $false
    } elseif ($val[0] -eq -1) {
        $script:ImgWidthBox.IsEnabled = $true
        $script:ImgHeightBox.IsEnabled = $true
        if ([string]::IsNullOrWhiteSpace($script:ImgWidthBox.Text))  { $script:ImgWidthBox.Text = "1024" }
        if ([string]::IsNullOrWhiteSpace($script:ImgHeightBox.Text)) { $script:ImgHeightBox.Text = "1024" }
    } else {
        $script:ImgWidthBox.IsEnabled = $true
        $script:ImgHeightBox.IsEnabled = $true
        $script:ImgWidthBox.Text = $val[0].ToString()
        $script:ImgHeightBox.Text = $val[1].ToString()
    }
})

# Row 2: Steps, CFG, Sampler, Scheduler
$row2 = New-Object System.Windows.Controls.WrapPanel
$row2.Margin = "0,0,0,8"

& $AddInlineLbl "Steps:" $row2
$script:ImgStepsWm = New-WatermarkTextBox -Placeholder "Workflow" -Height 26
$script:ImgStepsWm.Container.Width = 96
$script:ImgStepsWm.Container.Margin = "0,0,12,4"
$script:ImgStepsBox = $script:ImgStepsWm.TextBox
[void]$row2.Children.Add($script:ImgStepsWm.Container)

& $AddInlineLbl "CFG:" $row2
$script:ImgCfgWm = New-WatermarkTextBox -Placeholder "Workflow" -Height 26
$script:ImgCfgWm.Container.Width = 96
$script:ImgCfgWm.Container.Margin = "0,0,12,4"
$script:ImgCfgBox = $script:ImgCfgWm.TextBox
[void]$row2.Children.Add($script:ImgCfgWm.Container)

& $AddInlineLbl "Sampler:" $row2
$script:ImgSamplerCombo = New-Object System.Windows.Controls.ComboBox
$script:ImgSamplerCombo.Width = 148
$script:ImgSamplerCombo.Height = 26
$script:ImgSamplerCombo.Margin = "0,0,12,4"
foreach ($s in $script:ImgSamplers) { [void]$script:ImgSamplerCombo.Items.Add($s) }
$script:ImgSamplerCombo.SelectedIndex = 0
[void]$row2.Children.Add($script:ImgSamplerCombo)

& $AddInlineLbl "Scheduler:" $row2
$script:ImgSchedulerCombo = New-Object System.Windows.Controls.ComboBox
$script:ImgSchedulerCombo.Width = 138
$script:ImgSchedulerCombo.Height = 26
$script:ImgSchedulerCombo.Margin = "0,0,0,4"
foreach ($sc in $script:ImgSchedulers) { [void]$script:ImgSchedulerCombo.Items.Add($sc) }
$script:ImgSchedulerCombo.SelectedIndex = 0
[void]$row2.Children.Add($script:ImgSchedulerCombo)
[void]$parStack.Children.Add($row2)

# Row 3: Seed + LoRA Strength + Dynamic Workflow Switch
$row3 = New-Object System.Windows.Controls.WrapPanel
$row3.Margin = "0,0,0,10"

& $AddInlineLbl "Seed:" $row3
$seedWm = New-WatermarkTextBox -Placeholder "Random" -Height 26
$seedWm.Container.Width = 155
$seedWm.Container.Margin = "0,0,8,4"
$script:ImgSeedBox = $seedWm.TextBox
[void]$row3.Children.Add($seedWm.Container)

$script:ImgRandomSeedCheck = New-Object System.Windows.Controls.CheckBox
$script:ImgRandomSeedCheck.Content = "Random"
$script:ImgRandomSeedCheck.IsChecked = $true
$script:ImgRandomSeedCheck.Margin = "0,0,8,4"
[void]$row3.Children.Add($script:ImgRandomSeedCheck)

$btnReuseSeed = New-SmallButton -Text "Reuse Last" -BgHex "#2A2A38" -Height 26 -Padding "8,1"
$btnReuseSeed.Margin = "0,0,16,4"
$btnReuseSeed.Add_Click({
    if (-not [string]::IsNullOrWhiteSpace($script:ImgLastSeedUsed)) {
        $script:ImgRandomSeedCheck.IsChecked = $false
        $script:ImgSeedBox.Text = $script:ImgLastSeedUsed
    }
})
[void]$row3.Children.Add($btnReuseSeed)

& $AddInlineLbl "LoRA Strength:" $row3
$script:ImgLoraStrWm = New-WatermarkTextBox -Placeholder "Workflow" -Height 26
$script:ImgLoraStrWm.Container.Width = 105
$script:ImgLoraStrWm.Container.Margin = "0,0,14,4"
$script:ImgLoraStrBox = $script:ImgLoraStrWm.TextBox
[void]$row3.Children.Add($script:ImgLoraStrWm.Container)

$script:ImgSwitchCheck = New-Object System.Windows.Controls.CheckBox
$script:ImgSwitchCheck.Content = "Workflow Switch"
$script:ImgSwitchCheck.Visibility = "Collapsed"
$script:ImgSwitchCheck.Margin = "0,0,0,4"
$script:ImgSwitchCheck.Add_Click({ Sync-ImgWorkflowDefaultsUI })
[void]$row3.Children.Add($script:ImgSwitchCheck)
[void]$parStack.Children.Add($row3)

# Row 4: Run Bar
$runRow = New-Object System.Windows.Controls.StackPanel
$runRow.Orientation = "Horizontal"

$script:ImgGenBtn = New-SmallButton -Text "Generate Image" -BgHex "#7C5CFF" -Height 34 -Padding "22,2"
$script:ImgGenBtn.FontSize = 13
$script:ImgGenBtn.FontWeight = "Bold"
$script:ImgGenBtn.Margin = "0,0,8,0"

$script:ImgCancelBtn = New-SmallButton -Text "Cancel" -BgHex "#B83B3B" -Height 34 -Padding "14,2"
$script:ImgCancelBtn.Margin = "0,0,12,0"
$script:ImgCancelBtn.Visibility = "Collapsed"

$script:ImgGenStatusText = New-Object System.Windows.Controls.TextBlock
$script:ImgGenStatusText.Foreground = $script:Brushes.TextMuted
$script:ImgGenStatusText.FontSize = 12
$script:ImgGenStatusText.VerticalAlignment = "Center"

foreach ($el in @($script:ImgGenBtn, $script:ImgCancelBtn, $script:ImgGenStatusText)) {
    [void]$runRow.Children.Add($el)
}
[void]$parStack.Children.Add($runRow)

$parCard.Child = $parStack
[void]$genStack.Children.Add($parCard)

# --- CARD 4: LIVE OUTPUT PREVIEW & SESSION STRIP ---
$prevCard = New-Object System.Windows.Controls.Border
$prevCard.Background = $script:Brushes.BgCard
$prevCard.BorderBrush = $script:Brushes.BorderSub
$prevCard.BorderThickness = "1"
$prevCard.CornerRadius = "6"
$prevCard.Padding = "12"
$prevCard.Margin = "0,0,0,10"

$prevStack = New-Object System.Windows.Controls.StackPanel

$prevHdrDock = New-Object System.Windows.Controls.DockPanel
$prevHdrDock.Margin = "0,0,0,8"
$prevTitle = New-Object System.Windows.Controls.TextBlock
$prevTitle.Text = "Output Preview"
$prevTitle.FontWeight = "SemiBold"
$prevTitle.FontSize = 13
$prevTitle.Foreground = $script:Brushes.TextMain
$prevTitle.VerticalAlignment = "Center"
[System.Windows.Controls.DockPanel]::SetDock($prevTitle, "Left")
[void]$prevHdrDock.Children.Add($prevTitle)

$prevBtns = New-Object System.Windows.Controls.StackPanel
$prevBtns.Orientation = "Horizontal"
$script:ImgInspectCurBtn = New-SmallButton -Text "Inspect"              -BgHex "#2A3648" -Height 24
$script:ImgCopyImgBtn    = New-SmallButton -Text "Copy Image"           -BgHex "#2A3648" -Height 24
$script:ImgSaveCopyBtn   = New-SmallButton -Text "Save Copy..."         -BgHex "#2A3648" -Height 24
$script:ImgSendMagicBtn  = New-SmallButton -Text "Send to Magic Prompt" -BgHex "#342E54" -Height 24
$script:ImgCopySeedBtn   = New-SmallButton -Text "Copy Seed"            -BgHex "#2A2A38" -Height 24
$btnOpenOutGen           = New-SmallButton -Text "Open Output Folder"   -BgHex "#2A2A38" -Height 24

foreach ($b in @($script:ImgInspectCurBtn, $script:ImgCopyImgBtn, $script:ImgSaveCopyBtn, $script:ImgSendMagicBtn, $script:ImgCopySeedBtn)) {
    $b.IsEnabled = $false
    $b.Margin = "0,0,6,0"
    [void]$prevBtns.Children.Add($b)
}
[void]$prevBtns.Children.Add($btnOpenOutGen)
[System.Windows.Controls.DockPanel]::SetDock($prevBtns, "Right")
[void]$prevHdrDock.Children.Add($prevBtns)
[void]$prevStack.Children.Add($prevHdrDock)

$prevFrame = New-Object System.Windows.Controls.Border
$prevFrame.Background = $script:Brushes.BgMain
$prevFrame.BorderBrush = $script:Brushes.BorderSub
$prevFrame.BorderThickness = "1"
$prevFrame.CornerRadius = "5"
$prevFrame.MinHeight = 360
$prevFrame.MaxHeight = 560
$prevFrame.Padding = "6"

$prevHostGrid = New-Object System.Windows.Controls.Grid
$script:ImgPreviewPlaceholder = New-Object System.Windows.Controls.TextBlock
$script:ImgPreviewPlaceholder.Text = "Generated images will appear here."
$script:ImgPreviewPlaceholder.Foreground = $script:Brushes.TextGhost
$script:ImgPreviewPlaceholder.FontStyle = "Italic"
$script:ImgPreviewPlaceholder.HorizontalAlignment = "Center"
$script:ImgPreviewPlaceholder.VerticalAlignment = "Center"

$script:ImgPreviewImage = New-Object System.Windows.Controls.Image
$script:ImgPreviewImage.Stretch = "Uniform"
$script:ImgPreviewImage.Visibility = "Collapsed"
$script:ImgPreviewImage.Cursor = "Hand"
$script:ImgPreviewImage.ToolTip = "Click to inspect full resolution and metadata"

[void]$prevHostGrid.Children.Add($script:ImgPreviewPlaceholder)
[void]$prevHostGrid.Children.Add($script:ImgPreviewImage)
$prevFrame.Child = $prevHostGrid
[void]$prevStack.Children.Add($prevFrame)

$script:ImgPreviewCaption = New-Object System.Windows.Controls.TextBlock
$script:ImgPreviewCaption.Foreground = $script:Brushes.TextMuted
$script:ImgPreviewCaption.FontSize = 11.5
$script:ImgPreviewCaption.Margin = "0,6,0,8"
[void]$prevStack.Children.Add($script:ImgPreviewCaption)

$stripScroll = New-Object System.Windows.Controls.ScrollViewer
$stripScroll.HorizontalScrollBarVisibility = "Auto"
$stripScroll.VerticalScrollBarVisibility = "Disabled"
$script:ImgSessionStrip = New-Object System.Windows.Controls.StackPanel
$script:ImgSessionStrip.Orientation = "Horizontal"
$stripScroll.Content = $script:ImgSessionStrip
[void]$prevStack.Children.Add($stripScroll)

$prevCard.Child = $prevStack
[void]$genStack.Children.Add($prevCard)

# --- EXPANDER 2: BACKEND LOG & PAYLOAD ---
$script:ImgLogExpander = New-Object System.Windows.Controls.Expander
$script:ImgLogExpander.Header = "ComfyUI Backend Log & Last Submitted API Payload"
$script:ImgLogExpander.Foreground = $script:Brushes.TextMuted
$script:ImgLogExpander.Background = $script:Brushes.BgCard
$script:ImgLogExpander.BorderBrush = $script:Brushes.BorderSub
$script:ImgLogExpander.BorderThickness = "1"
$script:ImgLogExpander.Padding = "8"
$script:ImgLogExpander.IsExpanded = $false

$logGrid = New-Object System.Windows.Controls.Grid
$lc0 = New-Object System.Windows.Controls.ColumnDefinition; $lc0.Width = "*"
$lc1 = New-Object System.Windows.Controls.ColumnDefinition; $lc1.Width = "8"
$lc2 = New-Object System.Windows.Controls.ColumnDefinition; $lc2.Width = "*"
[void]$logGrid.ColumnDefinitions.Add($lc0)
[void]$logGrid.ColumnDefinitions.Add($lc1)
[void]$logGrid.ColumnDefinitions.Add($lc2)

$script:ImgLogBox = New-Object System.Windows.Controls.TextBox
$script:ImgLogBox.IsReadOnly = $true
$script:ImgLogBox.Height = 160
$script:ImgLogBox.TextWrapping = "Wrap"
$script:ImgLogBox.VerticalScrollBarVisibility = "Auto"
$script:ImgLogBox.Background = $script:Brushes.BgMain
$script:ImgLogBox.Foreground = $script:Brushes.TextMuted
$script:ImgLogBox.BorderBrush = $script:Brushes.BorderSub
$script:ImgLogBox.FontFamily = "Consolas"
$script:ImgLogBox.FontSize = 11
[System.Windows.Controls.Grid]::SetColumn($script:ImgLogBox, 0)
[void]$logGrid.Children.Add($script:ImgLogBox)

$script:ImgPayloadBox = New-Object System.Windows.Controls.TextBox
$script:ImgPayloadBox.IsReadOnly = $true
$script:ImgPayloadBox.Height = 160
$script:ImgPayloadBox.TextWrapping = "Wrap"
$script:ImgPayloadBox.VerticalScrollBarVisibility = "Auto"
$script:ImgPayloadBox.Background = $script:Brushes.BgMain
$script:ImgPayloadBox.Foreground = $script:Brushes.TextMuted
$script:ImgPayloadBox.BorderBrush = $script:Brushes.BorderSub
$script:ImgPayloadBox.FontFamily = "Consolas"
$script:ImgPayloadBox.FontSize = 11
[System.Windows.Controls.Grid]::SetColumn($script:ImgPayloadBox, 2)
[void]$logGrid.Children.Add($script:ImgPayloadBox)

$script:ImgLogExpander.Content = $logGrid
[void]$genStack.Children.Add($script:ImgLogExpander)

$genScroll.Content = $genStack
$genTab.Content = $genScroll
[void]$script:ImgSubTabs.Items.Add($genTab)

# ------------------------------------------------------------------------------
# SUB-TAB 2: GALLERY / OUTPUTS
# ------------------------------------------------------------------------------
$galTab = New-Object System.Windows.Controls.TabItem
$galTab.Header = "Gallery / Outputs"

$galGrid = New-Object System.Windows.Controls.Grid
$galGrid.Margin = "10"
$gr0 = New-Object System.Windows.Controls.RowDefinition; $gr0.Height = "Auto"
$gr1 = New-Object System.Windows.Controls.RowDefinition; $gr1.Height = "*"
$gr2 = New-Object System.Windows.Controls.RowDefinition; $gr2.Height = "Auto"
[void]$galGrid.RowDefinitions.Add($gr0)
[void]$galGrid.RowDefinitions.Add($gr1)
[void]$galGrid.RowDefinitions.Add($gr2)

# Top toolbar card
$galBarCard = New-Object System.Windows.Controls.Border
$galBarCard.Background = $script:Brushes.BgCard
$galBarCard.BorderBrush = $script:Brushes.BorderSub
$galBarCard.BorderThickness = "1"
$galBarCard.CornerRadius = "6"
$galBarCard.Padding = "10"
$galBarCard.Margin = "0,0,0,8"

$galBarStack = New-Object System.Windows.Controls.StackPanel

# Search + Sort + Refresh row
$galRow1 = New-Object System.Windows.Controls.Grid
$galRow1.Margin = "0,0,0,8"
$grc0 = New-Object System.Windows.Controls.ColumnDefinition; $grc0.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
$grc1 = New-Object System.Windows.Controls.ColumnDefinition; $grc1.Width = "Auto"
[void]$galRow1.ColumnDefinitions.Add($grc0)
[void]$galRow1.ColumnDefinitions.Add($grc1)

$searchWm = New-WatermarkTextBox -Placeholder "Search by tag, character, model, LoRA, seed, or filename (use -term to exclude, quotes for phrases)..." -Height 28
$script:ImgSearchBox = $searchWm.TextBox
$script:ImgSearchBox.Add_TextChanged({
    $script:ImgSearchDebounce.Stop()
    $script:ImgSearchDebounce.Start()
})
[System.Windows.Controls.Grid]::SetColumn($searchWm.Container, 0)
[void]$galRow1.Children.Add($searchWm.Container)

$galRightTools = New-Object System.Windows.Controls.StackPanel
$galRightTools.Orientation = "Horizontal"
$galRightTools.Margin = "8,0,0,0"

$btnClearSearch = New-SmallButton -Text "Clear" -BgHex "#2A2A38" -Height 28 -Padding "8,1"
$btnClearSearch.Margin = "0,0,8,0"
$btnClearSearch.Add_Click({ $script:ImgSearchBox.Text = "" })

$script:ImgSortCombo = New-Object System.Windows.Controls.ComboBox
$script:ImgSortCombo.Width = 128
$script:ImgSortCombo.Height = 28
$script:ImgSortCombo.Margin = "0,0,8,0"
foreach ($sm in @("Newest First", "Oldest First", "Filename A-Z")) { [void]$script:ImgSortCombo.Items.Add($sm) }
$script:ImgSortCombo.SelectedIndex = 0
$script:ImgSortCombo.Add_SelectionChanged({
    if ($script:ImgGalleryAllItems.Count -gt 0) {
        $script:ImgGalleryPage = 0
        Apply-ImgGalleryFilter
    }
})

$btnGalRefresh = New-SmallButton -Text "Refresh"     -BgHex "#2A3648" -Height 28 -Padding "10,1"
$btnGalOpen    = New-SmallButton -Text "Open Folder" -BgHex "#2A2A38" -Height 28 -Padding "10,1"
$btnGalRefresh.Margin = "0,0,6,0"
$btnGalRefresh.Add_Click({ Scan-ImgGalleryFolder })
$btnGalOpen.Add_Click({
    $d = $script:ImgConfig.OutputDir
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    Start-Process "explorer.exe" -ArgumentList "`"$d`""
})

foreach ($el in @($btnClearSearch, $script:ImgSortCombo, $btnGalRefresh, $btnGalOpen)) {
    [void]$galRightTools.Children.Add($el)
}
[System.Windows.Controls.Grid]::SetColumn($galRightTools, 1)
[void]$galRow1.Children.Add($galRightTools)
[void]$galBarStack.Children.Add($galRow1)

# Preview Size Slider + S/M/L + Count row
$galRow2 = New-Object System.Windows.Controls.DockPanel
$sizePanel = New-Object System.Windows.Controls.StackPanel
$sizePanel.Orientation = "Horizontal"

$lblSz = New-Object System.Windows.Controls.TextBlock
$lblSz.Text = "Preview Size:"
$lblSz.Foreground = $script:Brushes.TextMuted
$lblSz.FontSize = 12
$lblSz.VerticalAlignment = "Center"
$lblSz.Margin = "0,0,8,0"

$script:ImgSizeSlider = New-Object System.Windows.Controls.Slider
$script:ImgSizeSlider.Width = 180
$script:ImgSizeSlider.Minimum = 110
$script:ImgSizeSlider.Maximum = 420
$script:ImgSizeSlider.Value = [double]$script:ImgConfig.GallerySize
$script:ImgSizeSlider.TickFrequency = 10
$script:ImgSizeSlider.IsSnapToTickEnabled = $true
$script:ImgSizeSlider.VerticalAlignment = "Center"
$script:ImgSizeSlider.Margin = "0,0,8,0"

$btnSzS = New-SmallButton -Text "S" -Height 24 -Padding "8,1"
$btnSzM = New-SmallButton -Text "M" -Height 24 -Padding "8,1"
$btnSzL = New-SmallButton -Text "L" -Height 24 -Padding "8,1"
$btnSzS.Margin = "0,0,4,0"
$btnSzM.Margin = "0,0,4,0"
$btnSzS.Add_Click({ $script:ImgSizeSlider.Value = 135 })
$btnSzM.Add_Click({ $script:ImgSizeSlider.Value = 210 })
$btnSzL.Add_Click({ $script:ImgSizeSlider.Value = 320 })

$script:ImgSizeSlider.Add_ValueChanged({
    $v = [int]$script:ImgSizeSlider.Value
    Update-ImgGalleryTileSizes $v
    $script:ImgConfig.GallerySize = $v
    Save-ImgConfig
})

foreach ($el in @($lblSz, $script:ImgSizeSlider, $btnSzS, $btnSzM, $btnSzL)) { [void]$sizePanel.Children.Add($el) }
[System.Windows.Controls.DockPanel]::SetDock($sizePanel, "Left")
[void]$galRow2.Children.Add($sizePanel)

$script:ImgGalleryCountLbl = New-Object System.Windows.Controls.TextBlock
$script:ImgGalleryCountLbl.Text = "Switch to Gallery or click Refresh to scan outputs"
$script:ImgGalleryCountLbl.Foreground = $script:Brushes.TextMuted
$script:ImgGalleryCountLbl.FontSize = 11.5
$script:ImgGalleryCountLbl.VerticalAlignment = "Center"
$script:ImgGalleryCountLbl.HorizontalAlignment = "Right"
[void]$galRow2.Children.Add($script:ImgGalleryCountLbl)
[void]$galBarStack.Children.Add($galRow2)

$galBarCard.Child = $galBarStack
[System.Windows.Controls.Grid]::SetRow($galBarCard, 0)
[void]$galGrid.Children.Add($galBarCard)

# Scrollable WrapPanel Grid
$galScroll = New-Object System.Windows.Controls.ScrollViewer
$galScroll.VerticalScrollBarVisibility = "Auto"
$script:ImgGalleryWrap = New-Object System.Windows.Controls.WrapPanel
$script:ImgGalleryWrap.Orientation = "Horizontal"
$galScroll.Content = $script:ImgGalleryWrap
[System.Windows.Controls.Grid]::SetRow($galScroll, 1)
[void]$galGrid.Children.Add($galScroll)

# Bottom Pagination Bar
$pageBar = New-Object System.Windows.Controls.StackPanel
$pageBar.Orientation = "Horizontal"
$pageBar.HorizontalAlignment = "Center"
$pageBar.Margin = "0,8,0,0"

$script:ImgPrevPageBtn = New-SmallButton -Text "< Prev" -Height 26 -Padding "12,1"
$script:ImgPageLabel   = New-Object System.Windows.Controls.TextBlock
$script:ImgPageLabel.Text = "Page 1 / 1"
$script:ImgPageLabel.Foreground = $script:Brushes.TextMuted
$script:ImgPageLabel.VerticalAlignment = "Center"
$script:ImgPageLabel.Margin = "12,0"
$script:ImgNextPageBtn = New-SmallButton -Text "Next >" -Height 26 -Padding "12,1"

$script:ImgPrevPageBtn.Add_Click({
    if ($script:ImgGalleryPage -gt 0) { $script:ImgGalleryPage--; Render-ImgGalleryPage }
})
$script:ImgNextPageBtn.Add_Click({
    $script:ImgGalleryPage++; Render-ImgGalleryPage
})

foreach ($el in @($script:ImgPrevPageBtn, $script:ImgPageLabel, $script:ImgNextPageBtn)) { [void]$pageBar.Children.Add($el) }
[System.Windows.Controls.Grid]::SetRow($pageBar, 2)
[void]$galGrid.Children.Add($pageBar)

$galTab.Content = $galGrid
[void]$script:ImgSubTabs.Items.Add($galTab)

$imgParentTab.Content = $script:ImgSubTabs
[void]$parentTabControl.Items.Add($imgParentTab)

# ==============================================================================
# 9. WIRE EVENTS, INITIAL LOAD & CLEAN SHUTDOWN
# ==============================================================================
$script:ImgActivateBtn.Add_Click({ Start-ImgGenBackend })
$script:ImgDeactivateBtn.Add_Click({ Stop-ImgGenBackend })
$script:ImgFreeVramBtn.Add_Click({ Invoke-ImgFreeVramSync })
$script:ImgGenBtn.Add_Click({ Invoke-ImgGenGenerate })
$script:ImgCancelBtn.Add_Click({ Invoke-ImgCancelGeneration })

$OpenCurrentPreviewInspector = {
    if ([string]::IsNullOrWhiteSpace($script:ImgLastPreviewPath) -or -not (Test-Path $script:ImgLastPreviewPath)) { return }
    # Build an item record for the inspector
    $f = Get-Item $script:ImgLastPreviewPath
    $sc = [System.IO.Path]::ChangeExtension($f.FullName, ".json")
    $pos = ""; $neg = ""; $seed = $script:ImgLastSeedUsed; $model = ""; $lora = ""; $steps = ""; $cfg = ""; $sampler = ""
    $hasSnap = $false
    if (Test-Path $sc) {
        try {
            $m = [System.IO.File]::ReadAllText($sc, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            $pos = [string]$m.PositivePrompt; $neg = [string]$m.NegativePrompt
            if ($m.Seed) { $seed = [string]$m.Seed }
            $model = [string]$m.Model; $lora = [string]$m.Lora
            $steps = [string]$m.Steps; if ($null -ne $m.Cfg) { $cfg = [string]$m.Cfg }
            $sampler = [string]$m.Sampler
            $hasSnap = ($null -ne $m.WorkspaceSnapshot)
        } catch { }
    }
    $it = [PSCustomObject]@{
        FilePath = $f.FullName; FileName = $f.Name; SidecarPath = $sc; HasSidecar = (Test-Path $sc)
        HasSnapshot = $hasSnap; DisplayDate = $f.LastWriteTime.ToString("yyyy-MM-dd HH:mm")
        Positive = $pos; Negative = $neg; Seed = $seed; Model = $model; Lora = $lora
        Steps = $steps; Cfg = $cfg; Sampler = $sampler; Resolution = ""
    }
    Show-ImgInspectorDialog $it
}

$script:ImgInspectCurBtn.Add_Click($OpenCurrentPreviewInspector)
$script:ImgPreviewImage.Add_MouseLeftButtonUp($OpenCurrentPreviewInspector)

$script:ImgSaveCopyBtn.Add_Click({
    if ([string]::IsNullOrWhiteSpace($script:ImgLastPreviewPath) -or -not (Test-Path $script:ImgLastPreviewPath)) { return }
    $sfd = New-Object Microsoft.Win32.SaveFileDialog
    $sfd.Filter = "PNG Image (*.png)|*.png|All Files (*.*)|*.*"
    $sfd.FileName = [System.IO.Path]::GetFileName($script:ImgLastPreviewPath)
    if ($sfd.ShowDialog() -eq $true) {
        Copy-Item -Path $script:ImgLastPreviewPath -Destination $sfd.FileName -Force
    }
})

$script:ImgSendMagicBtn.Add_Click({ Send-ImagePathToMagicPrompt $script:ImgLastPreviewPath })

function Copy-ImageFileToClipboard {
    param([string]$FilePath)
    if ([string]::IsNullOrWhiteSpace($FilePath) -or -not (Test-Path $FilePath)) { return }
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.UriSource = New-Object System.Uri($FilePath, [System.UriKind]::Absolute)
        $bmp.EndInit()
        $bmp.Freeze()
        [System.Windows.Clipboard]::SetImage($bmp)
    } catch {
        [System.Windows.MessageBox]::Show("Could not copy image to clipboard:`r`n$($_.Exception.Message)", "Copy Image", "OK", "Error") | Out-Null
    }
}

$script:ImgCopyImgBtn.Add_Click({
    Copy-ImageFileToClipboard -FilePath $script:ImgLastPreviewPath
})
$script:ImgCopySeedBtn.Add_Click({
    if (-not [string]::IsNullOrWhiteSpace($script:ImgLastSeedUsed)) {
        [System.Windows.Clipboard]::SetText($script:ImgLastSeedUsed)
    }
})

$btnOpenOutGen.Add_Click({
    $d = $script:ImgConfig.OutputDir
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    Start-Process "explorer.exe" -ArgumentList "`"$d`""
})

# Auto-refresh Gallery when switching to the Gallery / Outputs sub-tab
$script:ImgSubTabs.Add_SelectionChanged({
    if ($script:ImgSubTabs.SelectedItem -eq $galTab -and $script:ImgGalleryDirty) {
        Scan-ImgGalleryFolder
    }
})

# If Magic Prompt is loaded, auto-free ComfyUI VRAM before Magic Prompt activates
if ($null -ne $script:MagicActivateBtn) {
    $script:MagicActivateBtn.Add_PreviewMouseLeftButtonDown({
        if ([bool]$script:ImgAutoFreeCheck.IsChecked -and $script:ImgState -eq "Ready") {
            Invoke-ImgFreeVramSync
        }
    })
}

# Guarantee managed ComfyUI process tree dies and frees VRAM on window close
# Managed by unified PromptDesigner.ps1 closing prompt

# Populate saved paths into UI boxes without triggering redundant writes
$script:ImgSuppressPathSave = $true
try {
    $script:ImgPathBoxes.ComfyDir.Text     = [string]$script:ImgConfig.ComfyDir
    $script:ImgPathBoxes.PythonExe.Text    = [string]$script:ImgConfig.PythonExe
    $script:ImgPathBoxes.WorkflowJson.Text = [string]$script:ImgConfig.WorkflowJson
    $script:ImgPathBoxes.ModelFile.Text    = [string]$script:ImgConfig.ModelFile
    $script:ImgPathBoxes.ClipFile.Text     = [string]$script:ImgConfig.ClipFile
    $script:ImgPathBoxes.VaeFile.Text      = [string]$script:ImgConfig.VaeFile
    $script:ImgPathBoxes.LoraFile.Text     = [string]$script:ImgConfig.LoraFile
    $script:ImgPathBoxes.OutputDir.Text    = [string]$script:ImgConfig.OutputDir
    $script:ImgPortBox.Text                = [string]$script:ImgConfig.Port
    $script:ImgExtraArgsBox.Text           = [string]$script:ImgConfig.ExtraArgs
} finally {
    $script:ImgSuppressPathSave = $false
}

Validate-ImgPaths
$script:ImgPathsExpander.IsExpanded = (-not ($script:ImgPathsReadyForLaunch -and $script:ImgPathsReadyForGen))
Update-ImgGpuReadout



# === POP-OUT PREVIEW PATCH START ===
$script:ImgPopOutWin       = $null
$script:ImgPopOutTimer     = $null
$script:ImgPopOutSyncing   = $false
$script:ImgPopOutLastPath  = ""
$script:ImgPopOutControls  = @{}
$script:ImgPopDragActive   = $false
$script:ImgPopDragStart    = $null
$script:ImgPopDragTransX   = 0.0
$script:ImgPopDragTransY   = 0.0

function Reset-ImgPopOutZoom {
    $c = $script:ImgPopOutControls
    if (-not $c -or -not $c.ImgScale -or -not $c.ImgTrans -or -not $c.ZoomPct) { return }
    $c.ImgScale.ScaleX = 1.0
    $c.ImgScale.ScaleY = 1.0
    $c.ImgTrans.X = 0.0
    $c.ImgTrans.Y = 0.0
    $c.ZoomPct.Text = "Fit"
}

function Load-ImgPopOutImage {
    param([string]$FilePath)
    $c = $script:ImgPopOutControls
    if (-not $c -or -not $c.ImgFull -or -not $c.Placeholder) { return }
    if (-not [string]::IsNullOrWhiteSpace($FilePath) -and (Test-Path $FilePath)) {
        try {
            $bmp = Load-BitmapUnlocked -Path $FilePath
            if ($null -ne $bmp) {
                $c.ImgFull.Source = $bmp
                $c.ImgFull.Visibility = "Visible"
                $c.Placeholder.Visibility = "Collapsed"
                Reset-ImgPopOutZoom
            } else {
                $c.ImgFull.Source = $null
                $c.ImgFull.Visibility = "Collapsed"
                $c.Placeholder.Visibility = "Visible"
            }
        } catch {
            $c.ImgFull.Source = $null
            $c.ImgFull.Visibility = "Collapsed"
            $c.Placeholder.Visibility = "Visible"
        }
    } else {
        $c.ImgFull.Source = $null
        $c.ImgFull.Visibility = "Collapsed"
        $c.Placeholder.Visibility = "Visible"
    }
    $script:ImgPopOutLastPath = $FilePath
}

function Apply-ImgPopOutZoom {
    param([double]$Factor, [double]$CenterX, [double]$CenterY)
    $c = $script:ImgPopOutControls
    if (-not $c -or -not $c.ImgFull -or $null -eq $c.ImgFull.Source) { return }
    if (-not $c.ImgScale -or -not $c.ImgTrans -or -not $c.ZoomPct) { return }
    $oldScale = [double]$c.ImgScale.ScaleX
    if ($oldScale -le 0.0001) { $oldScale = 1.0 }
    $newScale = [Math]::Max(0.2, [Math]::Min(12.0, $oldScale * $Factor))
    if ([Math]::Abs($newScale - $oldScale) -lt 0.0001) { return }
    $ratio = $newScale / $oldScale
    $c.ImgTrans.X = $CenterX - (($CenterX - [double]$c.ImgTrans.X) * $ratio)
    $c.ImgTrans.Y = $CenterY - (($CenterY - [double]$c.ImgTrans.Y) * $ratio)
    $c.ImgScale.ScaleX = $newScale
    $c.ImgScale.ScaleY = $newScale
    if ([Math]::Abs($newScale - 1.0) -lt 0.01 -and [Math]::Abs($c.ImgTrans.X) -lt 2 -and [Math]::Abs($c.ImgTrans.Y) -lt 2) {
        $c.ZoomPct.Text = "Fit"
    } else {
        $c.ZoomPct.Text = "$([Math]::Round($newScale * 100))%"
    }
}

function Sync-ImgPopOutFromMain {
    if ($null -eq $script:ImgPopOutWin) { return }
    $c = $script:ImgPopOutControls
    if (-not $c -or $c.Count -eq 0) { return }
    $script:ImgPopOutSyncing = $true
    try {
        if ($c.CmbRes -and $script:ImgResCombo) {
            $idxRes = [int]$script:ImgResCombo.SelectedIndex
            if ($idxRes -ge -1 -and $idxRes -lt $c.CmbRes.Items.Count -and [int]$c.CmbRes.SelectedIndex -ne $idxRes) {
                $c.CmbRes.SelectedIndex = $idxRes
            }
        }
        if ($c.CmbBatch -and $script:ImgBatchCombo) {
            $idxBatch = [int]$script:ImgBatchCombo.SelectedIndex
            if ($idxBatch -ge -1 -and $idxBatch -lt $c.CmbBatch.Items.Count -and [int]$c.CmbBatch.SelectedIndex -ne $idxBatch) {
                $c.CmbBatch.SelectedIndex = $idxBatch
            }
        }
        if ($c.TxtSteps -and $script:ImgStepsBox -and -not $c.TxtSteps.IsFocused -and $c.TxtSteps.Text -ne $script:ImgStepsBox.Text) { $c.TxtSteps.Text = $script:ImgStepsBox.Text }
        if ($c.TxtCfg   -and $script:ImgCfgBox   -and -not $c.TxtCfg.IsFocused   -and $c.TxtCfg.Text   -ne $script:ImgCfgBox.Text)   { $c.TxtCfg.Text   = $script:ImgCfgBox.Text }
        if ($c.TxtSeed  -and $script:ImgSeedBox  -and -not $c.TxtSeed.IsFocused  -and $c.TxtSeed.Text  -ne $script:ImgSeedBox.Text)  { $c.TxtSeed.Text  = $script:ImgSeedBox.Text }
        if ($c.ChkRandom -and $script:ImgRandomSeedCheck -and $c.ChkRandom.IsChecked -ne $script:ImgRandomSeedCheck.IsChecked)       { $c.ChkRandom.IsChecked = $script:ImgRandomSeedCheck.IsChecked }

        if ($c.BtnGen -and $script:ImgGenBtn)             { $c.BtnGen.IsEnabled     = $script:ImgGenBtn.IsEnabled }
        if ($c.BtnCancel -and $script:ImgCancelBtn)       { $c.BtnCancel.Visibility = $script:ImgCancelBtn.Visibility }
        if ($c.TxtStatus -and $script:ImgGenStatusText)   { $c.TxtStatus.Text       = $script:ImgGenStatusText.Text }
        if ($c.Caption -and $script:ImgPreviewCaption)    { $c.Caption.Text         = $script:ImgPreviewCaption.Text }

        if ($c.TxtPosRO -and $script:PosOutputBox -and $c.TxtPosRO.Text -ne $script:PosOutputBox.Text) { $c.TxtPosRO.Text = $script:PosOutputBox.Text }
        if ($c.TxtNegRO -and $script:NegOutputBox -and $c.TxtNegRO.Text -ne $script:NegOutputBox.Text) { $c.TxtNegRO.Text = $script:NegOutputBox.Text }

        $curPath = [string]$script:ImgLastPreviewPath
        if ($curPath -ne $script:ImgPopOutLastPath) {
            Load-ImgPopOutImage -FilePath $curPath
        }
    } catch { } finally {
        $script:ImgPopOutSyncing = $false
    }
}

function Show-ImgPopOutWindow {
    if ($null -ne $script:ImgPopOutWin) {
        try {
            if ($script:ImgPopOutWin.WindowState -eq "Minimized") { $script:ImgPopOutWin.WindowState = "Normal" }
            $script:ImgPopOutWin.Activate() | Out-Null
            return
        } catch {
            $script:ImgPopOutWin = $null
        }
    }

    [xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Prompt Designer - Generation Preview"
        Width="1360" Height="860" MinWidth="880" MinHeight="560"
        WindowStartupLocation="CenterScreen"
        Background="#12121A" Foreground="#ECECF4">
    <Grid>
        <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="324"/>
        </Grid.ColumnDefinitions>

        <!-- LEFT: ZOOMABLE / PANNABLE PREVIEW CANVAS -->
        <Grid Grid.Column="0" Background="#0A0A0F">
            <Grid.RowDefinitions>
                <RowDefinition Height="38"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>

            <!-- Canvas Zoom Toolbar -->
            <Border Grid.Row="0" Background="#161620" BorderBrush="#282838" BorderThickness="0,0,1,1" Padding="10,4">
                <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                    <Button Name="BtnFit"     Content="Fit"     Height="24" Padding="10,0" Margin="0,0,6,0" Background="#2A3648" Foreground="#ECECF4" BorderBrush="#3B3B50" Cursor="Hand"/>
                    <Button Name="BtnZoom100" Content="100%"    Height="24" Padding="10,0" Margin="0,0,6,0" Background="#2A3648" Foreground="#ECECF4" BorderBrush="#3B3B50" Cursor="Hand"/>
                    <Button Name="BtnZoomOut" Content="-"       Height="24" Width="28"     Margin="0,0,4,0" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#3B3B50" Cursor="Hand"/>
                    <TextBlock Name="TxtZoomPct" Text="Fit" Foreground="#B8B8CE" VerticalAlignment="Center" Width="52" TextAlignment="Center" FontSize="12"/>
                    <Button Name="BtnZoomIn"  Content="+"       Height="24" Width="28"     Margin="4,0,14,0" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#3B3B50" Cursor="Hand"/>
                    <TextBlock Text="Scroll to zoom, drag to pan" Foreground="#6D6D85" VerticalAlignment="Center" FontSize="11"/>
                </StackPanel>
            </Border>

            <!-- Viewport -->
            <Border Name="Viewport" Grid.Row="1" Background="#0A0A0F" ClipToBounds="True" BorderBrush="#282838" BorderThickness="0,0,1,0">
                <Grid Background="Transparent">
                    <TextBlock Name="TxtPlaceholder" Text="No generated image yet." Foreground="#5A5A70" FontStyle="Italic"
                               HorizontalAlignment="Center" VerticalAlignment="Center" FontSize="14"/>
                    <Image Name="ImgFull" Stretch="Uniform" RenderTransformOrigin="0,0" Visibility="Collapsed" Cursor="SizeAll">
                        <Image.RenderTransform>
                            <TransformGroup>
                                <ScaleTransform x:Name="ImgScale" ScaleX="1" ScaleY="1"/>
                                <TranslateTransform x:Name="ImgTrans" X="0" Y="0"/>
                            </TransformGroup>
                        </Image.RenderTransform>
                    </Image>
                </Grid>
            </Border>

            <!-- Bottom Metadata Strip -->
            <Border Grid.Row="2" Background="#161620" BorderBrush="#282838" BorderThickness="0,1,1,0" Padding="10,6">
                <TextBlock Name="TxtCaption" Text="" Foreground="#A6A6BE" FontSize="11.5" TextTrimming="CharacterEllipsis"/>
            </Border>
        </Grid>

        <!-- RIGHT: QUICK SETTINGS & COMPILED PROMPTS PANEL -->
        <Border Grid.Column="1" Background="#181822" Padding="12">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                </Grid.RowDefinitions>

                <!-- Generate & Status -->
                <StackPanel Grid.Row="0" Margin="0,0,0,12">
                    <Grid Margin="0,0,0,6">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <Button Name="BtnGen" Content="Generate Image" Grid.Column="0" Height="36" FontWeight="Bold" FontSize="13"
                                Background="#7C5CFF" Foreground="White" BorderThickness="0" Cursor="Hand">
                            <Button.Template>
                                <ControlTemplate TargetType="Button">
                                    <Border x:Name="Bd" Background="{TemplateBinding Background}" CornerRadius="3" SnapsToDevicePixels="True">
                                        <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                                    </Border>
                                    <ControlTemplate.Triggers>
                                        <Trigger Property="IsMouseOver" Value="True">
                                            <Setter TargetName="Bd" Property="Background" Value="#8E72FF"/>
                                        </Trigger>
                                        <Trigger Property="IsPressed" Value="True">
                                            <Setter TargetName="Bd" Property="Background" Value="#6A4AE6"/>
                                        </Trigger>
                                        <Trigger Property="IsEnabled" Value="False">
                                            <Setter TargetName="Bd" Property="Opacity" Value="0.45"/>
                                        </Trigger>
                                    </ControlTemplate.Triggers>
                                </ControlTemplate>
                            </Button.Template>
                        </Button>
                        <Button Name="BtnCancel" Content="Cancel" Grid.Column="1" Height="36" Padding="12,0" Margin="6,0,0,0"
                                Background="#B83B3B" Foreground="White" BorderThickness="0" Cursor="Hand" Visibility="Collapsed"/>
                    </Grid>
                    <TextBlock Name="TxtStatus" Text="Ready" Foreground="#A6A6BE" FontSize="11.5" TextWrapping="Wrap"/>
                </StackPanel>

                <!-- Quick Settings -->
                <Border Grid.Row="1" Background="#1F1F2C" BorderBrush="#2E2E42" BorderThickness="1" CornerRadius="4" Padding="10" Margin="0,0,0,12">
                    <StackPanel>
                        <TextBlock Text="QUICK SETTINGS" Foreground="#8C8CA8" FontSize="10.5" FontWeight="Bold" Margin="0,0,0,8"/>

                        <TextBlock Text="Resolution" Foreground="#B8B8CE" FontSize="11.5" Margin="0,0,0,2"/>
                        <ComboBox Name="CmbRes" Height="26" Margin="0,0,0,8"/>

                        <Grid Margin="0,0,0,8">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="8"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="8"/>
                                <ColumnDefinition Width="*"/>
                            </Grid.ColumnDefinitions>
                            <StackPanel Grid.Column="0">
                                <TextBlock Text="Batch" Foreground="#B8B8CE" FontSize="11.5" Margin="0,0,0,2"/>
                                <ComboBox Name="CmbBatch" Height="26"/>
                            </StackPanel>
                            <StackPanel Grid.Column="2">
                                <TextBlock Text="Steps" Foreground="#B8B8CE" FontSize="11.5" Margin="0,0,0,2"/>
                                <TextBox Name="TxtSteps" Height="26" VerticalContentAlignment="Center" Padding="4,0"
                                         Background="#12121A" Foreground="#ECECF4" CaretBrush="#ECECF4" BorderBrush="#343448"/>
                            </StackPanel>
                            <StackPanel Grid.Column="4">
                                <TextBlock Text="CFG" Foreground="#B8B8CE" FontSize="11.5" Margin="0,0,0,2"/>
                                <TextBox Name="TxtCfg" Height="26" VerticalContentAlignment="Center" Padding="4,0"
                                         Background="#12121A" Foreground="#ECECF4" CaretBrush="#ECECF4" BorderBrush="#343448"/>
                            </StackPanel>
                        </Grid>

                        <TextBlock Text="Seed" Foreground="#B8B8CE" FontSize="11.5" Margin="0,0,0,2"/>
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBox Name="TxtSeed" Grid.Column="0" Height="26" VerticalContentAlignment="Center" Padding="4,0" Margin="0,0,8,0"
                                     Background="#12121A" Foreground="#ECECF4" CaretBrush="#ECECF4" BorderBrush="#343448"/>
                            <CheckBox Name="ChkRandom" Grid.Column="1" Content="Random" Foreground="#ECECF4" VerticalAlignment="Center"/>
                        </Grid>
                    </StackPanel>
                </Border>

                <!-- Image Actions -->
                <UniformGrid Grid.Row="2" Columns="2" Margin="0,0,0,12">
                    <Button Name="BtnCopyImg"   Content="Copy Image"    Height="28" Margin="0,0,4,6" Background="#2A3648" Foreground="#ECECF4" BorderBrush="#3B3B50" Cursor="Hand"/>
                    <Button Name="BtnSaveCopy"  Content="Save Copy..."  Height="28" Margin="4,0,0,6" Background="#2A3648" Foreground="#ECECF4" BorderBrush="#3B3B50" Cursor="Hand"/>
                    <Button Name="BtnToMagic"   Content="To Magic"      Height="28" Margin="0,0,4,6" Background="#342E54" Foreground="#ECECF4" BorderBrush="#48406E" Cursor="Hand"/>
                    <Button Name="BtnCopySeed"  Content="Copy Seed"     Height="28" Margin="4,0,0,6" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#3B3B50" Cursor="Hand"/>
                    <Button Name="BtnOpenDir"   Content="Open Folder"   Height="28" Margin="0,0,4,0" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#3B3B50" Cursor="Hand"/>
                    <Button Name="BtnInspect"   Content="Inspect Meta"  Height="28" Margin="4,0,0,0" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#3B3B50" Cursor="Hand"/>
                </UniformGrid>

                <!-- Read-Only Compiled Prompts -->
                <Grid Grid.Row="3">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="2*"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                    </Grid.RowDefinitions>
                    <TextBlock Grid.Row="0" Text="COMPILED POSITIVE (read-only)" Foreground="#8C8CA8" FontSize="10.5" FontWeight="Bold" Margin="0,0,0,4"/>
                    <TextBox Name="TxtPosRO" Grid.Row="1" IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"
                             FontFamily="Consolas" FontSize="11" Padding="6" Margin="0,0,0,8"
                             Background="#12121A" Foreground="#D8D8EC" BorderBrush="#2E2E42"/>
                    <TextBlock Grid.Row="2" Text="COMPILED NEGATIVE (read-only)" Foreground="#8C8CA8" FontSize="10.5" FontWeight="Bold" Margin="0,0,0,4"/>
                    <TextBox Name="TxtNegRO" Grid.Row="3" IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"
                             FontFamily="Consolas" FontSize="11" Padding="6"
                             Background="#12121A" Foreground="#C4B0B0" BorderBrush="#2E2E42"/>
                </Grid>
            </Grid>
        </Border>
    </Grid>
</Window>
'@

    $reader = New-Object System.Xml.XmlNodeReader $xaml
    $win = [System.Windows.Markup.XamlReader]::Load($reader)
    $script:ImgPopOutWin = $win
    if ($script:MainWindow -and $script:MainWindow.Icon) {
        try { $win.Icon = $script:MainWindow.Icon } catch { }
    }
    $script:ImgPopOutLastPath = ""

    $script:ImgPopOutControls = @{
        Viewport     = $win.FindName("Viewport")
        ImgFull      = $win.FindName("ImgFull")
        ImgScale     = $win.FindName("ImgScale")
        ImgTrans     = $win.FindName("ImgTrans")
        Placeholder  = $win.FindName("TxtPlaceholder")
        Caption      = $win.FindName("TxtCaption")
        ZoomPct      = $win.FindName("TxtZoomPct")
        BtnFit       = $win.FindName("BtnFit")
        BtnZoom100   = $win.FindName("BtnZoom100")
        BtnZoomOut   = $win.FindName("BtnZoomOut")
        BtnZoomIn    = $win.FindName("BtnZoomIn")
        BtnGen       = $win.FindName("BtnGen")
        BtnCancel    = $win.FindName("BtnCancel")
        TxtStatus    = $win.FindName("TxtStatus")
        CmbRes       = $win.FindName("CmbRes")
        CmbBatch     = $win.FindName("CmbBatch")
        TxtSteps     = $win.FindName("TxtSteps")
        TxtCfg       = $win.FindName("TxtCfg")
        TxtSeed      = $win.FindName("TxtSeed")
        ChkRandom    = $win.FindName("ChkRandom")
        BtnCopyImg   = $win.FindName("BtnCopyImg")
        BtnSaveCopy  = $win.FindName("BtnSaveCopy")
        BtnToMagic   = $win.FindName("BtnToMagic")
        BtnCopySeed  = $win.FindName("BtnCopySeed")
        BtnOpenDir   = $win.FindName("BtnOpenDir")
        BtnInspect   = $win.FindName("BtnInspect")
        TxtPosRO     = $win.FindName("TxtPosRO")
        TxtNegRO     = $win.FindName("TxtNegRO")
    }

    foreach ($item in $script:ImgResCombo.Items)   { [void]$script:ImgPopOutControls.CmbRes.Items.Add($item) }
    foreach ($item in $script:ImgBatchCombo.Items) { [void]$script:ImgPopOutControls.CmbBatch.Items.Add($item) }

    $script:ImgPopOutControls.BtnFit.Add_Click({
        try { Reset-ImgPopOutZoom } catch { }
    })
    $script:ImgPopOutControls.BtnZoomIn.Add_Click({
        try {
            $vp = $script:ImgPopOutControls.Viewport
            Apply-ImgPopOutZoom -Factor 1.25 -CenterX ($vp.ActualWidth / 2.0) -CenterY ($vp.ActualHeight / 2.0)
        } catch { }
    })
    $script:ImgPopOutControls.BtnZoomOut.Add_Click({
        try {
            $vp = $script:ImgPopOutControls.Viewport
            Apply-ImgPopOutZoom -Factor 0.8 -CenterX ($vp.ActualWidth / 2.0) -CenterY ($vp.ActualHeight / 2.0)
        } catch { }
    })
    $script:ImgPopOutControls.BtnZoom100.Add_Click({
        try {
            $c = $script:ImgPopOutControls
            if (-not $c.ImgFull -or $null -eq $c.ImgFull.Source) { return }
            $bmp = $c.ImgFull.Source
            if ($bmp.PixelWidth -le 0 -or $bmp.PixelHeight -le 0) { return }
            $vw = [Math]::Max(1.0, $c.Viewport.ActualWidth)
            $vh = [Math]::Max(1.0, $c.Viewport.ActualHeight)
            $fitScale = [Math]::Min($vw / $bmp.PixelWidth, $vh / $bmp.PixelHeight)
            if ($fitScale -le 0.0001) { return }
            $targetScale = [Math]::Max(0.2, [Math]::Min(12.0, 1.0 / $fitScale))
            $c.ImgScale.ScaleX = $targetScale
            $c.ImgScale.ScaleY = $targetScale
            $c.ImgTrans.X = ($vw - ($vw * $targetScale)) / 2.0
            $c.ImgTrans.Y = ($vh - ($vh * $targetScale)) / 2.0
            $c.ZoomPct.Text = "100%"
        } catch { }
    })

    $script:ImgPopOutControls.Viewport.Add_MouseWheel({
        param($s, $e)
        try {
            $pt = $e.GetPosition($script:ImgPopOutControls.Viewport)
            $factor = if ($e.Delta -gt 0) { 1.15 } else { 1.0 / 1.15 }
            Apply-ImgPopOutZoom -Factor $factor -CenterX $pt.X -CenterY $pt.Y
            $e.Handled = $true
        } catch { }
    })

    $script:ImgPopOutControls.Viewport.Add_MouseLeftButtonDown({
        param($s, $e)
        try {
            $c = $script:ImgPopOutControls
            if (-not $c.ImgFull -or $null -eq $c.ImgFull.Source) { return }
            $script:ImgPopDragActive = $true
            $script:ImgPopDragStart  = $e.GetPosition($c.Viewport)
            $script:ImgPopDragTransX = [double]$c.ImgTrans.X
            $script:ImgPopDragTransY = [double]$c.ImgTrans.Y
            $c.Viewport.CaptureMouse() | Out-Null
        } catch { }
    })
    $script:ImgPopOutControls.Viewport.Add_MouseMove({
        param($s, $e)
        try {
            if (-not $script:ImgPopDragActive -or $null -eq $script:ImgPopDragStart) { return }
            $c = $script:ImgPopOutControls
            $pt = $e.GetPosition($c.Viewport)
            $c.ImgTrans.X = $script:ImgPopDragTransX + ($pt.X - $script:ImgPopDragStart.X)
            $c.ImgTrans.Y = $script:ImgPopDragTransY + ($pt.Y - $script:ImgPopDragStart.Y)
        } catch { }
    })
    $script:ImgPopOutControls.Viewport.Add_MouseLeftButtonUp({
        try {
            if (-not $script:ImgPopDragActive) { return }
            $script:ImgPopDragActive = $false
            $script:ImgPopOutControls.Viewport.ReleaseMouseCapture()
        } catch { }
    })

    # Two-way settings sync (pop-out -> main)
    $script:ImgPopOutControls.CmbRes.Add_SelectionChanged({
        if ($script:ImgPopOutSyncing) { return }
        $script:ImgPopOutSyncing = $true
        try {
            $idx = [int]$script:ImgPopOutControls.CmbRes.SelectedIndex
            if ($idx -ge -1 -and $idx -lt $script:ImgResCombo.Items.Count) {
                $script:ImgResCombo.SelectedIndex = $idx
            }
        } catch { } finally { $script:ImgPopOutSyncing = $false }
    })
    $script:ImgPopOutControls.CmbBatch.Add_SelectionChanged({
        if ($script:ImgPopOutSyncing) { return }
        $script:ImgPopOutSyncing = $true
        try {
            $idx = [int]$script:ImgPopOutControls.CmbBatch.SelectedIndex
            if ($idx -ge -1 -and $idx -lt $script:ImgBatchCombo.Items.Count) {
                $script:ImgBatchCombo.SelectedIndex = $idx
            }
        } catch { } finally { $script:ImgPopOutSyncing = $false }
    })
    $script:ImgPopOutControls.TxtSteps.Add_TextChanged({
        if ($script:ImgPopOutSyncing) { return }
        $script:ImgPopOutSyncing = $true
        try { $script:ImgStepsBox.Text = $script:ImgPopOutControls.TxtSteps.Text } catch { } finally { $script:ImgPopOutSyncing = $false }
    })
    $script:ImgPopOutControls.TxtCfg.Add_TextChanged({
        if ($script:ImgPopOutSyncing) { return }
        $script:ImgPopOutSyncing = $true
        try { $script:ImgCfgBox.Text = $script:ImgPopOutControls.TxtCfg.Text } catch { } finally { $script:ImgPopOutSyncing = $false }
    })
    $script:ImgPopOutControls.TxtSeed.Add_TextChanged({
        if ($script:ImgPopOutSyncing) { return }
        $script:ImgPopOutSyncing = $true
        try { $script:ImgSeedBox.Text = $script:ImgPopOutControls.TxtSeed.Text } catch { } finally { $script:ImgPopOutSyncing = $false }
    })
    $script:ImgPopOutControls.ChkRandom.Add_Click({
        if ($script:ImgPopOutSyncing) { return }
        $script:ImgPopOutSyncing = $true
        try { $script:ImgRandomSeedCheck.IsChecked = $script:ImgPopOutControls.ChkRandom.IsChecked } catch { } finally { $script:ImgPopOutSyncing = $false }
    })

    # Actions
    $script:ImgPopOutControls.BtnGen.Add_Click({ try { Invoke-ImgGenGenerate } catch { } })
    $script:ImgPopOutControls.BtnCancel.Add_Click({ try { Invoke-ImgCancelGeneration } catch { } })
    $script:ImgPopOutControls.BtnCopyImg.Add_Click({ try { Copy-ImageFileToClipboard -FilePath $script:ImgLastPreviewPath } catch { } })
    $script:ImgPopOutControls.BtnToMagic.Add_Click({ try { Send-ImagePathToMagicPrompt $script:ImgLastPreviewPath } catch { } })
    $script:ImgPopOutControls.BtnCopySeed.Add_Click({
        try {
            if (-not [string]::IsNullOrWhiteSpace($script:ImgLastSeedUsed)) {
                [System.Windows.Clipboard]::SetText($script:ImgLastSeedUsed)
            }
        } catch { }
    })
    $script:ImgPopOutControls.BtnSaveCopy.Add_Click({
        try {
            if ([string]::IsNullOrWhiteSpace($script:ImgLastPreviewPath) -or -not (Test-Path $script:ImgLastPreviewPath)) { return }
            $dlg = New-Object Microsoft.Win32.SaveFileDialog
            $dlg.Filter = "PNG Image (*.png)|*.png|All Files (*.*)|*.*"
            $dlg.FileName = [System.IO.Path]::GetFileName($script:ImgLastPreviewPath)
            if ($dlg.ShowDialog()) { Copy-Item -Path $script:ImgLastPreviewPath -Destination $dlg.FileName -Force }
        } catch { }
    })
    $script:ImgPopOutControls.BtnOpenDir.Add_Click({
        try {
            if (-not [string]::IsNullOrWhiteSpace($script:ImgLastPreviewPath) -and (Test-Path $script:ImgLastPreviewPath)) {
                Start-Process "explorer.exe" -ArgumentList "/select,`"$($script:ImgLastPreviewPath)`""
            } elseif ($script:ImgConfig -and $script:ImgConfig.OutputDir -and (Test-Path $script:ImgConfig.OutputDir)) {
                Start-Process "explorer.exe" -ArgumentList "`"$($script:ImgConfig.OutputDir)`""
            }
        } catch { }
    })
    $script:ImgPopOutControls.BtnInspect.Add_Click({
        try {
            if ($script:ImgInspectCurBtn) {
                $script:ImgInspectCurBtn.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
            }
        } catch { }
    })

    Sync-ImgPopOutFromMain
    Load-ImgPopOutImage -FilePath ([string]$script:ImgLastPreviewPath)

    $script:ImgPopOutTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:ImgPopOutTimer.Interval = [TimeSpan]::FromMilliseconds(250)
    $script:ImgPopOutTimer.Add_Tick({ Sync-ImgPopOutFromMain })
    $script:ImgPopOutTimer.Start()

    $win.Add_Closed({
        if ($script:ImgPopOutTimer) {
            try { $script:ImgPopOutTimer.Stop() } catch {}
            $script:ImgPopOutTimer = $null
        }
        $script:ImgPopOutWin = $null
        $script:ImgPopOutControls = @{}
    })

    $win.Show()
}

# Add "Pop Out" button next to Inspect on the Generate tab toolbar
if ($script:ImgInspectCurBtn -and $script:ImgInspectCurBtn.Parent -is [System.Windows.Controls.Panel]) {
    $btnPopOut = New-SmallButton -Text "Pop Out" -BgHex "#342E54" -Height 24
    $btnPopOut.Margin = "0,0,6,0"
    $btnPopOut.ToolTip = "Open large zoomable preview window with quick generation controls"
    $btnPopOut.Add_Click({ Show-ImgPopOutWindow })
    $script:ImgInspectCurBtn.Parent.Children.Insert(0, $btnPopOut)
}
# === POP-OUT PREVIEW PATCH END ===