#Requires -Version 5.1
<#
    PromptDesigner.ps1
    Portable WPF Prompt Builder for Anima / ComfyUI using full Gelbooru JSONL archive + Custom Tags.
#>

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework

# Distinct Windows taskbar AppUserModelID (must run before main window creation)
if (-not ("Win32.TaskbarId" -as [type])) {
    $def = '[System.Runtime.InteropServices.DllImport("shell32.dll", SetLastError = true)] public static extern int SetCurrentProcessExplicitAppUserModelID([System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.LPWStr)] string AppID);'
    Add-Type -Namespace Win32 -Name TaskbarId -MemberDefinition $def
}
try {
    [void][Win32.TaskbarId]::SetCurrentProcessExplicitAppUserModelID("IslandSoftworks.PromptDesigner.v1")
} catch {}
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

# ==============================================================================
# 1. C# 5 HIGH-SPEED TAG ENGINE (JSONL PARSER, FLAT CACHE, CATEGORY SEARCH)
# ==============================================================================
$TagEngineSource = @"
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;

namespace PromptDesignerCore
{
    public class TagEntry
    {
        public string Name;
        public string LowerUnder;
        public string LowerSpace;
        public int Category;
        public int Count;
        public bool Ambiguous;
        public bool IsCustom;

        public string DisplayLabel
        {
            get
            {
                string countStr;
                if (Count >= 1000000) countStr = (Count / 1000000.0).ToString("0.0", CultureInfo.InvariantCulture) + "M";
                else if (Count >= 1000) countStr = (Count / 1000.0).ToString("0.0", CultureInfo.InvariantCulture) + "k";
                else countStr = Count.ToString(CultureInfo.InvariantCulture);

                if (IsCustom) return "[CUSTOM] " + Name + "  (" + countStr + ")";
                return Name + "  (" + countStr + ")";
            }
        }
    }

    public class TagEngine
    {
        private Dictionary<int, List<TagEntry>> _stockByCat = new Dictionary<int, List<TagEntry>>();
        private List<TagEntry> _customTags = new List<TagEntry>();
        public int TotalStockCount { get; private set; }
        public int TotalCustomCount { get { return _customTags.Count; } }
        public bool LoadedFromCache { get; private set; }

        public TagEngine()
        {
            int[] cats = new int[] { 0, 1, 3, 4, 5, 6 };
            foreach (int c in cats) _stockByCat[c] = new List<TagEntry>();
        }

        public void Load(string jsonlPath, string customCsvPath, string cachePath)
        {
            foreach (int k in new List<int>(_stockByCat.Keys)) _stockByCat[k].Clear();
            TotalStockCount = 0;
            LoadedFromCache = false;

            if (!File.Exists(jsonlPath))
                throw new FileNotFoundException("Could not find tag archive: " + jsonlPath);

            FileInfo fi = new FileInfo(jsonlPath);
            string expectedHeader = "#CACHE_V1|" + fi.LastWriteTimeUtc.Ticks.ToString(CultureInfo.InvariantCulture) + "|" + fi.Length.ToString(CultureInfo.InvariantCulture);

            if (File.Exists(cachePath) && TryLoadCache(cachePath, expectedHeader))
            {
                LoadedFromCache = true;
            }
            else
            {
                LoadJsonl(jsonlPath);
                foreach (KeyValuePair<int, List<TagEntry>> kv in _stockByCat)
                {
                    kv.Value.Sort(delegate(TagEntry a, TagEntry b) { return b.Count.CompareTo(a.Count); });
                }
                WriteCacheAtomic(cachePath, expectedHeader);
            }

            ReloadCustom(customCsvPath);
        }

        private bool TryLoadCache(string cachePath, string expectedHeader)
        {
            try
            {
                using (StreamReader sr = new StreamReader(cachePath, Encoding.UTF8, true, 65536))
                {
                    string header = sr.ReadLine();
                    if (header != expectedHeader) return false;

                    string line;
                    while ((line = sr.ReadLine()) != null)
                    {
                        if (line.Length == 0) continue;
                        string[] parts = line.Split('\t');
                        if (parts.Length < 4) continue;

                        int cat;
                        int cnt;
                        if (!int.TryParse(parts[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out cat)) cat = 0;
                        if (!int.TryParse(parts[2], NumberStyles.Integer, CultureInfo.InvariantCulture, out cnt)) cnt = 0;
                        bool amb = (parts[3] == "1");

                        string name = parts[0];
                        string lu = name.ToLowerInvariant();
                        TagEntry te = new TagEntry();
                        te.Name = name;
                        te.LowerUnder = lu;
                        te.LowerSpace = lu.Replace('_', ' ');
                        te.Category = cat;
                        te.Count = cnt;
                        te.Ambiguous = amb;
                        te.IsCustom = false;

                        List<TagEntry> bucket;
                        if (!_stockByCat.TryGetValue(cat, out bucket))
                        {
                            bucket = new List<TagEntry>();
                            _stockByCat[cat] = bucket;
                        }
                        bucket.Add(te);
                        TotalStockCount++;
                    }
                }
                return TotalStockCount > 0;
            }
            catch
            {
                foreach (int k in new List<int>(_stockByCat.Keys)) _stockByCat[k].Clear();
                TotalStockCount = 0;
                return false;
            }
        }

        private void WriteCacheAtomic(string cachePath, string header)
        {
            string tmpPath = cachePath + ".tmp";
            try
            {
                using (StreamWriter sw = new StreamWriter(tmpPath, false, new UTF8Encoding(false), 65536))
                {
                    sw.WriteLine(header);
                    foreach (KeyValuePair<int, List<TagEntry>> kv in _stockByCat)
                    {
                        List<TagEntry> list = kv.Value;
                        for (int i = 0; i < list.Count; i++)
                        {
                            TagEntry t = list[i];
                            sw.Write(t.Name);
                            sw.Write('\t');
                            sw.Write(t.Category);
                            sw.Write('\t');
                            sw.Write(t.Count);
                            sw.Write('\t');
                            sw.WriteLine(t.Ambiguous ? '1' : '0');
                        }
                    }
                }
                if (File.Exists(cachePath)) File.Delete(cachePath);
                File.Move(tmpPath, cachePath);
            }
            catch
            {
                try { if (File.Exists(tmpPath)) File.Delete(tmpPath); } catch { }
            }
        }

        private void LoadJsonl(string path)
        {
            using (StreamReader sr = new StreamReader(path, Encoding.UTF8, true, 65536))
            {
                string line;
                while ((line = sr.ReadLine()) != null)
                {
                    if (line.Length < 4) continue;

                    string name = ExtractJsonString(line, "\"tag_name\"");
                    if (name == null) name = ExtractJsonString(line, "\"name\"");
                    if (name == null) name = ExtractJsonString(line, "\"tag\"");
                    if (string.IsNullOrEmpty(name)) continue;

                    int cat = ExtractJsonInt(line, "\"category_id\"", -99);
                    if (cat == -99) cat = ExtractJsonInt(line, "\"category\"", -99);
                    if (cat == -99) cat = ExtractJsonInt(line, "\"type\"", 0);

                    int cnt = ExtractJsonInt(line, "\"post_count\"", -99);
                    if (cnt == -99) cnt = ExtractJsonInt(line, "\"count\"", 0);

                    bool amb = ExtractJsonBool(line, "\"is_ambiguous\"");
                    if (!amb) amb = ExtractJsonBool(line, "\"ambiguous\"");

                    string lu = name.ToLowerInvariant();
                    TagEntry te = new TagEntry();
                    te.Name = name;
                    te.LowerUnder = lu;
                    te.LowerSpace = lu.Replace('_', ' ');
                    te.Category = cat;
                    te.Count = cnt;
                    te.Ambiguous = amb;
                    te.IsCustom = false;

                    List<TagEntry> bucket;
                    if (!_stockByCat.TryGetValue(cat, out bucket))
                    {
                        bucket = new List<TagEntry>();
                        _stockByCat[cat] = bucket;
                    }
                    bucket.Add(te);
                    TotalStockCount++;
                }
            }
        }

        private static string ExtractJsonString(string line, string key)
        {
            int idx = line.IndexOf(key, StringComparison.Ordinal);
            if (idx < 0) return null;
            int colon = line.IndexOf(':', idx + key.Length);
            if (colon < 0) return null;
            int pos = colon + 1;
            int len = line.Length;
            while (pos < len && (line[pos] == ' ' || line[pos] == '\t')) pos++;
            if (pos >= len || line[pos] != '"') return null;
            pos++;

            StringBuilder sb = new StringBuilder(32);
            while (pos < len)
            {
                char c = line[pos];
                if (c == '"') return sb.ToString();
                if (c == '\\' && pos + 1 < len)
                {
                    pos++;
                    char esc = line[pos];
                    if (esc == '"' || esc == '\\' || esc == '/') sb.Append(esc);
                    else if (esc == 'n') sb.Append('\n');
                    else if (esc == 'r') sb.Append('\r');
                    else if (esc == 't') sb.Append('\t');
                    else if (esc == 'u' && pos + 4 < len)
                    {
                        string hex = line.Substring(pos + 1, 4);
                        int code;
                        if (int.TryParse(hex, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out code))
                        {
                            sb.Append((char)code);
                            pos += 4;
                        }
                    }
                    else sb.Append(esc);
                }
                else
                {
                    sb.Append(c);
                }
                pos++;
            }
            return sb.ToString();
        }

        private static int ExtractJsonInt(string line, string key, int defaultVal)
        {
            int idx = line.IndexOf(key, StringComparison.Ordinal);
            if (idx < 0) return defaultVal;
            int colon = line.IndexOf(':', idx + key.Length);
            if (colon < 0) return defaultVal;
            int pos = colon + 1;
            int len = line.Length;
            while (pos < len && (line[pos] == ' ' || line[pos] == '\t' || line[pos] == '"')) pos++;
            int start = pos;
            if (pos < len && line[pos] == '-') pos++;
            while (pos < len && line[pos] >= '0' && line[pos] <= '9') pos++;
            if (pos <= start) return defaultVal;
            int val;
            if (int.TryParse(line.Substring(start, pos - start), NumberStyles.Integer, CultureInfo.InvariantCulture, out val))
                return val;
            return defaultVal;
        }

        private static bool ExtractJsonBool(string line, string key)
        {
            int idx = line.IndexOf(key, StringComparison.Ordinal);
            if (idx < 0) return false;
            int colon = line.IndexOf(':', idx + key.Length);
            if (colon < 0) return false;
            int pos = colon + 1;
            int len = line.Length;
            while (pos < len && (line[pos] == ' ' || line[pos] == '\t' || line[pos] == '"')) pos++;
            if (pos >= len) return false;
            char c = line[pos];
            return (c == 't' || c == 'T' || c == '1');
        }

        public void ReloadCustom(string csvPath)
        {
            _customTags.Clear();
            if (!File.Exists(csvPath)) return;

            using (StreamReader sr = new StreamReader(csvPath, Encoding.UTF8, true))
            {
                string header = sr.ReadLine();
                string line;
                while ((line = sr.ReadLine()) != null)
                {
                    if (string.IsNullOrWhiteSpace(line)) continue;
                    List<string> cols = ParseCsvLine(line);
                    if (cols.Count < 1 || string.IsNullOrWhiteSpace(cols[0])) continue;

                    string name = cols[0].Trim();
                    int cat = 0;
                    int cnt = 0;
                    bool amb = false;

                    if (cols.Count > 1) int.TryParse(cols[1].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out cat);
                    if (cols.Count > 2) int.TryParse(cols[2].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out cnt);
                    if (cols.Count > 3)
                    {
                        string a = cols[3].Trim().ToLowerInvariant();
                        amb = (a == "1" || a == "true" || a == "yes");
                    }

                    string lu = name.ToLowerInvariant();
                    TagEntry te = new TagEntry();
                    te.Name = name;
                    te.LowerUnder = lu;
                    te.LowerSpace = lu.Replace('_', ' ');
                    te.Category = cat;
                    te.Count = cnt;
                    te.Ambiguous = amb;
                    te.IsCustom = true;
                    _customTags.Add(te);
                }
            }
            _customTags.Sort(delegate(TagEntry a, TagEntry b) { return b.Count.CompareTo(a.Count); });
        }

        public List<TagEntry> GetCustomTags()
        {
            return new List<TagEntry>(_customTags);
        }

        private static List<string> ParseCsvLine(string line)
        {
            List<string> res = new List<string>();
            StringBuilder cur = new StringBuilder();
            bool inQuotes = false;
            for (int i = 0; i < line.Length; i++)
            {
                char c = line[i];
                if (inQuotes)
                {
                    if (c == '"')
                    {
                        if (i + 1 < line.Length && line[i + 1] == '"') { cur.Append('"'); i++; }
                        else inQuotes = false;
                    }
                    else cur.Append(c);
                }
                else
                {
                    if (c == '"') inQuotes = true;
                    else if (c == ',') { res.Add(cur.ToString()); cur.Length = 0; }
                    else cur.Append(c);
                }
            }
            res.Add(cur.ToString());
            return res;
        }

        public List<TagEntry> Search(string query, int[] categories, bool includeDeprecated, int maxResults)
        {
            List<TagEntry> results = new List<TagEntry>();
            if (string.IsNullOrWhiteSpace(query)) return results;

            string qLower = query.Trim().ToLowerInvariant();
            string qUnder = qLower.Replace(' ', '_');
            string qSpace = qLower.Replace('_', ' ');

            HashSet<int> catSet = new HashSet<int>();
            if (categories != null && categories.Length > 0)
            {
                foreach (int c in categories) catSet.Add(c);
            }
            else
            {
                catSet.Add(0); catSet.Add(1); catSet.Add(3); catSet.Add(4); catSet.Add(5);
            }
            if (includeDeprecated) catSet.Add(6);

            HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            // 1. Custom tags ALWAYS take priority
            List<TagEntry> customSub = new List<TagEntry>();
            for (int i = 0; i < _customTags.Count; i++)
            {
                TagEntry t = _customTags[i];
                if (!catSet.Contains(t.Category)) continue;
                if (t.LowerUnder.StartsWith(qUnder, StringComparison.Ordinal) || t.LowerSpace.StartsWith(qSpace, StringComparison.Ordinal))
                {
                    if (seen.Add(t.LowerUnder))
                    {
                        results.Add(t);
                        if (results.Count >= maxResults) return results;
                    }
                }
                else if (t.LowerUnder.IndexOf(qUnder, StringComparison.Ordinal) >= 0 || t.LowerSpace.IndexOf(qSpace, StringComparison.Ordinal) >= 0)
                {
                    customSub.Add(t);
                }
            }
            for (int i = 0; i < customSub.Count && results.Count < maxResults; i++)
            {
                if (seen.Add(customSub[i].LowerUnder)) results.Add(customSub[i]);
            }
            if (results.Count >= maxResults) return results;

            // 2. Stock archive matches (buckets already sorted descending by Count)
            int needed = maxResults - results.Count;
            List<TagEntry> stockPrefix = new List<TagEntry>();
            List<TagEntry> stockSub = new List<TagEntry>();

            foreach (int c in catSet)
            {
                List<TagEntry> bucket;
                if (!_stockByCat.TryGetValue(c, out bucket)) continue;

                int foundPrefixInBucket = 0;
                int foundSubInBucket = 0;

                for (int i = 0; i < bucket.Count; i++)
                {
                    TagEntry t = bucket[i];
                    if (t.LowerUnder.StartsWith(qUnder, StringComparison.Ordinal) || t.LowerSpace.StartsWith(qSpace, StringComparison.Ordinal))
                    {
                        if (!seen.Contains(t.LowerUnder))
                        {
                            stockPrefix.Add(t);
                            foundPrefixInBucket++;
                            if (foundPrefixInBucket >= needed) break;
                        }
                    }
                    else if (foundSubInBucket < needed)
                    {
                        if (t.LowerUnder.IndexOf(qUnder, StringComparison.Ordinal) >= 0 || t.LowerSpace.IndexOf(qSpace, StringComparison.Ordinal) >= 0)
                        {
                            if (!seen.Contains(t.LowerUnder))
                            {
                                stockSub.Add(t);
                                foundSubInBucket++;
                            }
                        }
                    }
                }
            }

            if (catSet.Count > 1)
            {
                stockPrefix.Sort(delegate(TagEntry a, TagEntry b) { return b.Count.CompareTo(a.Count); });
                stockSub.Sort(delegate(TagEntry a, TagEntry b) { return b.Count.CompareTo(a.Count); });
            }

            for (int i = 0; i < stockPrefix.Count && results.Count < maxResults; i++)
            {
                if (seen.Add(stockPrefix[i].LowerUnder)) results.Add(stockPrefix[i]);
            }
            for (int i = 0; i < stockSub.Count && results.Count < maxResults; i++)
            {
                if (seen.Add(stockSub[i].LowerUnder)) results.Add(stockSub[i]);
            }

            return results;
        }
    }
}
"@

try {
    Add-Type -TypeDefinition $TagEngineSource -Language CSharp
} catch {
    [System.Windows.MessageBox]::Show("Failed to compile internal tag engine:`r`n$($_.Exception.Message)", "Prompt Designer - Startup Error", "OK", "Error") | Out-Null
    exit 1
}

# ==============================================================================
# 2. PATHS, DIRECTORIES, CONFIG & CONSTANTS
# ==============================================================================
$script:CoreDir = Split-Path -Parent $PSCommandPath
$script:RootDir = Split-Path -Parent $script:CoreDir
$script:JsonlPath    = Join-Path $script:CoreDir "gelbooru_tags.jsonl"
$script:CustomCsv    = Join-Path $script:CoreDir "custom_tags.csv"
$script:CachePath    = Join-Path $script:CoreDir "tags.cache"
$script:ConfigPath   = Join-Path $script:CoreDir "config.json"
$script:SavesRoot    = Join-Path $script:RootDir "Saves"
$script:InvCulture   = [System.Globalization.CultureInfo]::InvariantCulture

$RequiredDirs = @(
    "Saves",
    "Saves\Meta", "Saves\Meta\Quality", "Saves\Meta\MetaTags", "Saves\Meta\Artists",
    "Saves\Characters", "Saves\Characters\Character", "Saves\Characters\Series",
    "Saves\Characters\Body", "Saves\Characters\Hair", "Saves\Characters\Face", "Saves\Characters\Outfit",
    "Saves\Composition", "Saves\Composition\Pose", "Saves\Composition\Expression",
    "Saves\Composition\Framing", "Saves\Composition\Background", "Saves\Composition\Description",
    "Saves\Negative", "Saves\Negative\Presets", "Saves\Negative\General",
    "Saves\Prompts", "Saves\Outputs", "MagicBackend\Models", "MagicBackend\Tagger"
)
foreach ($d in $RequiredDirs) {
    $full = Join-Path $script:RootDir $d
    if (-not (Test-Path $full)) { New-Item -ItemType Directory -Path $full -Force | Out-Null }
}
if (-not (Test-Path $script:CustomCsv)) {
    [System.IO.File]::WriteAllText($script:CustomCsv, "tag_name,category_id,post_count,is_ambiguous`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

# Position catalog & target-requiring subset
$script:PositionOptions = @(
    "none",
    # Frame / Placement
    "left", "far left", "upper left", "lower left",
    "center", "upper center", "lower center",
    "right", "far right", "upper right", "lower right",
    # Depth / Layering
    "foreground", "midground", "background",
    "closest to viewer", "farthest from viewer",
    # Physical / Relational (takes Target Character)
    "on top of", "underneath", "behind", "in front of",
    "straddling", "sitting on", "sitting on the lap of",
    "lying on", "lying next to", "leaning on", "leaning against",
    "clinging to", "hugging", "hugging from behind",
    "holding", "being held by", "pressed against",
    "pinned under", "pinned against",
    "kneeling beside", "kneeling in front of",
    "standing behind", "standing over",
    "peeking over", "looming over", "wrapped around",
    "side by side with", "back to back with", "face to face with", "across from",
    # Facing / Orientation
    "facing viewer", "facing away", "facing left", "facing right", "facing"
)

$script:RelationalPositions = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
@(
    "on top of", "underneath", "behind", "in front of",
    "straddling", "sitting on", "sitting on the lap of",
    "lying on", "lying next to", "leaning on", "leaning against",
    "clinging to", "hugging", "hugging from behind",
    "holding", "being held by", "pressed against",
    "pinned under", "pinned against",
    "kneeling beside", "kneeling in front of",
    "standing behind", "standing over",
    "peeking over", "looming over", "wrapped around",
    "side by side with", "back to back with", "face to face with", "across from",
    "facing"
) | ForEach-Object { [void]$script:RelationalPositions.Add($_) }

$script:MetaStarterPresets = [ordered]@{
    "-- Select Starter Preset --" = $null
    "Recommended (Balanced)"      = @("masterpiece", "best quality", "score_9", "score_8", "score_7")
    "Minimal / Turbo"             = @("masterpiece", "best quality")
    "Modern High-Detail"          = @("masterpiece", "best quality", "score_9", "score_8", "year 2025", "newest", "highres", "absurdres")
    "Retro / Classic"             = @("best quality", "score_7", "old", "retro artstyle")
    "LoRA-First (Minimal Bias)"   = @("best quality")
    "Clear Meta"                  = @()
}

$script:QualityQuickChips = @(
    "masterpiece", "best quality", "good quality", "normal quality",
    "score_9", "score_8", "score_7",
    "year 2025", "year 2024", "newest", "recent", "mid", "early", "old",
    "safe", "sensitive", "nsfw", "explicit"
)

$script:NegativeQualityChips = @(
    "worst quality", "low quality", "score_1", "score_2", "score_3",
    "blurry", "jpeg artifacts", "watermark", "signature", "username", "text", "logo",
    "bad anatomy", "bad hands", "extra digits", "fewer digits", "missing fingers",
    "fused fingers", "extra limbs", "mutated hands", "cropped"
)

$script:NegativeStyleChips = @(
    "3d", "photorealistic", "photo", "monochrome", "greyscale", "sepia",
    "sketch", "lineart", "comic", "4koma", "speech bubble", "border"
)

$script:NegativeMultiCharChips = @(
    "duplicate", "twins", "clone", "merged bodies", "fused limbs", "extra head"
)

$script:CategoryNames = [ordered]@{
    0 = "0 - General"
    1 = "1 - Artist"
    3 = "3 - Series / Copyright"
    4 = "4 - Character"
    5 = "5 - Meta"
    6 = "6 - Deprecated"
}

# ==============================================================================
# 3. APPLICATION STATE & CONFIG
# ==============================================================================
function Load-AppConfig {
    $cfg = @{
        IncludeDeprecated = $false
        StripWeightsInNL  = $true
        AutoSolo          = $true
        LoadSampleOnLaunch  = $true
        SuppressSetupPrompt = $false
    }
    if (Test-Path $script:ConfigPath) {
        try {
            $raw = Get-Content -Path $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $raw.IncludeDeprecated) { $cfg.IncludeDeprecated = [bool]$raw.IncludeDeprecated }
            if ($null -ne $raw.StripWeightsInNL) { $cfg.StripWeightsInNL = [bool]$raw.StripWeightsInNL }
            if ($null -ne $raw.AutoSolo) { $cfg.AutoSolo = [bool]$raw.AutoSolo }
            if ($null -ne $raw.LoadSampleOnLaunch) { $cfg.LoadSampleOnLaunch = [bool]$raw.LoadSampleOnLaunch }
            if ($null -ne $raw.SuppressSetupPrompt) { $cfg.SuppressSetupPrompt = [bool]$raw.SuppressSetupPrompt }
        } catch { }
    } else {
        Save-AppConfig $cfg
    }
    return $cfg
}

function Save-AppConfig($cfg) {
    try {
        $json = $cfg | ConvertTo-Json -Depth 5
        [System.IO.File]::WriteAllText($script:ConfigPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function New-TagChip {
    param(
        [string]$Text,
        [int]$Category = 0,
        [double]$Weight = 1.0
    )
    return [PSCustomObject]@{
        Id       = [guid]::NewGuid().ToString()
        Text     = $Text.Trim()
        Category = $Category
        Weight   = [Math]::Round($Weight, 2)
    }
}

function New-CharacterModel {
    param([int]$Index = 1)
    return @{
        Id           = [guid]::NewGuid().ToString()
        Name         = "Character $Index"
        Gender       = "girl"
        Position     = "none"
        TargetCharId = ""
        Character    = (New-Object System.Collections.ArrayList)
        Series       = (New-Object System.Collections.ArrayList)
        Body         = (New-Object System.Collections.ArrayList)
        Hair         = (New-Object System.Collections.ArrayList)
        Face         = (New-Object System.Collections.ArrayList)
        Outfit       = (New-Object System.Collections.ArrayList)
        Pose         = (New-Object System.Collections.ArrayList)
        Expression   = (New-Object System.Collections.ArrayList)
    }
}

$script:Config = Load-AppConfig

$script:State = @{
    Meta = @{
        Quality  = (New-Object System.Collections.ArrayList)
        MetaTags = (New-Object System.Collections.ArrayList)
        Artists  = (New-Object System.Collections.ArrayList)
    }
    Characters = (New-Object System.Collections.ArrayList)
    Composition = @{
        Framing     = (New-Object System.Collections.ArrayList)
        Background  = (New-Object System.Collections.ArrayList)
        Description = ""
        NL = @{
            Scene       = ""
            Lighting    = ""
            Atmosphere  = ""
            Camera      = ""
            Interaction = ""
            Gaze        = ""
            Garment     = ""
            Extra       = ""
        }
    }
    Negative = @{
        Presets = (New-Object System.Collections.ArrayList)
        General = (New-Object System.Collections.ArrayList)
    }
    ManualSubjectCount = ""
}
[void]$script:State.Characters.Add((New-CharacterModel -Index 1))

# Runtime UI registries
$script:TagEngine        = New-Object PromptDesignerCore.TagEngine
$script:SelectedChip     = $null
$script:SelectedBoxObj   = $null
$script:UpdatingWeightUI = $false
$script:TagBoxRegistry   = New-Object System.Collections.ArrayList
$script:CharTabRecords   = New-Object System.Collections.ArrayList
$script:CompSubTabPanel  = $null
$script:AllTabStack      = $null
$script:NLTextBoxes      = @{}
$script:DescTextBox      = $null
$script:PosOutputBox     = $null
$script:NegOutputBox     = $null

# ==============================================================================
# 4. HELPER FUNCTIONS (BRUSHES, DIALOGS, FORMATTERS, COMPILER, NL MAD LIBS)
# ==============================================================================
function Get-Brush([string]$Hex) {
    $b = (New-Object System.Windows.Media.BrushConverter).ConvertFromString($Hex)
    if ($b.CanFreeze) { $b.Freeze() }
    return $b
}

$script:Brushes = @{
    BgMain      = Get-Brush "#121216"
    BgCard      = Get-Brush "#1B1B22"
    BgInput     = Get-Brush "#23232D"
    BgChip      = Get-Brush "#282836"
    BgChipHover = Get-Brush "#333346"
    BgChipSel   = Get-Brush "#3A2F66"
    BorderSub   = Get-Brush "#323242"
    BorderAcc   = Get-Brush "#7C5CFF"
    BorderWarn  = Get-Brush "#E0A82E"
    BorderDup   = Get-Brush "#CC3333"
    TextMain    = Get-Brush "#ECECF4"
    TextMuted   = Get-Brush "#9595AA"
    TextGhost   = Get-Brush "#6A6A80"
    TextDup     = Get-Brush "#FF5555"
    Accent      = Get-Brush "#7C5CFF"
    AccentDark  = Get-Brush "#5D42CC"
    Danger      = Get-Brush "#B83B3B"
}

function Show-InputDialog {
    param(
        [string]$Title = "Rename",
        [string]$Prompt = "Enter new name:",
        [string]$DefaultValue = ""
    )
    $dlg = New-Object System.Windows.Window
    $dlg.Title = $Title
    $dlg.Width = 380
    $dlg.Height = 165
    $dlg.WindowStartupLocation = "CenterOwner"
    $dlg.ResizeMode = "NoResize"
    $dlg.Background = $script:Brushes.BgCard
    $dlg.Foreground = $script:Brushes.TextMain
    if ($script:MainWindow -and $script:MainWindow.IsLoaded) { $dlg.Owner = $script:MainWindow }

    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Margin = "16"

    $lbl = New-Object System.Windows.Controls.TextBlock
    $lbl.Text = $Prompt
    $lbl.Foreground = $script:Brushes.TextMain
    $lbl.Margin = "0,0,0,8"
    [void]$sp.Children.Add($lbl)

    $tb = New-Object System.Windows.Controls.TextBox
    $tb.Text = $DefaultValue
    $tb.Background = $script:Brushes.BgInput
    $tb.Foreground = $script:Brushes.TextMain
    $tb.CaretBrush = $script:Brushes.TextMain
    $tb.BorderBrush = $script:Brushes.BorderSub
    $tb.Padding = "6,5"
    $tb.FontSize = 13
    $tb.Margin = "0,0,0,12"
    [void]$sp.Children.Add($tb)

    $btnPanel = New-Object System.Windows.Controls.StackPanel
    $btnPanel.Orientation = "Horizontal"
    $btnPanel.HorizontalAlignment = "Right"

    $btnOk = New-Object System.Windows.Controls.Button
    $btnOk.Content = "OK"
    $btnOk.Width = 78
    $btnOk.Height = 28
    $btnOk.Margin = "0,0,8,0"
    $btnOk.IsDefault = $true
    $btnOk.Background = $script:Brushes.Accent
    $btnOk.Foreground = $script:Brushes.TextMain
    $btnOk.BorderThickness = "0"
    $btnOk.Add_Click({ $dlg.DialogResult = $true; $dlg.Close() })

    $btnCancel = New-Object System.Windows.Controls.Button
    $btnCancel.Content = "Cancel"
    $btnCancel.Width = 78
    $btnCancel.Height = 28
    $btnCancel.IsCancel = $true
    $btnCancel.Background = $script:Brushes.BgInput
    $btnCancel.Foreground = $script:Brushes.TextMain
    $btnCancel.BorderBrush = $script:Brushes.BorderSub
    $btnCancel.Add_Click({ $dlg.DialogResult = $false; $dlg.Close() })

    [void]$btnPanel.Children.Add($btnOk)
    [void]$btnPanel.Children.Add($btnCancel)
    [void]$sp.Children.Add($btnPanel)
    $dlg.Content = $sp

    $dlg.Add_Loaded({
        $tb.Focus() | Out-Null
        $tb.SelectAll()
    })

    $ok = $dlg.ShowDialog()
    if ($ok -eq $true) { return $tb.Text.Trim() }
    return $null
}

function Normalize-TagKey([string]$t) {
    if ([string]::IsNullOrWhiteSpace($t)) { return "" }
    return ($t.Trim().ToLowerInvariant() -replace '_', ' ')
}

function Format-AnimaTag {
    param(
        [PSCustomObject]$Chip,
        [bool]$IsArtist = $false,
        [bool]$StripWeight = $false
    )
    $t = $Chip.Text.Trim().ToLowerInvariant()
    if ([string]::IsNullOrEmpty($t)) { return "" }

    # Underscores -> spaces, EXCEPT score_* tags
    if ($t -notmatch '^score_') {
        $t = $t -replace '_', ' '
    }

    # Escape literal parentheses (without double-escaping)
    $t = [regex]::Replace($t, '(?<!\\)\(', '\(')
    $t = [regex]::Replace($t, '(?<!\\)\)', '\)')

    if ($IsArtist -and -not $t.StartsWith('@')) {
        $t = "@$t"
    }

    if (-not $StripWeight -and [Math]::Abs($Chip.Weight - 1.0) -gt 0.001) {
        $wStr = $Chip.Weight.ToString("0.00", $script:InvCulture)
        return "($t`:$wStr)"
    }
    return $t
}

function Format-TagList {
    param(
        [System.Collections.ArrayList]$List,
        [bool]$IsArtist = $false,
        [bool]$StripWeight = $false
    )
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($c in $List) {
        $f = Format-AnimaTag -Chip $c -IsArtist $IsArtist -StripWeight $StripWeight
        if (-not [string]::IsNullOrWhiteSpace($f)) { $out.Add($f) }
    }
    return ($out -join ", ")
}

function Get-CharacterById([string]$Id) {
    if ([string]::IsNullOrEmpty($Id)) { return $null }
    foreach ($ch in $script:State.Characters) {
        if ($ch.Id -eq $Id) { return $ch }
    }
    return $null
}

function Get-CharacterDisplayName($CharObj) {
    if ($CharObj.Character.Count -gt 0) {
        $first = ($CharObj.Character[0].Text.Trim() -replace '_', ' ')
        if (-not [string]::IsNullOrWhiteSpace($first)) { return $first }
    }
    return $CharObj.Name
}

function Get-PositionPhrase {
    param(
        $CharObj,
        [bool]$ForSentence = $false
    )
    $pos = $CharObj.Position
    if ([string]::IsNullOrWhiteSpace($pos) -or $pos -eq "none") { return "" }

    $targetName = ""
    if ($script:RelationalPositions.Contains($pos)) {
        $tObj = Get-CharacterById $CharObj.TargetCharId
        if ($null -ne $tObj) {
        $targetName = Get-CharacterDisplayName $tObj
        if ($ForSentence) {
            $targetName = [System.Globalization.CultureInfo]::InvariantCulture.TextInfo.ToTitleCase($targetName.ToLowerInvariant())
        }
    }
    }

    if (-not $ForSentence) {
        if (-not [string]::IsNullOrEmpty($targetName)) { return "$pos $targetName" }
        return $pos
    }

    # Natural phrasing for sentences
    if ($script:RelationalPositions.Contains($pos)) {
        if (-not [string]::IsNullOrEmpty($targetName)) { return "$pos $targetName" }
        return $pos
    }
    switch ($pos) {
        "left"              { return "on the left" }
        "far left"          { return "on the far left" }
        "upper left"        { return "in the upper left" }
        "lower left"        { return "in the lower left" }
        "center"            { return "in the center" }
        "upper center"      { return "in the upper center" }
        "lower center"      { return "in the lower center" }
        "right"             { return "on the right" }
        "far right"         { return "on the far right" }
        "upper right"       { return "in the upper right" }
        "lower right"       { return "in the lower right" }
        "foreground"        { return "in the foreground" }
        "midground"         { return "in the midground" }
        "background"        { return "in the background" }
        "closest to viewer" { return "closest to the viewer" }
        "farthest from viewer" { return "farthest from the viewer" }
        default             { return $pos }
    }
}

function Get-ComputedSubjectCount {
    if (-not [string]::IsNullOrWhiteSpace($script:State.ManualSubjectCount)) {
        return $script:State.ManualSubjectCount.Trim().ToLowerInvariant()
    }
    $girls = 0; $boys = 0; $others = 0
    foreach ($ch in $script:State.Characters) {
        switch ($ch.Gender) {
            "girl"  { $girls++ }
            "boy"   { $boys++ }
            "other" { $others++ }
        }
    }
    $parts = New-Object System.Collections.Generic.List[string]
    if ($girls -eq 1)  { $parts.Add("1girl") }  elseif ($girls -gt 1)  { $parts.Add("${girls}girls") }
    if ($boys -eq 1)   { $parts.Add("1boy") }   elseif ($boys -gt 1)   { $parts.Add("${boys}boys") }
    if ($others -eq 1) { $parts.Add("1other") } elseif ($others -gt 1) { $parts.Add("${others}others") }

    $total = $girls + $boys + $others
    if ($total -eq 1 -and $script:Config.AutoSolo) { $parts.Add("solo") }

    return ($parts -join ", ")
}

function Invoke-CompilePrompts {
    $chunks = New-Object System.Collections.Generic.List[string]

    $qStr  = Format-TagList $script:State.Meta.Quality
    $mStr  = Format-TagList $script:State.Meta.MetaTags
    $aStr  = Format-TagList $script:State.Meta.Artists -IsArtist $true
    $subj  = Get-ComputedSubjectCount
    $fStr  = Format-TagList $script:State.Composition.Framing
    $bgStr = Format-TagList $script:State.Composition.Background
    $desc  = $script:State.Composition.Description.Trim()

    if ($script:State.Characters.Count -le 1) {
        $ch = $script:State.Characters[0]
        $orderList = @(
            $qStr, $mStr, $subj,
            (Format-TagList $ch.Character),
            (Format-TagList $ch.Series),
            $aStr,
            (Format-TagList $ch.Body),
            (Format-TagList $ch.Hair),
            (Format-TagList $ch.Face),
            (Format-TagList $ch.Outfit),
            (Format-TagList $ch.Pose),
            (Format-TagList $ch.Expression),
            $fStr, $bgStr
        )
        foreach ($seg in $orderList) {
            if (-not [string]::IsNullOrWhiteSpace($seg)) { $chunks.Add($seg) }
        }
    } else {
        $allChars   = New-Object System.Collections.Generic.List[string]
        $allSeries  = New-Object System.Collections.Generic.List[string]
        $seenSeries = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

        foreach ($ch in $script:State.Characters) {
            $cs = Format-TagList $ch.Character
            if ($cs) { $allChars.Add($cs) }
            foreach ($sChip in $ch.Series) {
                $sf = Format-AnimaTag -Chip $sChip
                if ($sf -and $seenSeries.Add((Normalize-TagKey $sChip.Text))) {
                    $allSeries.Add($sf)
                }
            }
        }

        $headerParts = @($qStr, $mStr, $subj, ($allChars -join ", "), ($allSeries -join ", "), $aStr, $fStr, $bgStr)
        foreach ($seg in $headerParts) {
            if (-not [string]::IsNullOrWhiteSpace($seg)) { $chunks.Add($seg) }
        }

        if ($true) { # Always Flat Tag Blocks
            foreach ($ch in $script:State.Characters) {
                $cParts = New-Object System.Collections.Generic.List[string]
                $posPhrase = Get-PositionPhrase -CharObj $ch -ForSentence $false
                if ($posPhrase) { $cParts.Add($posPhrase) }
                foreach ($list in @($ch.Character, $ch.Body, $ch.Hair, $ch.Face, $ch.Outfit, $ch.Pose, $ch.Expression)) {
                    $s = Format-TagList $list
                    if ($s) { $cParts.Add($s) }
                }
                if ($cParts.Count -gt 0) { $chunks.Add(($cParts -join ", ")) }
            }
        }
    }

    $posCompiled = $chunks -join ", "
    if (-not [string]::IsNullOrWhiteSpace($desc)) {
        if (-not [string]::IsNullOrWhiteSpace($posCompiled)) { $posCompiled = "$posCompiled, $desc" }
        else { $posCompiled = $desc }
    }
    if ($null -ne $script:PosOutputBox) { $script:PosOutputBox.Text = $posCompiled }

    $negChunks = New-Object System.Collections.Generic.List[string]
    $np = Format-TagList $script:State.Negative.Presets
    $ng = Format-TagList $script:State.Negative.General
    if ($np) { $negChunks.Add($np) }
    if ($ng) { $negChunks.Add($ng) }
    if ($null -ne $script:NegOutputBox) { $script:NegOutputBox.Text = ($negChunks -join ", ") }
}

function Invoke-AutoGenerateNL {
    $strip = [bool]$script:Config.StripWeightsInNL
    $nl    = $script:State.Composition.NL
    $fStr  = Format-TagList $script:State.Composition.Framing -StripWeight $strip
    $bgStr = Format-TagList $script:State.Composition.Background -StripWeight $strip
    $ti    = [System.Globalization.CultureInfo]::InvariantCulture.TextInfo

    $CapFirst = {
        param([string]$s)
        if ([string]::IsNullOrWhiteSpace($s)) { return "" }
        $s = $s.Trim()
        return $s.Substring(0, 1).ToUpper() + $s.Substring(1)
    }

    $TitleCaseSmart = {
        param([string]$s)
        if ([string]::IsNullOrWhiteSpace($s)) { return "" }
        $tc = $ti.ToTitleCase($s.ToLowerInvariant())
        $tc = [regex]::Replace($tc, '\b(Ii|Iii|Iv|Vi|Vii|Viii|Ix|Xi|Xii|Xiii|Xiv|Xv|Xvi|Xvii|Xviii|Xix|Xx)\b', { param($m) $m.Value.ToUpperInvariant() })
        return $tc
    }

    $SplitExprAndGaze = {
        param($exprList)
        $exprOut = New-Object System.Collections.Generic.List[string]
        $gazeOut = New-Object System.Collections.Generic.List[string]
        foreach ($chip in $exprList) {
            $txt = Format-AnimaTag -Chip $chip -StripWeight $strip
            if ([string]::IsNullOrWhiteSpace($txt)) { continue }
            if ($txt -match '^(looking|glancing|staring|averting)\b') {
                $gazeOut.Add($txt)
            } else {
                $exprOut.Add($txt)
            }
        }
        return @{ Expr = $exprOut; Gaze = $gazeOut }
    }

    $FormatExprPhrase = {
        param($exprList)
        if ($exprList.Count -eq 0) { return "" }
        $joined = $exprList -join ", "
        $art = if ($joined -match '^[aeiouAEIOU]') { "an" } else { "a" }
        if ($exprList.Count -eq 1 -and $joined -notmatch '(smile|frown|grin|smirk|blush|pout|glare|scowl|wink|tears|crying|open mouth)$') {
            return "with $art $joined expression"
        }
        return "with $art $joined"
    }

    $FormatCountNL = {
        param([string]$raw)
        if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
        $map = @{
            "1girl" = "one girl"; "2girls" = "two girls"; "3girls" = "three girls"; "4girls" = "four girls"
            "1boy"  = "one boy";  "2boys"  = "two boys";  "3boys"  = "three boys";  "4boys"  = "four boys"
            "1other" = "one character"; "2others" = "two characters"
        }
        $parts = @()
        foreach ($tok in ($raw -split ',')) {
            $t = $tok.Trim().ToLowerInvariant()
            if ([string]::IsNullOrEmpty($t) -or $t -eq "solo") { continue }
            if ($map.ContainsKey($t)) { $parts += $map[$t] }
            else { $parts += ($t -replace '(\d+)([a-z])', '$1 $2') }
        }
        return ($parts -join " and ")
    }

    $BuildCameraLead = {
        param([string]$cam)
        if ([string]::IsNullOrWhiteSpace($cam)) { return "" }
        $cam = $cam.Trim()
        $hasShot = ($cam -match '\bshot\b')
        $startsArt = ($cam -match '^(a|an|the)\s')
        $art = if ($cam -match '^[aeiouAEIOU]') { "An" } else { "A" }
        $lead = if ($startsArt) { & $CapFirst $cam } else { "$art $cam" }
        if (-not $hasShot) { $lead += " shot" }
        return $lead
    }

    $sentences = New-Object System.Collections.Generic.List[string]
    $camClause = if ($nl.Camera.Trim()) { $nl.Camera.Trim() } elseif ($fStr) { $fStr } else { "" }
    $camLead   = & $BuildCameraLead $camClause

    if ($script:State.Characters.Count -eq 1) {
        $ch   = $script:State.Characters[0]
        $name = & $TitleCaseSmart (Get-CharacterDisplayName $ch)
        $ser  = & $TitleCaseSmart (Format-TagList $ch.Series -StripWeight $strip)
        $body = Format-TagList $ch.Body -StripWeight $strip
        $hair = Format-TagList $ch.Hair -StripWeight $strip
        $face = Format-TagList $ch.Face -StripWeight $strip
        $outf = Format-TagList $ch.Outfit -StripWeight $strip
        $pose = Format-TagList $ch.Pose -StripWeight $strip
        $eg   = & $SplitExprAndGaze $ch.Expression

        $pronoun    = switch ($ch.Gender) { "girl" { "She" }; "boy" { "He" }; default { "They" } }
        $verbIs     = if ($pronoun -eq "They") { "are" } else { "is" }
        $genderNoun = if ($ch.Gender -in @("girl", "boy")) { "a $($ch.Gender)" } else { "a character" }

        $lead = if ($camLead) { "$camLead of $name" } else { "$name" }
        if ($ser) { $lead += ", from $ser" }

        $appear = New-Object System.Collections.Generic.List[string]
        if ($body) { $appear.Add($body) }
        if ($hair) { $appear.Add($hair) }
        if ($face) { $appear.Add($face) }
        if ($appear.Count -gt 0) {
            $lead += ", $genderNoun with " + ($appear -join ", ")
        }
        if ($outf) {
            $lead += ", wearing $outf"
            if ($nl.Garment.Trim()) { $lead += " ($($nl.Garment.Trim()))" }
        } elseif ($nl.Garment.Trim()) {
            $lead += ", with clothing $($nl.Garment.Trim())"
        }
        $sentences.Add(($lead.TrimEnd('.', ' ', ',') + "."))

        $actParts = New-Object System.Collections.Generic.List[string]
        if ($pose) { $actParts.Add($pose) }
        $exprPhrase = & $FormatExprPhrase $eg.Expr
        if ($exprPhrase)            { $actParts.Add($exprPhrase) }
        if ($eg.Gaze.Count -gt 0)   { $actParts.Add(($eg.Gaze -join ", ")) }
        if ($nl.Gaze.Trim())        { $actParts.Add($nl.Gaze.Trim()) }
        if ($nl.Interaction.Trim()) { $actParts.Add($nl.Interaction.Trim()) }
        if ($actParts.Count -gt 0) {
            $sentences.Add("$pronoun $verbIs " + ($actParts -join ", ") + ".")
        }
    } else {
        $subjRaw = Get-ComputedSubjectCount
        $subjNL  = & $FormatCountNL $subjRaw
        if ($camLead -or $subjNL) {
            $intro = if ($camLead) { $camLead } else { "A scene" }
            if ($subjNL) { $intro += " featuring $subjNL" }
            $sentences.Add("$intro.")
        }

        foreach ($ch in $script:State.Characters) {
            $name = & $TitleCaseSmart (Get-CharacterDisplayName $ch)
            $ser  = & $TitleCaseSmart (Format-TagList $ch.Series -StripWeight $strip)
            $posS = Get-PositionPhrase -CharObj $ch -ForSentence $true
            $body = Format-TagList $ch.Body -StripWeight $strip
            $hair = Format-TagList $ch.Hair -StripWeight $strip
            $face = Format-TagList $ch.Face -StripWeight $strip
            $outf = Format-TagList $ch.Outfit -StripWeight $strip
            $pose = Format-TagList $ch.Pose -StripWeight $strip
            $eg   = & $SplitExprAndGaze $ch.Expression

            $nameWithSer = if ($ser) { "$name, from $ser," } else { $name }
            if ($script:RelationalPositions.Contains($ch.Position) -and $posS) {
                $line = "$nameWithSer is $posS"
            } elseif ($posS) {
                $capPos = & $CapFirst $posS
                $line = "$capPos is $nameWithSer"
            } else {
                $line = $nameWithSer
            }
            $line = $line.TrimEnd(',')

            $appear = New-Object System.Collections.Generic.List[string]
            if ($body) { $appear.Add($body) }
            if ($hair) { $appear.Add($hair) }
            if ($face) { $appear.Add($face) }
            if ($appear.Count -gt 0) { $line += ", with " + ($appear -join ", ") }
            if ($outf) { $line += ", wearing $outf" }
            if ($pose) { $line += ", $pose" }
            $exprPhrase = & $FormatExprPhrase $eg.Expr
            if ($exprPhrase)          { $line += ", $exprPhrase" }
            if ($eg.Gaze.Count -gt 0) { $line += ", " + ($eg.Gaze -join ", ") }
            $sentences.Add(((& $CapFirst $line).TrimEnd('.', ' ', ',') + "."))
        }

        foreach ($clause in @($nl.Interaction, $nl.Gaze, $nl.Garment)) {
            if (-not [string]::IsNullOrWhiteSpace($clause)) {
                $sentences.Add(((& $CapFirst $clause).TrimEnd('.', ' ', ',') + "."))
            }
        }
    }

    $envParts = New-Object System.Collections.Generic.List[string]
    if ($nl.Scene.Trim()) {
        $envParts.Add("set " + $nl.Scene.Trim())
    } elseif ($bgStr) {
        $envParts.Add("set against $bgStr")
    }
    if ($nl.Lighting.Trim())   { $envParts.Add("illuminated by " + $nl.Lighting.Trim()) }
    if ($nl.Atmosphere.Trim()) { $envParts.Add("with a " + $nl.Atmosphere.Trim() + " atmosphere") }

    if ($envParts.Count -gt 0) {
        $sentences.Add("The scene is " + ($envParts -join ", ") + ".")
    }

    if ($nl.Extra.Trim()) {
        $sentences.Add(((& $CapFirst $nl.Extra).TrimEnd('.') + "."))
    }

    $result = ($sentences -join " ").Trim()
    $script:State.Composition.Description = $result
    if ($null -ne $script:DescTextBox) { $script:DescTextBox.Text = $result }
    Invoke-CompilePrompts
}

# ==============================================================================
# 5. SAVE / LOAD JSON HELPERS
# ==============================================================================
function Convert-TagListToRaw($List) {
    $arr = @()
    foreach ($c in $List) {
        $arr += [ordered]@{ Text = $c.Text; Category = [int]$c.Category; Weight = [double]$c.Weight }
    }
    return $arr
}

function Load-RawIntoTagList {
    param(
        $RawItems,
        [System.Collections.ArrayList]$TargetList,
        [bool]$Merge = $false
    )
    if (-not $Merge) { $TargetList.Clear() }
    if ($null -eq $RawItems) { return }
    foreach ($it in @($RawItems)) {
        if ($null -ne $it -and -not [string]::IsNullOrWhiteSpace($it.Text)) {
            $w = if ($null -ne $it.Weight) { [double]$it.Weight } else { 1.0 }
            $cat = if ($null -ne $it.Category) { [int]$it.Category } else { 0 }
            [void]$TargetList.Add((New-TagChip -Text $it.Text -Category $cat -Weight $w))
        }
    }
}

function Show-SaveJsonDialog {
    param([string]$SubFolder, [string]$DefaultName, $DataObject)
    $dir = Join-Path $script:SavesRoot $SubFolder
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.InitialDirectory = $dir
    $dlg.Filter = "JSON Preset (*.json)|*.json|All Files (*.*)|*.*"
    $dlg.FileName = $DefaultName
    $dlg.DefaultExt = ".json"
    if ($dlg.ShowDialog() -eq $true) {
        try {
            $json = $DataObject | ConvertTo-Json -Depth 12
            [System.IO.File]::WriteAllText($dlg.FileName, $json, (New-Object System.Text.UTF8Encoding($false)))
        } catch {
            [System.Windows.MessageBox]::Show("Failed to save file:`r`n$($_.Exception.Message)", "Save Error", "OK", "Error") | Out-Null
        }
    }
}

function Show-LoadJsonDialog {
    param([string]$SubFolder)
    $dir = Join-Path $script:SavesRoot $SubFolder
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.InitialDirectory = $dir
    $dlg.Filter = "JSON Preset (*.json)|*.json|All Files (*.*)|*.*"
    if ($dlg.ShowDialog() -eq $true) {
        try {
            $raw = [System.IO.File]::ReadAllText($dlg.FileName, [System.Text.Encoding]::UTF8)
            return ($raw | ConvertFrom-Json)
        } catch {
            [System.Windows.MessageBox]::Show("Failed to read JSON file:`r`n$($_.Exception.Message)", "Load Error", "OK", "Error") | Out-Null
        }
    }
    return $null
}

function Prompt-ReplaceOrMerge {
    param([string]$SectionName)
    $res = [System.Windows.MessageBox]::Show(
        "'$SectionName' already contains tags.`r`n`r`nYes = Replace existing tags`r`nNo = Merge / Append to existing tags`r`nCancel = Abort",
        "Load Mode",
        "YesNoCancel",
        "Question"
    )
    return $res
}

function Show-ExportTxtDialog {
    param([string]$DefaultName, [string]$Content)
    $dir = Join-Path $script:SavesRoot "Prompts"
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.InitialDirectory = $dir
    $dlg.Filter = "Text File (*.txt)|*.txt|All Files (*.*)|*.*"
    $dlg.FileName = $DefaultName
    $dlg.DefaultExt = ".txt"
    if ($dlg.ShowDialog() -eq $true) {
        try {
            [System.IO.File]::WriteAllText($dlg.FileName, $Content, (New-Object System.Text.UTF8Encoding($false)))
        } catch {
            [System.Windows.MessageBox]::Show("Failed to export prompt:`r`n$($_.Exception.Message)", "Export Error", "OK", "Error") | Out-Null
        }
    }
}

# ==============================================================================
# 6. REUSABLE UI FACTORIES (WATERMARK TEXTBOX, TAG CHIP BOX, WEIGHT BAR)
# ==============================================================================
function New-SmallButton {
    param([string]$Text, [string]$BgHex = "#2A2A38", [int]$Height = 24, [string]$Padding = "8,2")
    $btn = New-Object System.Windows.Controls.Button
    $btn.Content = $Text
    $btn.Height = $Height
    $btn.Padding = $Padding
    $btn.Background = Get-Brush $BgHex
    $btn.Foreground = $script:Brushes.TextMain
    $btn.BorderBrush = $script:Brushes.BorderSub
    $btn.BorderThickness = "1"
    $btn.Cursor = "Hand"
    $btn.FontSize = 11.5
    return $btn
}

function New-WatermarkTextBox {
    param(
        [string]$Placeholder,
        [bool]$MultiLine = $false,
        [int]$Height = 30
    )
    $grid = New-Object System.Windows.Controls.Grid

    $tb = New-Object System.Windows.Controls.TextBox
    $tb.Background = $script:Brushes.BgInput
    $tb.Foreground = $script:Brushes.TextMain
    $tb.CaretBrush = $script:Brushes.TextMain
    $tb.BorderBrush = $script:Brushes.BorderSub
    $tb.BorderThickness = "1"
    $tb.Padding = "7,5"
    $tb.FontSize = 12.5
    if ($MultiLine) {
        $tb.AcceptsReturn = $true
        $tb.TextWrapping = "Wrap"
        $tb.VerticalScrollBarVisibility = "Auto"
        $tb.MinHeight = $Height
    } else {
        $tb.Height = $Height
        $tb.VerticalContentAlignment = "Center"
    }

    $wm = New-Object System.Windows.Controls.TextBlock
    $wm.Text = $Placeholder
    $wm.Foreground = $script:Brushes.TextGhost
    $wm.FontSize = 12
    $wm.FontStyle = "Italic"
    $wm.Margin = "9,6,8,4"
    $wm.IsHitTestVisible = $false
    $wm.TextTrimming = "CharacterEllipsis"
    if ($MultiLine) { $wm.TextWrapping = "Wrap" }

    $tb.Tag = @{ Watermark = $wm }
    $tb.Add_TextChanged({
        param($sender, $e)
        $w = $sender.Tag.Watermark
        if ([string]::IsNullOrEmpty($sender.Text)) { $w.Visibility = "Visible" }
        else { $w.Visibility = "Collapsed" }
    })

    [void]$grid.Children.Add($tb)
    [void]$grid.Children.Add($wm)

    return @{ Container = $grid; TextBox = $tb; Watermark = $wm }
}

function Set-SelectedChip {
    param($Chip, $BoxObj)
    $prevBox = $script:SelectedBoxObj
    $script:SelectedChip = $Chip
    $script:SelectedBoxObj = $BoxObj

    if ($null -ne $prevBox -and $prevBox -ne $BoxObj) { & $prevBox.RefreshChips $prevBox }
    if ($null -ne $BoxObj) { & $BoxObj.RefreshChips $BoxObj }

    Update-WeightBarUI
    Update-AllTabView
}

function Update-WeightBarUI {
    $script:UpdatingWeightUI = $true
    try {
        if ($null -eq $script:SelectedChip) {
            $script:WbLabel.Text = "No tag selected — click any tag chip to adjust weight or reorder"
            $script:WbSlider.IsEnabled = $false
            $script:WbManualBox.IsEnabled = $false
            $script:WbManualBox.Text = ""
            $script:WbBtnMinus.IsEnabled = $false
            $script:WbBtnPlus.IsEnabled = $false
            $script:WbBtnReset.IsEnabled = $false
            $script:WbBtnLeft.IsEnabled = $false
            $script:WbBtnRight.IsEnabled = $false
            $script:WbBtnRemove.IsEnabled = $false
        } else {
            $c = $script:SelectedChip
            $bTitle = if ($script:SelectedBoxObj) { $script:SelectedBoxObj.Title } else { "" }
            $script:WbLabel.Text = "Selected [$bTitle]: $($c.Text)"
            $script:WbSlider.IsEnabled = $true
            $script:WbManualBox.IsEnabled = $true
            $script:WbBtnMinus.IsEnabled = $true
            $script:WbBtnPlus.IsEnabled = $true
            $script:WbBtnReset.IsEnabled = $true
            $script:WbBtnLeft.IsEnabled = $true
            $script:WbBtnRight.IsEnabled = $true
            $script:WbBtnRemove.IsEnabled = $true

            $clamped = [Math]::Max(0.5, [Math]::Min(1.5, $c.Weight))
            $script:WbSlider.Value = $clamped
            $script:WbManualBox.Text = $c.Weight.ToString("0.00", $script:InvCulture)
        }
    } finally {
        $script:UpdatingWeightUI = $false
    }
}

function Apply-WeightToSelected([double]$NewWeight) {
    if ($null -eq $script:SelectedChip) { return }
    $script:SelectedChip.Weight = [Math]::Round($NewWeight, 2)
    Update-WeightBarUI
    if ($null -ne $script:SelectedBoxObj) { & $script:SelectedBoxObj.RefreshChips $script:SelectedBoxObj }
    Update-AllTabView
    Invoke-CompilePrompts
}

function Remove-SelectedChip {
    if ($null -eq $script:SelectedChip -or $null -eq $script:SelectedBoxObj) { return }
    $box = $script:SelectedBoxObj
    $idx = $box.TagList.IndexOf($script:SelectedChip)
    if ($idx -ge 0) {
        $box.TagList.RemoveAt($idx)
        $script:SelectedChip = $null
        $script:SelectedBoxObj = $null
        & $box.RefreshChips $box
        Update-WeightBarUI
        Update-AllTabView
        Invoke-CompilePrompts
    }
}

function Move-SelectedChip([int]$Delta) {
    if ($null -eq $script:SelectedChip -or $null -eq $script:SelectedBoxObj) { return }
    $list = $script:SelectedBoxObj.TagList
    $idx = $list.IndexOf($script:SelectedChip)
    $newIdx = $idx + $Delta
    if ($idx -lt 0 -or $newIdx -lt 0 -or $newIdx -ge $list.Count) { return }
    $item = $list[$idx]
    $list.RemoveAt($idx)
    $list.Insert($newIdx, $item)
    & $script:SelectedBoxObj.RefreshChips $script:SelectedBoxObj
    Update-AllTabView
    Invoke-CompilePrompts
}

function New-TagBoxControl {
    param(
        [string]$Title,
        [string]$Placeholder,
        [int[]]$Categories,
        [int]$DefaultCategory = 0,
        [System.Collections.ArrayList]$TagList,
        [string]$SaveSubfolder,
        [bool]$IsArtist = $false,
        [bool]$IsNegative = $false
    )

    $card = New-Object System.Windows.Controls.Border
    $card.Background = $script:Brushes.BgCard
    $card.BorderBrush = $script:Brushes.BorderSub
    $card.BorderThickness = "1"
    $card.CornerRadius = "6"
    $card.Padding = "10"
    $card.Margin = "0,0,0,10"

    $stack = New-Object System.Windows.Controls.StackPanel

    # Header Row
    $hdrGrid = New-Object System.Windows.Controls.Grid
    $hdrGrid.Margin = "0,0,0,6"

    $lbl = New-Object System.Windows.Controls.TextBlock
    $lbl.Text = $Title
    $lbl.FontWeight = "SemiBold"
    $lbl.FontSize = 13
    $lbl.Foreground = $script:Brushes.TextMain
    $lbl.VerticalAlignment = "Center"
    [void]$hdrGrid.Children.Add($lbl)

    $btnRow = New-Object System.Windows.Controls.StackPanel
    $btnRow.Orientation = "Horizontal"
    $btnRow.HorizontalAlignment = "Right"

    $btnSave  = New-SmallButton -Text "Save"
    $btnLoad  = New-SmallButton -Text "Load"
    $btnClear = New-SmallButton -Text "Clear" -BgHex "#332228"
    $btnSave.Margin  = "0,0,5,0"
    $btnLoad.Margin  = "0,0,5,0"

    [void]$btnRow.Children.Add($btnSave)
    [void]$btnRow.Children.Add($btnLoad)
    [void]$btnRow.Children.Add($btnClear)
    [void]$hdrGrid.Children.Add($btnRow)
    [void]$stack.Children.Add($hdrGrid)

    # Search input + Watermark + Autocomplete Popup
    $wmBox = New-WatermarkTextBox -Placeholder $Placeholder -Height 30
    $tb = $wmBox.TextBox
    [void]$stack.Children.Add($wmBox.Container)

    $popup = New-Object System.Windows.Controls.Primitives.Popup
    $popup.PlacementTarget = $tb
    $popup.Placement = "Bottom"
    $popup.StaysOpen = $false
    $popup.AllowsTransparency = $true

    $popBorder = New-Object System.Windows.Controls.Border
    $popBorder.Background = $script:Brushes.BgInput
    $popBorder.BorderBrush = $script:Brushes.BorderAcc
    $popBorder.BorderThickness = "1"
    $popBorder.CornerRadius = "4"

    $lb = New-Object System.Windows.Controls.ListBox
    $lb.Background = $script:Brushes.BgInput
    $lb.Foreground = $script:Brushes.TextMain
    $lb.BorderThickness = "0"
    $lb.MaxHeight = 230
    $lb.MinWidth = 340
    $lb.DisplayMemberPath = "DisplayLabel"
    $lb.FontSize = 12
    $popBorder.Child = $lb
    $popup.Child = $popBorder

    # Tag Chips WrapPanel
    $wrap = New-Object System.Windows.Controls.WrapPanel
    $wrap.Margin = "0,8,0,0"
    [void]$stack.Children.Add($wrap)

    $card.Child = $stack

    # Box control state object
    $boxObj = [PSCustomObject]@{
        Title           = $Title
        Categories      = $Categories
        DefaultCategory = $DefaultCategory
        TagList         = $TagList
        SaveSubfolder   = $SaveSubfolder
        IsArtist        = $IsArtist
        IsNegative      = $IsNegative
        Card            = $card
        TextBox         = $tb
        Popup           = $popup
        ListBox         = $lb
        WrapPanel       = $wrap
        RefreshChips    = $null
        AddTagText      = $null
    }

    $boxObj.RefreshChips = {
        param($boxObj)
        if ($null -eq $boxObj) { return }
        $wrapPanel = $boxObj.WrapPanel
        $wrapPanel.Children.Clear()

        # Count duplicates per box (case-insensitive, underscore/space normalized)
        $counts = @{}
        foreach ($c in $boxObj.TagList) {
            $k = Normalize-TagKey $c.Text
            if ($counts.ContainsKey($k)) { $counts[$k]++ } else { $counts[$k] = 1 }
        }

        foreach ($c in $boxObj.TagList) {
            $k = Normalize-TagKey $c.Text
            $isDup = ($counts[$k] -gt 1)
            $isSel = ($script:SelectedChip -eq $c)
            $isWeighted = ([Math]::Abs($c.Weight - 1.0) -gt 0.001)

            $chipBtn = New-Object System.Windows.Controls.Button
            $chipLabel = $c.Text
            if ($isWeighted) { $chipLabel = "$chipLabel [$($c.Weight.ToString('0.00', $script:InvCulture))]" }
            $chipBtn.Content = $chipLabel
            $chipBtn.Padding = "8,3"
            $chipBtn.Margin = "0,0,6,6"
            $chipBtn.FontSize = 12
            $chipBtn.Cursor = "Hand"
            $chipBtn.BorderThickness = if ($isSel) { "2" } else { "1" }

            $chipBtn.Background = if ($isSel) { $script:Brushes.BgChipSel } else { $script:Brushes.BgChip }
            $chipBtn.Foreground = if ($isDup) { $script:Brushes.TextDup } else { $script:Brushes.TextMain }

            if ($isSel)      { $chipBtn.BorderBrush = $script:Brushes.BorderAcc }
            elseif ($isDup)  { $chipBtn.BorderBrush = $script:Brushes.BorderDup }
            elseif ($isWeighted) { $chipBtn.BorderBrush = $script:Brushes.BorderWarn }
            else             { $chipBtn.BorderBrush = $script:Brushes.BorderSub }

            $chipBtn.Tag = @{ Chip = $c; BoxObj = $boxObj }
            $chipBtn.Add_Click({
                param($sender, $e)
                Set-SelectedChip -Chip $sender.Tag.Chip -BoxObj $sender.Tag.BoxObj
            })
            # Middle-click or Right-click quick delete option? Right-click selects & offers quick remove
            $chipBtn.Add_MouseRightButtonUp({
                param($sender, $e)
                Set-SelectedChip -Chip $sender.Tag.Chip -BoxObj $sender.Tag.BoxObj
                Remove-SelectedChip
                $e.Handled = $true
            })

            [void]$wrapPanel.Children.Add($chipBtn)
        }
    }

    $boxObj.AddTagText = {
        param([string]$RawText, [int]$Cat = -1)
        $clean = $RawText.Trim()
        if ([string]::IsNullOrWhiteSpace($clean)) { return }
        if ($Cat -lt 0) { $Cat = $boxObj.DefaultCategory }
        $chip = New-TagChip -Text $clean -Category $Cat -Weight 1.0
        [void]$boxObj.TagList.Add($chip)
        $boxObj.TextBox.Text = ""
        $boxObj.Popup.IsOpen = $false
        Set-SelectedChip -Chip $chip -BoxObj $boxObj
        Invoke-CompilePrompts
    }.GetNewClosure()

    # Bind TextBox events
    $tb.Tag["BoxObj"] = $boxObj
    $tb.Add_TextChanged({
        param($sender, $e)
        $b = $sender.Tag.BoxObj
        $q = $sender.Text.Trim()
        if ($q.Length -lt 2) {
            $b.Popup.IsOpen = $false
            return
        }
        $searchResults = $script:TagEngine.Search($q, $b.Categories, [bool]$script:Config.IncludeDeprecated, 15)
        if ($searchResults.Count -gt 0) {
            $b.ListBox.ItemsSource = $searchResults
            $b.ListBox.SelectedIndex = 0
            $b.ListBox.MinWidth = [Math]::Max(320, $sender.ActualWidth)
            $b.Popup.IsOpen = $true
        } else {
            $b.Popup.IsOpen = $false
        }
    })

    $tb.Add_PreviewKeyDown({
        param($sender, $e)
        $b = $sender.Tag.BoxObj
        if ($e.Key -eq [System.Windows.Input.Key]::Down -and $b.Popup.IsOpen) {
            if ($b.ListBox.SelectedIndex -lt ($b.ListBox.Items.Count - 1)) {
                $b.ListBox.SelectedIndex++
                $b.ListBox.ScrollIntoView($b.ListBox.SelectedItem)
            }
            $e.Handled = $true
        }
        elseif ($e.Key -eq [System.Windows.Input.Key]::Up -and $b.Popup.IsOpen) {
            if ($b.ListBox.SelectedIndex -gt 0) {
                $b.ListBox.SelectedIndex--
                $b.ListBox.ScrollIntoView($b.ListBox.SelectedItem)
            }
            $e.Handled = $true
        }
        elseif ($e.Key -eq [System.Windows.Input.Key]::Escape) {
            if ($b.Popup.IsOpen) {
                $b.Popup.IsOpen = $false
                $e.Handled = $true
            }
        }
        elseif ($e.Key -eq [System.Windows.Input.Key]::Tab -and $b.Popup.IsOpen) {
            if ($null -ne $b.ListBox.SelectedItem) {
                $sel = $b.ListBox.SelectedItem
                & $b.AddTagText $sel.Name $sel.Category
                $e.Handled = $true
            }
        }
        elseif ($e.Key -eq [System.Windows.Input.Key]::Enter) {
            if ($b.Popup.IsOpen -and $null -ne $b.ListBox.SelectedItem) {
                $sel = $b.ListBox.SelectedItem
                & $b.AddTagText $sel.Name $sel.Category
            } elseif (-not [string]::IsNullOrWhiteSpace($sender.Text)) {
                # Unknown / freeform tag adds directly
                & $b.AddTagText $sender.Text $b.DefaultCategory
            }
            $e.Handled = $true
        }
    })

    $lb.Tag = $boxObj
    $lb.Add_PreviewMouseLeftButtonDown({
        param($sender, $e)
        $item = [System.Windows.Media.VisualTreeHelper]::HitTest($sender, $e.GetPosition($sender))
        if ($null -ne $item) {
            $dep = $item.VisualHit
            while ($null -ne $dep -and -not ($dep -is [System.Windows.Controls.ListBoxItem])) {
                $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
            }
            if ($dep -is [System.Windows.Controls.ListBoxItem] -and $null -ne $dep.DataContext) {
                $b = $sender.Tag
                $te = $dep.DataContext
                & $b.AddTagText $te.Name $te.Category
                $b.TextBox.Focus() | Out-Null
                $e.Handled = $true
            }
        }
    })

    # Per-box Save / Load / Clear
    $btnSave.Tag = $boxObj
    $btnSave.Add_Click({
        param($sender, $e)
        $b = $sender.Tag
        $data = [ordered]@{ Type = "TagList"; Section = $b.Title; Tags = (Convert-TagListToRaw $b.TagList) }
        Show-SaveJsonDialog -SubFolder $b.SaveSubfolder -DefaultName ($b.Title -replace '[^a-zA-Z0-9_\-]', '_') -DataObject $data
    })

    $btnLoad.Tag = $boxObj
    $btnLoad.Add_Click({
        param($sender, $e)
        $b = $sender.Tag
        $loaded = Show-LoadJsonDialog -SubFolder $b.SaveSubfolder
        if ($null -eq $loaded) { return }
        $merge = $false
        if ($b.TagList.Count -gt 0) {
            $ans = Prompt-ReplaceOrMerge -SectionName $b.Title
            if ($ans -eq "Cancel") { return }
            $merge = ($ans -eq "No")
        }
        Load-RawIntoTagList -RawItems $loaded.Tags -TargetList $b.TagList -Merge $merge
        & $b.RefreshChips $b
        Update-AllTabView
        Invoke-CompilePrompts
    })

    $btnClear.Tag = $boxObj
    $btnClear.Add_Click({
        param($sender, $e)
        $b = $sender.Tag
        if ($b.TagList.Count -eq 0) { return }
        if ($script:SelectedBoxObj -eq $b) {
            $script:SelectedChip = $null
            $script:SelectedBoxObj = $null
            Update-WeightBarUI
        }
        $b.TagList.Clear()
        & $b.RefreshChips $b
        Update-AllTabView
        Invoke-CompilePrompts
    })

    & $boxObj.RefreshChips $boxObj
    [void]$script:TagBoxRegistry.Add($boxObj)
    return $boxObj
}

function New-QuickToggleRow {
    param(
        [string]$Label,
        [string[]]$Tags,
        $TargetBoxObj
    )
    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Margin = "0,0,0,8"

    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $Label
    $tb.Foreground = $script:Brushes.TextMuted
    $tb.FontSize = 11.5
    $tb.Margin = "0,0,0,4"
    [void]$sp.Children.Add($tb)

    $wp = New-Object System.Windows.Controls.WrapPanel
    foreach ($t in $Tags) {
        $btn = New-SmallButton -Text $t -BgHex "#222230" -Height 24 -Padding "7,1"
        $btn.Margin = "0,0,5,5"
        $btn.Tag = @{ TagText = $t; BoxObj = $TargetBoxObj }
        $btn.Add_Click({
            param($sender, $e)
            $b = $sender.Tag.BoxObj
            $txt = $sender.Tag.TagText
            $norm = Normalize-TagKey $txt
            $existing = $null
            foreach ($c in $b.TagList) {
                if ((Normalize-TagKey $c.Text) -eq $norm) { $existing = $c; break }
            }
            if ($null -ne $existing) {
                if ($script:SelectedChip -eq $existing) {
                    $script:SelectedChip = $null
                    $script:SelectedBoxObj = $null
                    Update-WeightBarUI
                }
                $b.TagList.Remove($existing)
                & $b.RefreshChips $b
                Update-AllTabView
                Invoke-CompilePrompts
            } else {
                & $b.AddTagText $txt $b.DefaultCategory
            }
        })
        [void]$wp.Children.Add($btn)
    }
    [void]$sp.Children.Add($wp)
    return $sp
}

# ==============================================================================
# 7. DYNAMIC TAB BUILDERS (META, CHARACTERS, COMPOSITION, ALL, NEGATIVE, CUSTOM)
# ==============================================================================
function Refresh-AllTargetDropdowns {
    foreach ($rec in $script:CharTabRecords) {
        $ch = $rec.Model
        $cb = $rec.TargetCombo
        $cb.Tag["Suppress"] = $true
        try {
            $cb.Items.Clear()
            $noneItem = [PSCustomObject]@{ Id = ""; Display = "(None)" }
            [void]$cb.Items.Add($noneItem)
            $selItem = $noneItem

            foreach ($other in $script:State.Characters) {
                if ($other.Id -eq $ch.Id) { continue }
                $it = [PSCustomObject]@{ Id = $other.Id; Display = $other.Name }
                [void]$cb.Items.Add($it)
                if ($other.Id -eq $ch.TargetCharId) { $selItem = $it }
            }
            if ($selItem.Id -eq "") { $ch.TargetCharId = "" }
            $cb.SelectedItem = $selItem
            $cb.IsEnabled = ($script:State.Characters.Count -gt 1 -and $script:RelationalPositions.Contains($ch.Position))
        } finally {
            $cb.Tag["Suppress"] = $false
        }
    }
}

function Rename-CharacterTab($CharRecord) {
    $ch = $CharRecord.Model
    $newName = Show-InputDialog -Title "Rename Character Tab" -Prompt "Enter new name for '$($ch.Name)':" -DefaultValue $ch.Name
    if ([string]::IsNullOrWhiteSpace($newName)) { return }

    $ch.Name = $newName
    $CharRecord.TabHeaderText.Text = $newName
    if ($null -ne $CharRecord.CompSubTab) { $CharRecord.CompSubTab.Header = $newName }

    Refresh-AllTargetDropdowns
    Update-AllTabView
    Invoke-CompilePrompts
}

function New-CharacterTabRecord($CharModel) {
    $tab = New-Object System.Windows.Controls.TabItem

    $hdrText = New-Object System.Windows.Controls.TextBlock
    $hdrText.Text = $CharModel.Name
    $hdrText.Padding = "4,1"
    $tab.Header = $hdrText

    $scroll = New-Object System.Windows.Controls.ScrollViewer
    $scroll.VerticalScrollBarVisibility = "Auto"
    $scroll.Padding = "12"

    $root = New-Object System.Windows.Controls.StackPanel

    # Top controls row: Rename, Gender, Position, Target, Save/Load Character
    $ctrlCard = New-Object System.Windows.Controls.Border
    $ctrlCard.Background = $script:Brushes.BgCard
    $ctrlCard.BorderBrush = $script:Brushes.BorderSub
    $ctrlCard.BorderThickness = "1"
    $ctrlCard.CornerRadius = "6"
    $ctrlCard.Padding = "10"
    $ctrlCard.Margin = "0,0,0,10"

    $ctrlWrap = New-Object System.Windows.Controls.WrapPanel
    $ctrlWrap.Orientation = "Horizontal"

    $btnRename = New-SmallButton -Text "Rename Tab" -BgHex "#342E54" -Height 26
    $btnRename.Margin = "0,0,12,4"

    # Gender
    $lblGen = New-Object System.Windows.Controls.TextBlock
    $lblGen.Text = "Subject:"
    $lblGen.Foreground = $script:Brushes.TextMuted
    $lblGen.VerticalAlignment = "Center"
    $lblGen.Margin = "0,0,5,4"

    $cbGen = New-Object System.Windows.Controls.ComboBox
    $cbGen.Width = 85
    $cbGen.Height = 26
    $cbGen.Margin = "0,0,12,4"
    foreach ($g in @("girl", "boy", "other", "none")) { [void]$cbGen.Items.Add($g) }
    $cbGen.SelectedItem = $CharModel.Gender

    # Position
    $lblPos = New-Object System.Windows.Controls.TextBlock
    $lblPos.Text = "Position:"
    $lblPos.Foreground = $script:Brushes.TextMuted
    $lblPos.VerticalAlignment = "Center"
    $lblPos.Margin = "0,0,5,4"

    $cbPos = New-Object System.Windows.Controls.ComboBox
    $cbPos.Width = 175
    $cbPos.Height = 26
    $cbPos.Margin = "0,0,12,4"
    foreach ($p in $script:PositionOptions) { [void]$cbPos.Items.Add($p) }
    $cbPos.SelectedItem = $CharModel.Position

    # Target Character
    $lblTgt = New-Object System.Windows.Controls.TextBlock
    $lblTgt.Text = "Target:"
    $lblTgt.Foreground = $script:Brushes.TextMuted
    $lblTgt.VerticalAlignment = "Center"
    $lblTgt.Margin = "0,0,5,4"

    $cbTgt = New-Object System.Windows.Controls.ComboBox
    $cbTgt.Width = 140
    $cbTgt.Height = 26
    $cbTgt.Margin = "0,0,16,4"
    $cbTgt.DisplayMemberPath = "Display"

    # Save / Load Character overarching buttons
    $btnSaveChar = New-SmallButton -Text "Save Character" -BgHex "#2A3648" -Height 26
    $btnLoadChar = New-SmallButton -Text "Load Character" -BgHex "#2A3648" -Height 26
    $btnSaveChar.Margin = "0,0,6,4"
    $btnLoadChar.Margin = "0,0,0,4"

    foreach ($el in @($btnRename, $lblGen, $cbGen, $lblPos, $cbPos, $lblTgt, $cbTgt, $btnSaveChar, $btnLoadChar)) {
        [void]$ctrlWrap.Children.Add($el)
    }
    $ctrlCard.Child = $ctrlWrap
    [void]$root.Children.Add($ctrlCard)

    # 6 Dedicated Tag Boxes
    $boxChar   = New-TagBoxControl -Title "Character"         -Placeholder "e.g., asahina_mikuru, original character..."             -Categories @(4) -DefaultCategory 4 -TagList $CharModel.Character -SaveSubfolder "Characters\Character"
    $boxSeries = New-TagBoxControl -Title "Series / Copyright" -Placeholder "e.g., suzumiya haruhi no yuuutsu, original..."            -Categories @(3) -DefaultCategory 3 -TagList $CharModel.Series    -SaveSubfolder "Characters\Series"
    $boxBody   = New-TagBoxControl -Title "Body"              -Placeholder "e.g., petite, tall, curvy, pale skin, wings, tail..."      -Categories @(0) -DefaultCategory 0 -TagList $CharModel.Body      -SaveSubfolder "Characters\Body"
    $boxHair   = New-TagBoxControl -Title "Hair"              -Placeholder "e.g., long hair, twin tails, blonde hair, blunt bangs..."  -Categories @(0) -DefaultCategory 0 -TagList $CharModel.Hair      -SaveSubfolder "Characters\Hair"
    $boxFace   = New-TagBoxControl -Title "Face"              -Placeholder "e.g., red eyes, sharp teeth, blush, freckles, eyelashes..." -Categories @(0) -DefaultCategory 0 -TagList $CharModel.Face      -SaveSubfolder "Characters\Face"
    $boxOutfit = New-TagBoxControl -Title "Outfit"            -Placeholder "e.g., black lace bra, garter belt, thighhighs, collar..."  -Categories @(0) -DefaultCategory 0 -TagList $CharModel.Outfit    -SaveSubfolder "Characters\Outfit"

    foreach ($b in @($boxChar, $boxSeries, $boxBody, $boxHair, $boxFace, $boxOutfit)) {
        [void]$root.Children.Add($b.Card)
    }

    $scroll.Content = $root
    $tab.Content = $scroll

    # Composition mirrored sub-tab for Pose & Expression
    $compSubTab = New-Object System.Windows.Controls.TabItem
    $compSubTab.Header = $CharModel.Name
    $compSubSp = New-Object System.Windows.Controls.StackPanel
    $compSubSp.Margin = "8"

    $boxPose = New-TagBoxControl -Title "Pose"       -Placeholder "e.g., arched back, arms behind head, kneeling, looking back..." -Categories @(0) -DefaultCategory 0 -TagList $CharModel.Pose       -SaveSubfolder "Composition\Pose"
    $boxExpr = New-TagBoxControl -Title "Expression" -Placeholder "e.g., smug, parted lips, heavy blush, half-closed eyes..."      -Categories @(0) -DefaultCategory 0 -TagList $CharModel.Expression -SaveSubfolder "Composition\Expression"
    [void]$compSubSp.Children.Add($boxPose.Card)
    [void]$compSubSp.Children.Add($boxExpr.Card)
    $compSubTab.Content = $compSubSp

    $record = [PSCustomObject]@{
        Model         = $CharModel
        TabItem       = $tab
        TabHeaderText = $hdrText
        CompSubTab    = $compSubTab
        GenderCombo   = $cbGen
        PosCombo      = $cbPos
        TargetCombo   = $cbTgt
        Boxes         = @{
            Character  = $boxChar
            Series     = $boxSeries
            Body       = $boxBody
            Hair       = $boxHair
            Face       = $boxFace
            Outfit     = $boxOutfit
            Pose       = $boxPose
            Expression = $boxExpr
        }
    }

    # Wire events
    $hdrText.Tag = $record
    $hdrText.Add_MouseLeftButtonDown({
        param($sender, $e)
        if ($e.ClickCount -eq 2) {
            Rename-CharacterTab $sender.Tag
            $e.Handled = $true
        }
    })

    $btnRename.Tag = $record
    $btnRename.Add_Click({ param($sender, $e); Rename-CharacterTab $sender.Tag })

    $cbGen.Tag = $record
    $cbGen.Add_SelectionChanged({
        param($sender, $e)
        if ($null -eq $sender.SelectedItem) { return }
        $sender.Tag.Model.Gender = [string]$sender.SelectedItem
        Invoke-CompilePrompts
    })

    $cbPos.Tag = $record
    $cbPos.Add_SelectionChanged({
        param($sender, $e)
        if ($null -eq $sender.SelectedItem) { return }
        $rec = $sender.Tag
        $rec.Model.Position = [string]$sender.SelectedItem
        $needsTarget = ($script:State.Characters.Count -gt 1 -and $script:RelationalPositions.Contains($rec.Model.Position))
        $rec.TargetCombo.IsEnabled = $needsTarget
        if (-not $needsTarget) {
            $rec.Model.TargetCharId = ""
            if ($rec.TargetCombo.Items.Count -gt 0) { $rec.TargetCombo.SelectedIndex = 0 }
        }
        Invoke-CompilePrompts
    })

    $cbTgt.Tag = @{ Record = $record; Suppress = $false }
    $cbTgt.Add_SelectionChanged({
        param($sender, $e)
        if ($sender.Tag.Suppress -or $null -eq $sender.SelectedItem) { return }
        $sender.Tag.Record.Model.TargetCharId = [string]$sender.SelectedItem.Id
        Invoke-CompilePrompts
    })

    $btnSaveChar.Tag = $record
    $btnSaveChar.Add_Click({
        param($sender, $e)
        $m = $sender.Tag.Model
        $data = [ordered]@{
            Type      = "Character"
            Name      = $m.Name
            Gender    = $m.Gender
            Position  = $m.Position
            Character = (Convert-TagListToRaw $m.Character)
            Series    = (Convert-TagListToRaw $m.Series)
            Body      = (Convert-TagListToRaw $m.Body)
            Hair      = (Convert-TagListToRaw $m.Hair)
            Face      = (Convert-TagListToRaw $m.Face)
            Outfit    = (Convert-TagListToRaw $m.Outfit)
        }
        Show-SaveJsonDialog -SubFolder "Characters" -DefaultName ($m.Name -replace '[^a-zA-Z0-9_\-]', '_') -DataObject $data
    })

    $btnLoadChar.Tag = $record
    $btnLoadChar.Add_Click({
        param($sender, $e)
        $rec = $sender.Tag
        $loaded = Show-LoadJsonDialog -SubFolder "Characters"
        if ($null -eq $loaded) { return }

        $m = $rec.Model
        if ($loaded.Name)     { $m.Name = [string]$loaded.Name; $rec.TabHeaderText.Text = $m.Name; $rec.CompSubTab.Header = $m.Name }
        if ($loaded.Gender)   { $m.Gender = [string]$loaded.Gender; $rec.GenderCombo.SelectedItem = $m.Gender }
        if ($loaded.Position -and ($script:PositionOptions -contains $loaded.Position)) {
            $m.Position = [string]$loaded.Position
            $rec.PosCombo.SelectedItem = $m.Position
        }
        Load-RawIntoTagList -RawItems $loaded.Character -TargetList $m.Character
        Load-RawIntoTagList -RawItems $loaded.Series    -TargetList $m.Series
        Load-RawIntoTagList -RawItems $loaded.Body      -TargetList $m.Body
        Load-RawIntoTagList -RawItems $loaded.Hair      -TargetList $m.Hair
        Load-RawIntoTagList -RawItems $loaded.Face      -TargetList $m.Face
        Load-RawIntoTagList -RawItems $loaded.Outfit    -TargetList $m.Outfit

        foreach ($k in @("Character", "Series", "Body", "Hair", "Face", "Outfit")) { & $rec.Boxes[$k].RefreshChips $rec.Boxes[$k] }
        Refresh-AllTargetDropdowns
        Update-AllTabView
        Invoke-CompilePrompts
    })

    return $record
}

function Character-HasContent($CharModel) {
    foreach ($l in @($CharModel.Character, $CharModel.Series, $CharModel.Body, $CharModel.Hair, $CharModel.Face, $CharModel.Outfit, $CharModel.Pose, $CharModel.Expression)) {
        if ($l.Count -gt 0) { return $true }
    }
    return $false
}

function Sync-CharacterTabCount([int]$DesiredCount) {
    if ($DesiredCount -lt 1) { $DesiredCount = 1 }
    if ($DesiredCount -gt 12) { $DesiredCount = 12 }

    # Confirm before removing populated tabs
    if ($DesiredCount -lt $script:State.Characters.Count) {
        $hasData = $false
        for ($i = $DesiredCount; $i -lt $script:State.Characters.Count; $i++) {
            if (Character-HasContent $script:State.Characters[$i]) { $hasData = $true; break }
        }
        if ($hasData) {
            $ans = [System.Windows.MessageBox]::Show(
                "One or more Character tabs being removed contain tags. Are you sure you want to delete them?",
                "Confirm Character Tab Removal",
                "YesNo",
                "Warning"
            )
            if ($ans -ne "Yes") {
                $script:CharCountText.Text = $script:State.Characters.Count.ToString()
                return
            }
        }
    }

    # Add tabs if needed
    while ($script:State.Characters.Count -lt $DesiredCount) {
        $idx = $script:State.Characters.Count + 1
        $m = New-CharacterModel -Index $idx
        [void]$script:State.Characters.Add($m)
        $rec = New-CharacterTabRecord $m
        [void]$script:CharTabRecords.Add($rec)

        # Insert right before Composition tab
        $compIdx = $script:PosSubTabs.Items.IndexOf($script:CompositionTabItem)
        $script:PosSubTabs.Items.Insert($compIdx, $rec.TabItem)
        [void]$script:CompSubTabPanel.Items.Add($rec.CompSubTab)
    }

    # Remove tabs if needed
    while ($script:State.Characters.Count -gt $DesiredCount) {
        $lastIdx = $script:State.Characters.Count - 1
        $rec = $script:CharTabRecords[$lastIdx]
        $removedId = $rec.Model.Id

        # Clear selection if it lived inside removed tab
        if ($null -ne $script:SelectedBoxObj) {
            foreach ($b in $rec.Boxes.Values) {
                if ($script:SelectedBoxObj -eq $b) {
                    $script:SelectedChip = $null
                    $script:SelectedBoxObj = $null
                    Update-WeightBarUI
                }
                $script:TagBoxRegistry.Remove($b)
            }
        }

        $script:PosSubTabs.Items.Remove($rec.TabItem)
        $script:CompSubTabPanel.Items.Remove($rec.CompSubTab)
        $script:CharTabRecords.RemoveAt($lastIdx)
        $script:State.Characters.RemoveAt($lastIdx)

        # Reset any remaining character pointing at removedId
        foreach ($rem in $script:State.Characters) {
            if ($rem.TargetCharId -eq $removedId) { $rem.TargetCharId = "" }
        }
    }

    $script:CharCountText.Text = $script:State.Characters.Count.ToString()
    Refresh-AllTargetDropdowns
    Update-AllTabView
    Invoke-CompilePrompts
}

function Update-AllTabView {
    if ($null -eq $script:AllTabStack) { return }
    $script:AllTabStack.Children.Clear()

    $AddSummarySection = {
        param([string]$SectionTitle, $BoxObj)
        $border = New-Object System.Windows.Controls.Border
        $border.Background = $script:Brushes.BgCard
        $border.BorderBrush = $script:Brushes.BorderSub
        $border.BorderThickness = "1"
        $border.CornerRadius = "5"
        $border.Padding = "8,6"
        $border.Margin = "0,0,0,7"

        $sp = New-Object System.Windows.Controls.StackPanel
        $hdr = New-Object System.Windows.Controls.TextBlock
        $hdr.Text = $SectionTitle
        $hdr.Foreground = $script:Brushes.TextMuted
        $hdr.FontWeight = "SemiBold"
        $hdr.FontSize = 11.5
        $hdr.Margin = "0,0,0,4"
        [void]$sp.Children.Add($hdr)

        $wp = New-Object System.Windows.Controls.WrapPanel
        if ($BoxObj.TagList.Count -eq 0) {
            $empty = New-Object System.Windows.Controls.TextBlock
            $empty.Text = "(empty)"
            $empty.Foreground = $script:Brushes.TextGhost
            $empty.FontStyle = "Italic"
            $empty.FontSize = 11.5
            [void]$wp.Children.Add($empty)
        } else {
            $counts = @{}
            foreach ($c in $BoxObj.TagList) {
                $k = Normalize-TagKey $c.Text
                if ($counts.ContainsKey($k)) { $counts[$k]++ } else { $counts[$k] = 1 }
            }
            foreach ($c in $BoxObj.TagList) {
                $k = Normalize-TagKey $c.Text
                $isDup = ($counts[$k] -gt 1)
                $isSel = ($script:SelectedChip -eq $c)
                $isW   = ([Math]::Abs($c.Weight - 1.0) -gt 0.001)

                $btn = New-Object System.Windows.Controls.Button
                $lbl = $c.Text
                if ($isW) { $lbl = "$lbl [$($c.Weight.ToString('0.00', $script:InvCulture))]" }
                $btn.Content = $lbl
                $btn.Padding = "7,2"
                $btn.Margin = "0,0,5,5"
                $btn.FontSize = 11.5
                $btn.Cursor = "Hand"
                $btn.BorderThickness = if ($isSel) { "2" } else { "1" }
                $btn.Background = if ($isSel) { $script:Brushes.BgChipSel } else { $script:Brushes.BgChip }
                $btn.Foreground = if ($isDup) { $script:Brushes.TextDup } else { $script:Brushes.TextMain }
                $btn.BorderBrush = if ($isSel) { $script:Brushes.BorderAcc } elseif ($isDup) { $script:Brushes.BorderDup } elseif ($isW) { $script:Brushes.BorderWarn } else { $script:Brushes.BorderSub }
                $btn.Tag = @{ Chip = $c; BoxObj = $BoxObj }
                $btn.Add_Click({ param($s, $e); Set-SelectedChip -Chip $s.Tag.Chip -BoxObj $s.Tag.BoxObj })
                [void]$wp.Children.Add($btn)
            }
        }
        [void]$sp.Children.Add($wp)
        $border.Child = $sp
        [void]$script:AllTabStack.Children.Add($border)
    }

    & $AddSummarySection "1. Quality / Score / Year / Safety" $script:MetaBoxes.Quality
    & $AddSummarySection "2. Meta Tags"                       $script:MetaBoxes.MetaTags

    foreach ($rec in $script:CharTabRecords) {
        $n = $rec.Model.Name
        $posInfo = if ($rec.Model.Position -ne "none") { "  [Pos: $(Get-PositionPhrase $rec.Model)]" } else { "" }
        & $AddSummarySection "$n — Character$posInfo" $rec.Boxes.Character
        & $AddSummarySection "$n — Series"            $rec.Boxes.Series
    }

    & $AddSummarySection "Artists (@)" $script:MetaBoxes.Artists

    foreach ($rec in $script:CharTabRecords) {
        $n = $rec.Model.Name
        & $AddSummarySection "$n — Body"       $rec.Boxes.Body
        & $AddSummarySection "$n — Hair"       $rec.Boxes.Hair
        & $AddSummarySection "$n — Face"       $rec.Boxes.Face
        & $AddSummarySection "$n — Outfit"     $rec.Boxes.Outfit
        & $AddSummarySection "$n — Pose"       $rec.Boxes.Pose
        & $AddSummarySection "$n — Expression" $rec.Boxes.Expression
    }

    & $AddSummarySection "Framing / Camera"       $script:CompBoxes.Framing
    & $AddSummarySection "Background / Lighting"  $script:CompBoxes.Background
}

function Save-CustomTagsCsv {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("tag_name,category_id,post_count,is_ambiguous")
    foreach ($item in $script:CustomTagItems) {
        $nameEsc = $item.Name
        if ($nameEsc -match '[,"]') { $nameEsc = '"' + ($nameEsc -replace '"', '""') + '"' }
        $amb = if ($item.Ambiguous) { "1" } else { "0" }
        [void]$sb.AppendLine("$nameEsc,$($item.Category),$($item.Count),$amb")
    }
    [System.IO.File]::WriteAllText($script:CustomCsv, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
    $script:TagEngine.ReloadCustom($script:CustomCsv)
    if ($null -ne $script:StatusText) {
        $script:StatusText.Text = "Loaded $($script:TagEngine.TotalStockCount.ToString('N0')) stock + $($script:TagEngine.TotalCustomCount) custom tags"
    }
}

# ==============================================================================
# 8. STARTUP SPLASH & ARCHIVE LOAD
# ==============================================================================
$script:HasTagArchive = (Test-Path $script:JsonlPath) -or (Test-Path $script:CachePath)

$splash = New-Object System.Windows.Window
$splash.Title = "Prompt Designer"
$splash.Width = 680
$splash.Height = 380
$splash.WindowStartupLocation = "CenterScreen"
$splash.WindowStyle = "None"
$splash.ResizeMode = "NoResize"
$splash.Topmost = $true
$splash.Background = Get-Brush "#14141B"
$splash.BorderBrush = Get-Brush "#7C5CFF"
$splash.BorderThickness = "1"

$splashGrid = New-Object System.Windows.Controls.Grid
$colLeft = New-Object System.Windows.Controls.ColumnDefinition
$colLeft.Width = "270"
$colRight = New-Object System.Windows.Controls.ColumnDefinition
$colRight.Width = "*"
[void]$splashGrid.ColumnDefinitions.Add($colLeft)
[void]$splashGrid.ColumnDefinitions.Add($colRight)

# --- LEFT PANEL (Info, Badge, Status, Progress) ---
$leftBorder = New-Object System.Windows.Controls.Border
$leftBorder.Background = Get-Brush "#14141B"
$leftBorder.Padding = "24,24,20,20"
[System.Windows.Controls.Grid]::SetColumn($leftBorder, 0)

$leftDock = New-Object System.Windows.Controls.DockPanel

# Bottom: Progress bar + status message
$bottomStack = New-Object System.Windows.Controls.StackPanel
[System.Windows.Controls.DockPanel]::SetDock($bottomStack, "Bottom")

$sMsg = New-Object System.Windows.Controls.TextBlock
$sMsg.Text = if (Test-Path $script:CachePath) { "Loading cached Gelbooru tag index..." } elseif (Test-Path $script:JsonlPath) { "First launch: building local tag cache..." } else { "Starting in barebones mode (no tag archive)..." }
$sMsg.FontSize = 11
$sMsg.Foreground = Get-Brush "#A1A1B5"
$sMsg.TextTrimming = "CharacterEllipsis"
$sMsg.Margin = "0,0,0,6"
[void]$bottomStack.Children.Add($sMsg)

$sBar = New-Object System.Windows.Controls.ProgressBar
$sBar.Height = 4
$sBar.Minimum = 0
$sBar.Maximum = 100
$sBar.Value = 35
$sBar.Background = Get-Brush "#262634"
$rainbowBrush = New-Object System.Windows.Media.LinearGradientBrush
$rainbowBrush.StartPoint = New-Object System.Windows.Point(0, 0)
$rainbowBrush.EndPoint   = New-Object System.Windows.Point(1, 0)
[void]$rainbowBrush.GradientStops.Add((New-Object System.Windows.Media.GradientStop([System.Windows.Media.ColorConverter]::ConvertFromString("#FF3B30"), 0.00)))
[void]$rainbowBrush.GradientStops.Add((New-Object System.Windows.Media.GradientStop([System.Windows.Media.ColorConverter]::ConvertFromString("#FF9500"), 0.17)))
[void]$rainbowBrush.GradientStops.Add((New-Object System.Windows.Media.GradientStop([System.Windows.Media.ColorConverter]::ConvertFromString("#FFCC00"), 0.34)))
[void]$rainbowBrush.GradientStops.Add((New-Object System.Windows.Media.GradientStop([System.Windows.Media.ColorConverter]::ConvertFromString("#34C759"), 0.51)))
[void]$rainbowBrush.GradientStops.Add((New-Object System.Windows.Media.GradientStop([System.Windows.Media.ColorConverter]::ConvertFromString("#00C7BE"), 0.68)))
[void]$rainbowBrush.GradientStops.Add((New-Object System.Windows.Media.GradientStop([System.Windows.Media.ColorConverter]::ConvertFromString("#007AFF"), 0.84)))
[void]$rainbowBrush.GradientStops.Add((New-Object System.Windows.Media.GradientStop([System.Windows.Media.ColorConverter]::ConvertFromString("#AF52DE"), 1.00)))
$sBar.Foreground = $rainbowBrush
$sBar.BorderThickness = "0"
[void]$bottomStack.Children.Add($sBar)



[void]$leftDock.Children.Add($bottomStack)

# Top: App Icon + Title + Component Specs
$topStack = New-Object System.Windows.Controls.StackPanel

$iconCandidates = @(
    (Join-Path $script:RootDir "app.ico"),
    (Join-Path $script:RootDir "icon.ico"),
    (Join-Path $script:RootDir "PromptDesigner.ico"),
    (Join-Path $script:RootDir "Assets\app.ico"),
    (Join-Path $script:RootDir "Assets\icon.ico"),
    (Join-Path $script:RootDir "Core\app.ico"),
    (Join-Path $script:RootDir "Core\icon.ico"),
    (Join-Path $script:RootDir "icon.png"),
    (Join-Path $script:RootDir "logo.png"),
    (Join-Path $script:RootDir "Assets\icon.png"),
    (Join-Path $script:RootDir "Assets\logo.png")
)
$appIconPath = $iconCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $appIconPath) {
    $foundIco = Get-ChildItem -Path $script:RootDir -Filter "*.ico" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($foundIco) { $appIconPath = $foundIco.FullName }
}

if ($appIconPath) {
    $iconUri = New-Object System.Uri($appIconPath)
    $iconDecoder = [System.Windows.Media.Imaging.BitmapDecoder]::Create(
        $iconUri,
        [System.Windows.Media.Imaging.BitmapCreateOptions]::None,
        [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
    )
    $bestFrame = $iconDecoder.Frames | Sort-Object PixelWidth -Descending | Select-Object -First 1

    $iconImg = New-Object System.Windows.Controls.Image
    $iconImg.Source = $bestFrame
    $iconImg.Width = 48
    $iconImg.Height = 48
    $iconImg.HorizontalAlignment = "Left"
    $iconImg.Margin = "0,0,0,16"
    [System.Windows.Media.RenderOptions]::SetBitmapScalingMode($iconImg, "HighQuality")
    [void]$topStack.Children.Add($iconImg)
}
$sTitle = New-Object System.Windows.Controls.TextBlock
$sTitle.Text = "Prompt Designer"
$sTitle.FontSize = 22
$sTitle.FontWeight = "Bold"
$sTitle.Foreground = Get-Brush "#F4F4F8"
[void]$topStack.Children.Add($sTitle)

$sSub = New-Object System.Windows.Controls.TextBlock
$sSub.Text = "Version 1.0  •  Anima / Gelbooru"
$sSub.FontSize = 11.5
$sSub.Foreground = Get-Brush "#8B8BA3"
$sSub.Margin = "0,2,0,18"
[void]$topStack.Children.Add($sSub)

[void]$leftDock.Children.Add($topStack)
$leftBorder.Child = $leftDock
[void]$splashGrid.Children.Add($leftBorder)

# --- RIGHT PANEL (Custom Image or Built-in Gradient Graphic) ---
$rightBorder = New-Object System.Windows.Controls.Border
$rightBorder.ClipToBounds = $true
[System.Windows.Controls.Grid]::SetColumn($rightBorder, 1)

$splashImgCandidates = @(
    (Join-Path $script:RootDir "splash.png"),
    (Join-Path $script:RootDir "splash.jpg"),
    (Join-Path $script:RootDir "Assets\splash.png"),
    (Join-Path $script:RootDir "Assets\splash.jpg"),
    (Join-Path $script:RootDir "Core\splash.png"),
    (Join-Path $script:RootDir "Core\splash.jpg")
)
$splashImgPath = $splashImgCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1

if ($splashImgPath) {
    $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
    $bmp.BeginInit()
    $bmp.UriSource = New-Object System.Uri($splashImgPath)
    $bmp.CacheOption = "OnLoad"
    $bmp.EndInit()

    $imgCtrl = New-Object System.Windows.Controls.Image
    $imgCtrl.Source = $bmp
    $imgCtrl.Stretch = "UniformToFill"
    $rightBorder.Child = $imgCtrl
} else {
    $artGrid = New-Object System.Windows.Controls.Grid
    $grad = New-Object System.Windows.Media.LinearGradientBrush
    $grad.StartPoint = New-Object System.Windows.Point(0, 0)
    $grad.EndPoint   = New-Object System.Windows.Point(1, 1)
    [void]$grad.GradientStops.Add((New-Object System.Windows.Media.GradientStop([System.Windows.Media.ColorConverter]::ConvertFromString("#2B1B5E"), 0.0)))
    [void]$grad.GradientStops.Add((New-Object System.Windows.Media.GradientStop([System.Windows.Media.ColorConverter]::ConvertFromString("#5B21B6"), 0.45)))
    [void]$grad.GradientStops.Add((New-Object System.Windows.Media.GradientStop([System.Windows.Media.ColorConverter]::ConvertFromString("#0F172A"), 1.0)))
    $artGrid.Background = $grad

    

    $artCaption = New-Object System.Windows.Controls.TextBlock
    $artCaption.Text = "Drop splash.png into PromptDesigner\"
    $artCaption.FontSize = 10.5
    $artCaption.Foreground = Get-Brush "#66FFFFFF"
    $artCaption.HorizontalAlignment = "Right"
    $artCaption.VerticalAlignment = "Top"
    $artCaption.Margin = "0,14,16,0"
    [void]$artGrid.Children.Add($artCaption)

    $rightBorder.Child = $artGrid
}

[void]$splashGrid.Children.Add($rightBorder)
$splash.Content = $splashGrid
$splash.Show()

# Force splash to paint before synchronous C# load
$splash.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Render)

try {
    if ($script:HasTagArchive) { $script:TagEngine.Load($script:JsonlPath, $script:CustomCsv, $script:CachePath) }
    $sBar.Value = 100
    $sMsg.Text = "Launching workspace..."
    $splash.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Render)
    Start-Sleep -Milliseconds 180
} catch {
    $splash.Close()
    [System.Windows.MessageBox]::Show(
        "Failed to load tag archive:`r`n$($_.Exception.Message)",
        "Prompt Designer - Archive Error",
        "OK",
        "Error"
    ) | Out-Null
    exit 1
}
$splash.Close()
# ==============================================================================
# 9. MAIN WINDOW XAML SHELL & LAYOUT CONSTRUCTION
# ==============================================================================
[xml]$MainXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Anima Prompt Designer"
        Width="1320" Height="880" MinWidth="980" MinHeight="680"
        WindowStartupLocation="CenterScreen"
        Background="#121216" Foreground="#ECECF4">
    <Window.Resources>
        <Style TargetType="TabControl">
            <Setter Property="Background" Value="#121216"/>
            <Setter Property="BorderBrush" Value="#323242"/>
            <Setter Property="BorderThickness" Value="0,1,0,0"/>
        </Style>
        <Style TargetType="TabItem">
            <Setter Property="Foreground" Value="#A0A0B8"/>
            <Setter Property="Background" Value="#1B1B22"/>
            <Setter Property="Padding" Value="12,6"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="TabItem">
                        <Border Name="Bd" Background="{TemplateBinding Background}" BorderBrush="#323242" BorderThickness="1,1,1,0" CornerRadius="4,4,0,0" Margin="0,0,3,0" Padding="{TemplateBinding Padding}">
                            <ContentPresenter ContentSource="Header" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsSelected" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#2A2442"/>
                                <Setter TargetName="Bd" Property="BorderBrush" Value="#7C5CFF"/>
                                <Setter Property="Foreground" Value="#FFFFFF"/>
                                <Setter Property="FontWeight" Value="SemiBold"/>
                            </Trigger>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#242430"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="ComboBox">
            <Setter Property="Foreground" Value="#111111"/>
            <Setter Property="Background" Value="#E8E8F0"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
        </Style>
        <Style TargetType="CheckBox">
            <Setter Property="Foreground" Value="#ECECF4"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
            <Setter Property="FontSize" Value="12"/>
        </Style>
        <Style TargetType="Button">
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="3" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" RecognizesAccessKey="False"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="Opacity" Value="0.88"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="Bd" Property="Opacity" Value="0.72"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="Bd" Property="Opacity" Value="0.35"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <Grid>
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- TOP PERSISTENT BAR -->
        <Border Grid.Row="0" Background="#181820" BorderBrush="#323242" BorderThickness="0,0,0,1" Padding="12,8">
            <DockPanel LastChildFill="False">
                <StackPanel Orientation="Horizontal" DockPanel.Dock="Left" VerticalAlignment="Center">
                    <TextBlock Text="ANIMA PROMPT DESIGNER" FontWeight="Bold" FontSize="14" Foreground="#7C5CFF" VerticalAlignment="Center" Margin="0,0,18,0"/>
                    <TextBlock Text="Characters:" Foreground="#A0A0B8" VerticalAlignment="Center" Margin="0,0,6,0"/>
                    <Button Name="BtnCharMinus" Content="-" Width="26" Height="26" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#323242" Cursor="Hand"/>
                    <TextBox Name="TxtCharCount" Text="1" Width="36" Height="26" Margin="4,0" TextAlignment="Center" VerticalContentAlignment="Center" Background="#23232D" Foreground="#ECECF4" BorderBrush="#323242" CaretBrush="#ECECF4"/>
                    <Button Name="BtnCharPlus" Content="+" Width="26" Height="26" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#323242" Cursor="Hand"/>

                    <CheckBox Name="ChkAutoSolo" Content="Auto 'solo' (1 char)" IsChecked="True" Margin="16,0,0,0"/>
                    <CheckBox Name="ChkIncludeDep" Content="Include Deprecated Tags (Cat 6)" Margin="16,0,0,0"/>
                    <CheckBox Name="ChkLoadSample" Content="Load Sample on Launch" Margin="16,0,0,0"/>
                </StackPanel>

                <TextBlock Name="TxtStatus" DockPanel.Dock="Right" Foreground="#8888A0" FontSize="11.5" VerticalAlignment="Center"/>
            </DockPanel>
        </Border>

        <!-- MAIN WORKSPACE: TABS (LEFT) + COMPILED PROMPTS SIDEBAR (RIGHT) -->
        <Grid Grid.Row="1" Margin="8,8,8,4">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="380" MinWidth="260"/>
            </Grid.ColumnDefinitions>

            <!-- PARENT TABS: POSITIVE & NEGATIVE -->
            <TabControl Name="ParentTabControl" Grid.Column="0">
                <!-- POSITIVE PARENT TAB -->
                <TabItem Header="POSITIVE PROMPT">
                    <TabControl Name="PositiveSubTabs" Margin="0,6,0,0"/>
                </TabItem>

                <!-- NEGATIVE PARENT TAB -->
                <TabItem Header="NEGATIVE PROMPT">
                    <ScrollViewer VerticalScrollBarVisibility="Auto" Padding="12">
                        <StackPanel Name="NegativeRootStack"/>
                    </ScrollViewer>
                </TabItem>
            </TabControl>

            <GridSplitter Grid.Column="1" Width="6" HorizontalAlignment="Center" VerticalAlignment="Stretch" Background="Transparent" Cursor="SizeWE"/>

            <!-- RIGHT SIDEBAR: COMPILED POSITIVE & NEGATIVE PROMPTS -->
            <Grid Grid.Column="2">
                <Grid.RowDefinitions>
                    <RowDefinition Height="2*"/>
                    <RowDefinition Height="8"/>
                    <RowDefinition Height="*"/>
                </Grid.RowDefinitions>

                <!-- POSITIVE COMPILED OUTPUT -->
                <Border Grid.Row="0" Background="#181820" BorderBrush="#323242" BorderThickness="1" CornerRadius="6" Padding="10">
                    <Grid>
                        <Grid.RowDefinitions>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="*"/>
                            <RowDefinition Height="Auto"/>
                        </Grid.RowDefinitions>

                        <TextBlock Grid.Row="0" Text="Compiled Positive Prompt" FontWeight="SemiBold" Foreground="#7C5CFF" Margin="0,0,0,6"/>

                        <StackPanel Grid.Row="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="0,0,0,8">
                            <TextBlock Text="Subject Count Override:" Foreground="#A0A0B8" VerticalAlignment="Center" Margin="0,0,6,0" FontSize="11.5"/>
                            <Grid Name="ManualSubjHost" Width="170"/>
                        </StackPanel>

                        <TextBox Name="TxtPosOutput" Grid.Row="2" IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" Background="#121216" Foreground="#ECECF4" BorderBrush="#323242" Padding="7,5" FontFamily="Consolas" FontSize="12"/>

                        <StackPanel Grid.Row="3" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,8,0,0">
                            <Button Name="BtnCopyPos" Content="Copy Positive" Height="26" Padding="12,2" Margin="0,0,6,0" Background="#7C5CFF" Foreground="#FFFFFF" BorderThickness="0" Cursor="Hand" FontWeight="SemiBold"/>
                            <Button Name="BtnExportPos" Content="Export (.txt)" Height="26" Padding="10,2" Background="#2A3648" Foreground="#ECECF4" BorderBrush="#323242" Cursor="Hand"/>
                        </StackPanel>
                    </Grid>
                </Border>

                <!-- NEGATIVE COMPILED OUTPUT -->
                <Border Grid.Row="2" Background="#181820" BorderBrush="#323242" BorderThickness="1" CornerRadius="6" Padding="10">
                    <Grid>
                        <Grid.RowDefinitions>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="*"/>
                            <RowDefinition Height="Auto"/>
                        </Grid.RowDefinitions>

                        <TextBlock Grid.Row="0" Text="Compiled Negative Prompt" FontWeight="SemiBold" Foreground="#FF6B6B" Margin="0,0,0,6"/>

                        <TextBox Name="TxtNegOutput" Grid.Row="1" IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" Background="#121216" Foreground="#ECECF4" BorderBrush="#323242" Padding="7,5" FontFamily="Consolas" FontSize="12"/>

                        <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,8,0,0">
                            <Button Name="BtnCopyNeg" Content="Copy Negative" Height="26" Padding="12,2" Margin="0,0,6,0" Background="#B83B3B" Foreground="#FFFFFF" BorderThickness="0" Cursor="Hand" FontWeight="SemiBold"/>
                            <Button Name="BtnExportNeg" Content="Export (.txt)" Height="26" Padding="10,2" Background="#2A3648" Foreground="#ECECF4" BorderBrush="#323242" Cursor="Hand"/>
                        </StackPanel>
                    </Grid>
                </Border>
            </Grid>
        </Grid>

        <!-- SHARED PERSISTENT BOTTOM WEIGHT BAR -->
        <Border Grid.Row="2" Background="#1B1B24" BorderBrush="#7C5CFF" BorderThickness="0,1,0,0" Padding="12,8">
            <DockPanel LastChildFill="False">
                <TextBlock Name="WbLabel" DockPanel.Dock="Left" Text="No tag selected — click any tag chip to adjust weight or reorder" Foreground="#ECECF4" FontWeight="SemiBold" VerticalAlignment="Center" MinWidth="260" MaxWidth="360" TextTrimming="CharacterEllipsis" Margin="0,0,12,0"/>

                <StackPanel Orientation="Horizontal" DockPanel.Dock="Left" VerticalAlignment="Center">
                    <Button Name="WbBtnMinus" Content="-" Width="26" Height="26" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#323242" Cursor="Hand"/>
                    <Slider Name="WbSlider" Width="170" Minimum="0.50" Maximum="1.50" Value="1.00" TickFrequency="0.05" IsSnapToTickEnabled="True" VerticalAlignment="Center" Margin="8,0"/>
                    <Button Name="WbBtnPlus" Content="+" Width="26" Height="26" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#323242" Cursor="Hand"/>
                    <TextBox Name="WbManualBox" Width="56" Height="26" Margin="8,0,6,0" TextAlignment="Center" VerticalContentAlignment="Center" Background="#23232D" Foreground="#ECECF4" BorderBrush="#323242" CaretBrush="#ECECF4" ToolTip="Type any custom weight (e.g. 0.25 or 1.80) and press Enter"/>
                    <Button Name="WbBtnReset" Content="1.00" Height="26" Padding="8,2" Margin="0,0,14,0" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#323242" Cursor="Hand"/>

                    <Button Name="WbBtnLeft" Content="←" Width="30" Height="26" Margin="0,0,4,0" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#323242" Cursor="Hand" ToolTip="Move tag left"/>
                    <Button Name="WbBtnRight" Content="→" Width="30" Height="26" Margin="0,0,14,0" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#323242" Cursor="Hand" ToolTip="Move tag right"/>
                    <Button Name="WbBtnRemove" Content="Remove Tag (Del)" Height="26" Padding="10,2" Background="#B83B3B" Foreground="#FFFFFF" BorderThickness="0" Cursor="Hand"/>
                </StackPanel>

                <Button Name="BtnOpenSetup" Content="Setup / Downloads..." DockPanel.Dock="Right" Height="26" Padding="10,2" Margin="12,0,0,0" VerticalAlignment="Center" Background="#2A2A38" Foreground="#ECECF4" BorderBrush="#323242" Cursor="Hand" ToolTip="Download or manage optional backends and tag archive"/>
            </DockPanel>
        </Border>
    </Grid>
</Window>
"@

$reader = New-Object System.Xml.XmlNodeReader $MainXaml
$script:MainWindow = [Windows.Markup.XamlReader]::Load($reader)

# Wire named shell controls
$script:CharCountText    = $script:MainWindow.FindName("TxtCharCount")
$btnCharMinus            = $script:MainWindow.FindName("BtnCharMinus")
$btnCharPlus             = $script:MainWindow.FindName("BtnCharPlus")
$chkAutoSolo             = $script:MainWindow.FindName("ChkAutoSolo")
$chkIncludeDep           = $script:MainWindow.FindName("ChkIncludeDep")
$chkLoadSample           = $script:MainWindow.FindName("ChkLoadSample")
$script:StatusText       = $script:MainWindow.FindName("TxtStatus")
$script:PosSubTabs       = $script:MainWindow.FindName("PositiveSubTabs")
$manualSubjHost          = $script:MainWindow.FindName("ManualSubjHost")
$btnCopyPos              = $script:MainWindow.FindName("BtnCopyPos")
$btnExportPos            = $script:MainWindow.FindName("BtnExportPos")
$script:PosOutputBox     = $script:MainWindow.FindName("TxtPosOutput")
$negRootStack            = $script:MainWindow.FindName("NegativeRootStack")
$btnCopyNeg              = $script:MainWindow.FindName("BtnCopyNeg")
$btnExportNeg            = $script:MainWindow.FindName("BtnExportNeg")
$script:NegOutputBox     = $script:MainWindow.FindName("TxtNegOutput")

$script:WbLabel          = $script:MainWindow.FindName("WbLabel")
$script:WbSlider         = $script:MainWindow.FindName("WbSlider")
$script:WbManualBox      = $script:MainWindow.FindName("WbManualBox")
$script:WbBtnMinus       = $script:MainWindow.FindName("WbBtnMinus")
$script:WbBtnPlus        = $script:MainWindow.FindName("WbBtnPlus")
$script:WbBtnReset       = $script:MainWindow.FindName("WbBtnReset")
$script:WbBtnLeft        = $script:MainWindow.FindName("WbBtnLeft")
$script:WbBtnRight       = $script:MainWindow.FindName("WbBtnRight")
$script:WbBtnRemove      = $script:MainWindow.FindName("WbBtnRemove")

$cacheNote = if ($script:TagEngine.LoadedFromCache) { "(cache)" } else { "(built cache)" }
$script:StatusText.Text = "Loaded $($script:TagEngine.TotalStockCount.ToString('N0')) stock + $($script:TagEngine.TotalCustomCount) custom tags $cacheNote"

$chkIncludeDep.IsChecked = [bool]$script:Config.IncludeDeprecated
$chkLoadSample.IsChecked = [bool]$script:Config.LoadSampleOnLaunch
$chkAutoSolo.IsChecked   = [bool]$script:Config.AutoSolo

# Manual Subject Count watermark box
$manualSubjWm = New-WatermarkTextBox -Placeholder "Auto (e.g. 1girl, solo)" -Height 24
$script:ManualSubjTextBox = $manualSubjWm.TextBox
$script:ManualSubjTextBox.Add_TextChanged({
    $script:State.ManualSubjectCount = $script:ManualSubjTextBox.Text
    Invoke-CompilePrompts
})
[void]$manualSubjHost.Children.Add($manualSubjWm.Container)

# ==============================================================================
# 10. POPULATE POSITIVE SUB-TABS: ALL, META, CHARACTER 1, COMPOSITION, CUSTOM
# ==============================================================================

# --- A. ALL TAB ---
$allTab = New-Object System.Windows.Controls.TabItem
$allTab.Header = "All"
$allGrid = New-Object System.Windows.Controls.Grid
$allRow0 = New-Object System.Windows.Controls.RowDefinition; $allRow0.Height = "Auto"
$allRow1 = New-Object System.Windows.Controls.RowDefinition; $allRow1.Height = "*"
[void]$allGrid.RowDefinitions.Add($allRow0)
[void]$allGrid.RowDefinitions.Add($allRow1)

$allToolbar = New-Object System.Windows.Controls.StackPanel
$allToolbar.Orientation = "Horizontal"
$allToolbar.Margin = "12,10,12,6"
$btnSavePrompt = New-SmallButton -Text "Save Full Prompt" -BgHex "#342E54" -Height 28 -Padding "12,2"
$btnLoadPrompt = New-SmallButton -Text "Load Full Prompt" -BgHex "#2A3648" -Height 28 -Padding "12,2"
$btnClearAll   = New-SmallButton -Text "Reset Workspace"  -BgHex "#442228" -Height 28 -Padding "10,2"
$btnSavePrompt.Margin = "0,0,8,0"
$btnLoadPrompt.Margin = "0,0,8,0"
[void]$allToolbar.Children.Add($btnSavePrompt)
[void]$allToolbar.Children.Add($btnLoadPrompt)
[void]$allToolbar.Children.Add($btnClearAll)
[System.Windows.Controls.Grid]::SetRow($allToolbar, 0)
[void]$allGrid.Children.Add($allToolbar)

$allScroll = New-Object System.Windows.Controls.ScrollViewer
$allScroll.VerticalScrollBarVisibility = "Auto"
$allScroll.Padding = "12,4,12,12"
$script:AllTabStack = New-Object System.Windows.Controls.StackPanel
$allScroll.Content = $script:AllTabStack
[System.Windows.Controls.Grid]::SetRow($allScroll, 1)
[void]$allGrid.Children.Add($allScroll)
$allTab.Content = $allGrid
[void]$script:PosSubTabs.Items.Add($allTab)

# --- B. META TAB ---
$metaTab = New-Object System.Windows.Controls.TabItem
$metaTab.Header = "Meta"
$metaScroll = New-Object System.Windows.Controls.ScrollViewer
$metaScroll.VerticalScrollBarVisibility = "Auto"
$metaScroll.Padding = "12"
$metaStack = New-Object System.Windows.Controls.StackPanel

# Meta top bar: Starter Preset Dropdown + Save/Load Meta
$metaTopCard = New-Object System.Windows.Controls.Border
$metaTopCard.Background = $script:Brushes.BgCard
$metaTopCard.BorderBrush = $script:Brushes.BorderSub
$metaTopCard.BorderThickness = "1"
$metaTopCard.CornerRadius = "6"
$metaTopCard.Padding = "10"
$metaTopCard.Margin = "0,0,0,10"

$metaTopDock = New-Object System.Windows.Controls.DockPanel
$metaPresetPanel = New-Object System.Windows.Controls.StackPanel
$metaPresetPanel.Orientation = "Horizontal"
$lblMetaPre = New-Object System.Windows.Controls.TextBlock
$lblMetaPre.Text = "Starter Presets:"
$lblMetaPre.Foreground = $script:Brushes.TextMuted
$lblMetaPre.VerticalAlignment = "Center"
$lblMetaPre.Margin = "0,0,8,0"

$cmbMetaPresets = New-Object System.Windows.Controls.ComboBox
$cmbMetaPresets.Width = 220
$cmbMetaPresets.Height = 26
foreach ($k in $script:MetaStarterPresets.Keys) { [void]$cmbMetaPresets.Items.Add($k) }
$cmbMetaPresets.SelectedIndex = 0

[void]$metaPresetPanel.Children.Add($lblMetaPre)
[void]$metaPresetPanel.Children.Add($cmbMetaPresets)
[System.Windows.Controls.DockPanel]::SetDock($metaPresetPanel, "Left")
[void]$metaTopDock.Children.Add($metaPresetPanel)

$metaSavePanel = New-Object System.Windows.Controls.StackPanel
$metaSavePanel.Orientation = "Horizontal"
$metaSavePanel.HorizontalAlignment = "Right"
$btnSaveMeta = New-SmallButton -Text "Save Meta Tab" -BgHex "#2A3648" -Height 26
$btnLoadMeta = New-SmallButton -Text "Load Meta Tab" -BgHex "#2A3648" -Height 26
$btnSaveMeta.Margin = "0,0,6,0"
[void]$metaSavePanel.Children.Add($btnSaveMeta)
[void]$metaSavePanel.Children.Add($btnLoadMeta)
[System.Windows.Controls.DockPanel]::SetDock($metaSavePanel, "Right")
[void]$metaTopDock.Children.Add($metaSavePanel)
$metaTopCard.Child = $metaTopDock
[void]$metaStack.Children.Add($metaTopCard)

$boxQuality  = New-TagBoxControl -Title "Quality / Score / Year / Safety" -Placeholder "e.g., masterpiece, best quality, score_9, year 2025, nsfw..." -Categories @(0,5) -DefaultCategory 5 -TagList $script:State.Meta.Quality  -SaveSubfolder "Meta\Quality"
$boxMetaTags = New-TagBoxControl -Title "Meta Tags"                       -Placeholder "e.g., highres, absurdres, commentary, translucent..."      -Categories @(5)   -DefaultCategory 5 -TagList $script:State.Meta.MetaTags -SaveSubfolder "Meta\MetaTags"
$boxArtists  = New-TagBoxControl -Title "Artists (auto-adds @)"           -Placeholder "e.g., nardack, kantoku (auto-adds @)..."                   -Categories @(1)   -DefaultCategory 1 -TagList $script:State.Meta.Artists  -SaveSubfolder "Meta\Artists" -IsArtist $true

$script:MetaBoxes = @{ Quality = $boxQuality; MetaTags = $boxMetaTags; Artists = $boxArtists }

$quickQualRow = New-QuickToggleRow -Label "Quick Quality / Score / Era / Safety Toggles (click to add/remove):" -Tags $script:QualityQuickChips -TargetBoxObj $boxQuality
[void]$metaStack.Children.Add($quickQualRow)
[void]$metaStack.Children.Add($boxQuality.Card)
[void]$metaStack.Children.Add($boxMetaTags.Card)
[void]$metaStack.Children.Add($boxArtists.Card)

$metaScroll.Content = $metaStack
$metaTab.Content = $metaScroll
[void]$script:PosSubTabs.Items.Add($metaTab)

# Wire Meta preset dropdown & tab Save/Load
$cmbMetaPresets.Add_SelectionChanged({
    $sel = [string]$cmbMetaPresets.SelectedItem
    if ([string]::IsNullOrEmpty($sel) -or $null -eq $script:MetaStarterPresets[$sel]) { return }
    $tags = $script:MetaStarterPresets[$sel]
    $script:State.Meta.Quality.Clear()
    $script:State.Meta.MetaTags.Clear()
    foreach ($t in $tags) {
        if ($t -in @("highres", "absurdres")) {
            [void]$script:State.Meta.MetaTags.Add((New-TagChip -Text $t -Category 5))
        } else {
            [void]$script:State.Meta.Quality.Add((New-TagChip -Text $t -Category 5))
        }
    }
    & $script:MetaBoxes.Quality.RefreshChips $script:MetaBoxes.Quality
    & $script:MetaBoxes.MetaTags.RefreshChips $script:MetaBoxes.MetaTags
    Update-AllTabView
    Invoke-CompilePrompts
    $cmbMetaPresets.SelectedIndex = 0
})

$btnSaveMeta.Add_Click({
    $data = [ordered]@{
        Type     = "Meta"
        Quality  = (Convert-TagListToRaw $script:State.Meta.Quality)
        MetaTags = (Convert-TagListToRaw $script:State.Meta.MetaTags)
        Artists  = (Convert-TagListToRaw $script:State.Meta.Artists)
    }
    Show-SaveJsonDialog -SubFolder "Meta" -DefaultName "meta_preset" -DataObject $data
})

$btnLoadMeta.Add_Click({
    $loaded = Show-LoadJsonDialog -SubFolder "Meta"
    if ($null -eq $loaded) { return }
    Load-RawIntoTagList -RawItems $loaded.Quality  -TargetList $script:State.Meta.Quality
    Load-RawIntoTagList -RawItems $loaded.MetaTags -TargetList $script:State.Meta.MetaTags
    Load-RawIntoTagList -RawItems $loaded.Artists  -TargetList $script:State.Meta.Artists
    & $script:MetaBoxes.Quality.RefreshChips $script:MetaBoxes.Quality
    & $script:MetaBoxes.MetaTags.RefreshChips $script:MetaBoxes.MetaTags
    & $script:MetaBoxes.Artists.RefreshChips $script:MetaBoxes.Artists
    Update-AllTabView
    Invoke-CompilePrompts
})

# --- C. CHARACTER 1 TAB (created below right before Composition) ---

# --- D. COMPOSITION TAB ---
$script:CompositionTabItem = New-Object System.Windows.Controls.TabItem
$script:CompositionTabItem.Header = "Composition"
$compScroll = New-Object System.Windows.Controls.ScrollViewer
$compScroll.VerticalScrollBarVisibility = "Auto"
$compScroll.Padding = "12"
$compStack = New-Object System.Windows.Controls.StackPanel

# Composition overarching Save/Load bar
$compBar = New-Object System.Windows.Controls.StackPanel
$compBar.Orientation = "Horizontal"
$compBar.HorizontalAlignment = "Right"
$compBar.Margin = "0,0,0,8"
$btnSaveComp = New-SmallButton -Text "Save Composition Tab" -BgHex "#2A3648" -Height 26
$btnLoadComp = New-SmallButton -Text "Load Composition Tab" -BgHex "#2A3648" -Height 26
$btnSaveComp.Margin = "0,0,6,0"
[void]$compBar.Children.Add($btnSaveComp)
[void]$compBar.Children.Add($btnLoadComp)
[void]$compStack.Children.Add($compBar)

# Per-character Pose & Expression nested TabControl
$poseExprHeader = New-Object System.Windows.Controls.TextBlock
$poseExprHeader.Text = "Per-Character Pose & Expression"
$poseExprHeader.FontWeight = "SemiBold"
$poseExprHeader.FontSize = 13
$poseExprHeader.Foreground = $script:Brushes.TextMain
$poseExprHeader.Margin = "0,0,0,6"
[void]$compStack.Children.Add($poseExprHeader)

$script:CompSubTabPanel = New-Object System.Windows.Controls.TabControl
$script:CompSubTabPanel.Margin = "0,0,0,12"
[void]$compStack.Children.Add($script:CompSubTabPanel)

# Shared Framing & Background
$boxFraming = New-TagBoxControl -Title "Framing / Camera"      -Placeholder "e.g., cowboy shot, dutch angle, from below, close-up..."         -Categories @(0) -DefaultCategory 0 -TagList $script:State.Composition.Framing    -SaveSubfolder "Composition\Framing"
$boxBg      = New-TagBoxControl -Title "Background / Lighting" -Placeholder "e.g., dimly lit bedroom, messy bedsheets, warm lamp light..."    -Categories @(0) -DefaultCategory 0 -TagList $script:State.Composition.Background -SaveSubfolder "Composition\Background"
$script:CompBoxes = @{ Framing = $boxFraming; Background = $boxBg }
[void]$compStack.Children.Add($boxFraming.Card)
[void]$compStack.Children.Add($boxBg.Card)

# Natural Language Mad-Libs Builder Card
$nlCard = New-Object System.Windows.Controls.Border
$nlCard.Background = $script:Brushes.BgCard
$nlCard.BorderBrush = $script:Brushes.BorderSub
$nlCard.BorderThickness = "1"
$nlCard.CornerRadius = "6"
$nlCard.Padding = "10"
$nlCard.Margin = "0,0,0,10"

$nlStack = New-Object System.Windows.Controls.StackPanel

$nlHdrDock = New-Object System.Windows.Controls.DockPanel
$nlHdrDock.Margin = "0,0,0,8"
$nlTitle = New-Object System.Windows.Controls.TextBlock
$nlTitle.Text = "Natural Language Scene Builder & Description"
$nlTitle.FontWeight = "SemiBold"
$nlTitle.FontSize = 13
$nlTitle.Foreground = $script:Brushes.TextMain
$nlTitle.VerticalAlignment = "Center"
[System.Windows.Controls.DockPanel]::SetDock($nlTitle, "Left")
[void]$nlHdrDock.Children.Add($nlTitle)

$nlRightBtns = New-Object System.Windows.Controls.StackPanel
$nlRightBtns.Orientation = "Horizontal"
$chkStripW = New-Object System.Windows.Controls.CheckBox
$chkStripW.Content = "Strip Weights in Auto-Gen"
$chkStripW.IsChecked = [bool]$script:Config.StripWeightsInNL
$chkStripW.Margin = "0,0,10,0"
$chkStripW.Add_Click({
    $script:Config.StripWeightsInNL = [bool]$chkStripW.IsChecked
    Save-AppConfig $script:Config
})

$btnAutoGen  = New-SmallButton -Text "Auto Generate" -BgHex "#7C5CFF" -Height 26 -Padding "10,2"
$btnSaveDesc = New-SmallButton -Text "Save" -Height 26
$btnLoadDesc = New-SmallButton -Text "Load" -Height 26
$btnClrDesc  = New-SmallButton -Text "Clear" -BgHex "#332228" -Height 26
$btnAutoGen.Margin  = "0,0,6,0"
$btnSaveDesc.Margin = "0,0,5,0"
$btnLoadDesc.Margin = "0,0,5,0"
foreach ($el in @($chkStripW, $btnAutoGen, $btnSaveDesc, $btnLoadDesc, $btnClrDesc)) { [void]$nlRightBtns.Children.Add($el) }
[System.Windows.Controls.DockPanel]::SetDock($nlRightBtns, "Right")
[void]$nlHdrDock.Children.Add($nlRightBtns)
[void]$nlStack.Children.Add($nlHdrDock)

# 8 NL Sub-Boxes in a clean 2-column UniformGrid
$nlGrid = New-Object System.Windows.Controls.Primitives.UniformGrid
$nlGrid.Columns = 2
$nlGrid.Margin = "0,0,0,8"

$nlSpecs = @(
    @{ Key = "Scene";       Label = "Scene / Setting";          Ph = "e.g., on a wooden bed in a cluttered apartment..." },
    @{ Key = "Lighting";    Label = "Time & Lighting";          Ph = "e.g., late night, soft warm bedside lamp casting shadows..." },
    @{ Key = "Atmosphere";  Label = "Atmosphere / Mood";        Ph = "e.g., intimate, tense, dreamy, energetic..." },
    @{ Key = "Camera";      Label = "Camera / Lens / Focus";    Ph = "e.g., low-angle medium shot, shallow depth of field..." },
    @{ Key = "Interaction"; Label = "Interaction / Action Link"; Ph = "e.g., pulling her collar, whispering into her ear..." },
    @{ Key = "Gaze";        Label = "Gaze / Eye Contact";       Ph = "e.g., looking at the viewer, looking at each other..." },
    @{ Key = "Garment";     Label = "Garment / Physical State"; Ph = "e.g., slipping off one shoulder, partially unbuttoned..." },
    @{ Key = "Extra";       Label = "Extra Notes";              Ph = "e.g., anything specific appended verbatim at the end..." }
)

foreach ($spec in $nlSpecs) {
    $cell = New-Object System.Windows.Controls.StackPanel
    $cell.Margin = "0,0,8,6"
    $l = New-Object System.Windows.Controls.TextBlock
    $l.Text = $spec.Label
    $l.Foreground = $script:Brushes.TextMuted
    $l.FontSize = 11.5
    $l.Margin = "0,0,0,3"
    [void]$cell.Children.Add($l)

    $wmb = New-WatermarkTextBox -Placeholder $spec.Ph -Height 28
    $wmb.TextBox.Tag["NLKey"] = $spec.Key
    $wmb.TextBox.Add_TextChanged({
        param($s, $e)
        $script:State.Composition.NL[$s.Tag.NLKey] = $s.Text
    })
    $script:NLTextBoxes[$spec.Key] = $wmb.TextBox
    [void]$cell.Children.Add($wmb.Container)
    [void]$nlGrid.Children.Add($cell)
}
[void]$nlStack.Children.Add($nlGrid)

$descLbl = New-Object System.Windows.Controls.TextBlock
$descLbl.Text = "Final Description (appended to compiled prompt):"
$descLbl.Foreground = $script:Brushes.TextMuted
$descLbl.FontSize = 11.5
$descLbl.Margin = "0,2,0,4"
[void]$nlStack.Children.Add($descLbl)

$descWm = New-WatermarkTextBox -Placeholder "Plain natural-language scene description (click Auto Generate above or type manually)..." -MultiLine $true -Height 84
$script:DescTextBox = $descWm.TextBox
$script:DescTextBox.Add_TextChanged({
    $script:State.Composition.Description = $script:DescTextBox.Text
    Invoke-CompilePrompts
})
[void]$nlStack.Children.Add($descWm.Container)

$nlCard.Child = $nlStack
[void]$compStack.Children.Add($nlCard)

$compScroll.Content = $compStack
$script:CompositionTabItem.Content = $compScroll
[void]$script:PosSubTabs.Items.Add($script:CompositionTabItem)

# Wire NL / Description / Composition Save-Load
$btnAutoGen.Add_Click({ Invoke-AutoGenerateNL })

$btnSaveDesc.Add_Click({
    $data = [ordered]@{
        Type        = "Description"
        Description = $script:State.Composition.Description
        NL          = $script:State.Composition.NL
    }
    Show-SaveJsonDialog -SubFolder "Composition\Description" -DefaultName "scene_description" -DataObject $data
})

$btnLoadDesc.Add_Click({
    $loaded = Show-LoadJsonDialog -SubFolder "Composition\Description"
    if ($null -eq $loaded) { return }
    if ($null -ne $loaded.NL) {
        foreach ($k in $script:NLTextBoxes.Keys) {
            $v = [string]$loaded.NL.$k
            $script:State.Composition.NL[$k] = $v
            $script:NLTextBoxes[$k].Text = $v
        }
    }
    $script:State.Composition.Description = [string]$loaded.Description
    $script:DescTextBox.Text = $script:State.Composition.Description
    Invoke-CompilePrompts
})

$btnClrDesc.Add_Click({
    foreach ($k in $script:NLTextBoxes.Keys) {
        $script:State.Composition.NL[$k] = ""
        $script:NLTextBoxes[$k].Text = ""
    }
    $script:State.Composition.Description = ""
    $script:DescTextBox.Text = ""
    Invoke-CompilePrompts
})

$btnSaveComp.Add_Click({
    $charPoses = @()
    foreach ($ch in $script:State.Characters) {
        $charPoses += [ordered]@{
            Name       = $ch.Name
            Pose       = (Convert-TagListToRaw $ch.Pose)
            Expression = (Convert-TagListToRaw $ch.Expression)
        }
    }
    $data = [ordered]@{
        Type        = "Composition"
        Framing     = (Convert-TagListToRaw $script:State.Composition.Framing)
        Background  = (Convert-TagListToRaw $script:State.Composition.Background)
        Description = $script:State.Composition.Description
        NL          = $script:State.Composition.NL
        CharPoses   = $charPoses
    }
    Show-SaveJsonDialog -SubFolder "Composition" -DefaultName "composition_preset" -DataObject $data
})

$btnLoadComp.Add_Click({
    $loaded = Show-LoadJsonDialog -SubFolder "Composition"
    if ($null -eq $loaded) { return }
    Load-RawIntoTagList -RawItems $loaded.Framing    -TargetList $script:State.Composition.Framing
    Load-RawIntoTagList -RawItems $loaded.Background -TargetList $script:State.Composition.Background
    & $script:CompBoxes.Framing.RefreshChips $script:CompBoxes.Framing
    & $script:CompBoxes.Background.RefreshChips $script:CompBoxes.Background

    if ($null -ne $loaded.NL) {
        foreach ($k in $script:NLTextBoxes.Keys) {
            $v = [string]$loaded.NL.$k
            $script:State.Composition.NL[$k] = $v
            $script:NLTextBoxes[$k].Text = $v
        }
    }
    $script:State.Composition.Description = [string]$loaded.Description
    $script:DescTextBox.Text = $script:State.Composition.Description

    if ($null -ne $loaded.CharPoses) {
        $arr = @($loaded.CharPoses)
        for ($i = 0; $i -lt $arr.Count -and $i -lt $script:CharTabRecords.Count; $i++) {
            $rec = $script:CharTabRecords[$i]
            Load-RawIntoTagList -RawItems $arr[$i].Pose       -TargetList $rec.Model.Pose
            Load-RawIntoTagList -RawItems $arr[$i].Expression -TargetList $rec.Model.Expression
            & $rec.Boxes.Pose.RefreshChips $rec.Boxes.Pose
            & $rec.Boxes.Expression.RefreshChips $rec.Boxes.Expression
        }
    }
    Update-AllTabView
    Invoke-CompilePrompts
})

# --- E. TUCKED-AWAY CUSTOM TAGS TAB ---
$customTab = New-Object System.Windows.Controls.TabItem
$customTab.Header = "⚙ Custom Tags"
$custGrid = New-Object System.Windows.Controls.Grid
$custGrid.Margin = "12"
$cR0 = New-Object System.Windows.Controls.RowDefinition; $cR0.Height = "Auto"
$cR1 = New-Object System.Windows.Controls.RowDefinition; $cR1.Height = "*"
[void]$custGrid.RowDefinitions.Add($cR0)
[void]$custGrid.RowDefinitions.Add($cR1)

$custFormCard = New-Object System.Windows.Controls.Border
$custFormCard.Background = $script:Brushes.BgCard
$custFormCard.BorderBrush = $script:Brushes.BorderSub
$custFormCard.BorderThickness = "1"
$custFormCard.CornerRadius = "6"
$custFormCard.Padding = "10"
$custFormCard.Margin = "0,0,0,10"

$custFormWrap = New-Object System.Windows.Controls.WrapPanel
$custFormWrap.VerticalAlignment = "Center"

$custNameWm = New-WatermarkTextBox -Placeholder "Custom tag name (e.g., my_lora_trigger)..." -Height 28
$custNameWm.Container.Width = 260
$custNameWm.Container.Margin = "0,0,8,4"

$cbCustCat = New-Object System.Windows.Controls.ComboBox
$cbCustCat.Width = 165
$cbCustCat.Height = 28
$cbCustCat.Margin = "0,0,8,4"
foreach ($kv in $script:CategoryNames.GetEnumerator()) {
    [void]$cbCustCat.Items.Add([PSCustomObject]@{ Id = $kv.Key; Label = $kv.Value })
}
$cbCustCat.DisplayMemberPath = "Label"
$cbCustCat.SelectedIndex = 0

$custCntWm = New-WatermarkTextBox -Placeholder "Priority / Count (e.g. 9999)" -Height 28
$custCntWm.Container.Width = 175
$custCntWm.Container.Margin = "0,0,8,4"

$chkCustAmb = New-Object System.Windows.Controls.CheckBox
$chkCustAmb.Content = "Ambiguous"
$chkCustAmb.Margin = "0,0,10,4"

$btnCustAdd = New-SmallButton -Text "Add / Update" -BgHex "#7C5CFF" -Height 28 -Padding "12,2"
$btnCustDel = New-SmallButton -Text "Delete Selected" -BgHex "#B83B3B" -Height 28 -Padding "10,2"
$btnCustAdd.Margin = "0,0,6,4"
$btnCustDel.Margin = "0,0,0,4"

foreach ($el in @($custNameWm.Container, $cbCustCat, $custCntWm.Container, $chkCustAmb, $btnCustAdd, $btnCustDel)) {
    [void]$custFormWrap.Children.Add($el)
}
$custFormCard.Child = $custFormWrap
[System.Windows.Controls.Grid]::SetRow($custFormCard, 0)
[void]$custGrid.Children.Add($custFormCard)

$custListView = New-Object System.Windows.Controls.ListView
$custListView.Background = $script:Brushes.BgCard
$custListView.Foreground = $script:Brushes.TextMain
$custListView.BorderBrush = $script:Brushes.BorderSub
$gv = New-Object System.Windows.Controls.GridView
$col1 = New-Object System.Windows.Controls.GridViewColumn; $col1.Header = "Tag Name";  $col1.Width = 300; $col1.DisplayMemberBinding = New-Object System.Windows.Data.Binding("Name")
$col2 = New-Object System.Windows.Controls.GridViewColumn; $col2.Header = "Category";  $col2.Width = 160; $col2.DisplayMemberBinding = New-Object System.Windows.Data.Binding("CatLabel")
$col3 = New-Object System.Windows.Controls.GridViewColumn; $col3.Header = "Count / Priority"; $col3.Width = 130; $col3.DisplayMemberBinding = New-Object System.Windows.Data.Binding("Count")
$col4 = New-Object System.Windows.Controls.GridViewColumn; $col4.Header = "Ambiguous"; $col4.Width = 100; $col4.DisplayMemberBinding = New-Object System.Windows.Data.Binding("Ambiguous")
foreach ($col in @($col1, $col2, $col3, $col4)) { [void]$gv.Columns.Add($col) }
$custListView.View = $gv
[System.Windows.Controls.Grid]::SetRow($custListView, 1)
[void]$custGrid.Children.Add($custListView)
$customTab.Content = $custGrid
[void]$script:PosSubTabs.Items.Add($customTab)

# Load custom tags into ListView
$script:CustomTagItems = New-Object System.Collections.ObjectModel.ObservableCollection[object]
function Refresh-CustomTagsGrid {
    $script:CustomTagItems.Clear()
    foreach ($t in $script:TagEngine.GetCustomTags()) {
        $lbl = if ($script:CategoryNames.Contains($t.Category)) { $script:CategoryNames[$t.Category] } else { "$($t.Category)" }
        $script:CustomTagItems.Add([PSCustomObject]@{
            Name      = $t.Name
            Category  = $t.Category
            CatLabel  = $lbl
            Count     = $t.Count
            Ambiguous = $t.Ambiguous
        })
    }
}
$custListView.ItemsSource = $script:CustomTagItems
Refresh-CustomTagsGrid

$custListView.Add_SelectionChanged({
    $sel = $custListView.SelectedItem
    if ($null -eq $sel) { return }
    $custNameWm.TextBox.Text = $sel.Name
    $custCntWm.TextBox.Text  = $sel.Count.ToString()
    $chkCustAmb.IsChecked    = [bool]$sel.Ambiguous
    for ($i = 0; $i -lt $cbCustCat.Items.Count; $i++) {
        if ($cbCustCat.Items[$i].Id -eq $sel.Category) { $cbCustCat.SelectedIndex = $i; break }
    }
})

$btnCustAdd.Add_Click({
    $n = $custNameWm.TextBox.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($n)) { return }
    $cat = if ($cbCustCat.SelectedItem) { [int]$cbCustCat.SelectedItem.Id } else { 0 }
    $cnt = 1000
    [void][int]::TryParse($custCntWm.TextBox.Text.Trim(), [ref]$cnt)
    $amb = [bool]$chkCustAmb.IsChecked

    # Update if exists, else add
    $existingIdx = -1
    for ($i = 0; $i -lt $script:CustomTagItems.Count; $i++) {
        if ($script:CustomTagItems[$i].Name.Equals($n, [System.StringComparison]::OrdinalIgnoreCase)) { $existingIdx = $i; break }
    }
    $lbl = if ($script:CategoryNames.Contains($cat)) { $script:CategoryNames[$cat] } else { "$cat" }
    $obj = [PSCustomObject]@{ Name = $n; Category = $cat; CatLabel = $lbl; Count = $cnt; Ambiguous = $amb }
    if ($existingIdx -ge 0) { $script:CustomTagItems[$existingIdx] = $obj }
    else { $script:CustomTagItems.Add($obj) }

    Save-CustomTagsCsv
    $custNameWm.TextBox.Text = ""
    $custCntWm.TextBox.Text  = ""
    $chkCustAmb.IsChecked    = $false
})

$btnCustDel.Add_Click({
    $sel = $custListView.SelectedItem
    if ($null -eq $sel) { return }
    [void]$script:CustomTagItems.Remove($sel)
    Save-CustomTagsCsv
})

# Insert initial Character 1 tab
$char1Rec = New-CharacterTabRecord $script:State.Characters[0]
[void]$script:CharTabRecords.Add($char1Rec)
$compInsertIdx = $script:PosSubTabs.Items.IndexOf($script:CompositionTabItem)
$script:PosSubTabs.Items.Insert($compInsertIdx, $char1Rec.TabItem)
[void]$script:CompSubTabPanel.Items.Add($char1Rec.CompSubTab)
$script:CompSubTabPanel.SelectedIndex = 0
$script:PosSubTabs.SelectedIndex = 1  # Start on Meta tab (or All)

# ==============================================================================
# 11. POPULATE NEGATIVE PARENT TAB
# ==============================================================================
$negTopBar = New-Object System.Windows.Controls.StackPanel
$negTopBar.Orientation = "Horizontal"
$negTopBar.HorizontalAlignment = "Right"
$negTopBar.Margin = "0,0,0,8"
$btnSaveNegTab = New-SmallButton -Text "Save Negative Tab" -BgHex "#2A3648" -Height 26
$btnLoadNegTab = New-SmallButton -Text "Load Negative Tab" -BgHex "#2A3648" -Height 26
$btnSaveNegTab.Margin = "0,0,6,0"
[void]$negTopBar.Children.Add($btnSaveNegTab)
[void]$negTopBar.Children.Add($btnLoadNegTab)
[void]$negRootStack.Children.Add($negTopBar)

$boxNegPresets = New-TagBoxControl -Title "Negative Presets / Safeguards" -Placeholder "e.g., worst quality, bad anatomy, watermark, duplicate..." -Categories @(0,5) -DefaultCategory 0 -TagList $script:State.Negative.Presets -SaveSubfolder "Negative\Presets" -IsNegative $true
$boxNegGeneral = New-TagBoxControl -Title "General Negative Tags"         -Placeholder "e.g., unwanted clothing, extra accessories, background clutter..." -Categories @(0,5) -DefaultCategory 0 -TagList $script:State.Negative.General -SaveSubfolder "Negative\General" -IsNegative $true
$script:NegBoxes = @{ Presets = $boxNegPresets; General = $boxNegGeneral }

$negToggleCard = New-Object System.Windows.Controls.Border
$negToggleCard.Background = $script:Brushes.BgCard
$negToggleCard.BorderBrush = $script:Brushes.BorderSub
$negToggleCard.BorderThickness = "1"
$negToggleCard.CornerRadius = "6"
$negToggleCard.Padding = "10"
$negToggleCard.Margin = "0,0,0,10"

$negToggleStack = New-Object System.Windows.Controls.StackPanel
[void]$negToggleStack.Children.Add((New-QuickToggleRow -Label "Quality & Artifacts (click to toggle):" -Tags $script:NegativeQualityChips -TargetBoxObj $boxNegPresets))
[void]$negToggleStack.Children.Add((New-QuickToggleRow -Label "Style & Medium Exclusions:" -Tags $script:NegativeStyleChips -TargetBoxObj $boxNegPresets))
[void]$negToggleStack.Children.Add((New-QuickToggleRow -Label "Multi-Character Safeguards:" -Tags $script:NegativeMultiCharChips -TargetBoxObj $boxNegPresets))
$negToggleCard.Child = $negToggleStack

[void]$negRootStack.Children.Add($negToggleCard)
[void]$negRootStack.Children.Add($boxNegPresets.Card)
[void]$negRootStack.Children.Add($boxNegGeneral.Card)

$btnSaveNegTab.Add_Click({
    $data = [ordered]@{
        Type    = "Negative"
        Presets = (Convert-TagListToRaw $script:State.Negative.Presets)
        General = (Convert-TagListToRaw $script:State.Negative.General)
    }
    Show-SaveJsonDialog -SubFolder "Negative" -DefaultName "negative_preset" -DataObject $data
})

$btnLoadNegTab.Add_Click({
    $loaded = Show-LoadJsonDialog -SubFolder "Negative"
    if ($null -eq $loaded) { return }
    Load-RawIntoTagList -RawItems $loaded.Presets -TargetList $script:State.Negative.Presets
    Load-RawIntoTagList -RawItems $loaded.General -TargetList $script:State.Negative.General
    & $script:NegBoxes.Presets.RefreshChips $script:NegBoxes.Presets
    & $script:NegBoxes.General.RefreshChips $script:NegBoxes.General
    Invoke-CompilePrompts
})

# ==============================================================================
# 12. WIRE TOP BAR, FULL PROMPT SAVE/LOAD, WEIGHT BAR, COPY/EXPORT & SHORTCUTS
# ==============================================================================
$btnCharMinus.Add_Click({ Sync-CharacterTabCount ($script:State.Characters.Count - 1) })
$btnCharPlus.Add_Click({  Sync-CharacterTabCount ($script:State.Characters.Count + 1) })
$script:CharCountText.Add_KeyDown({
    param($s, $e)
    if ($e.Key -eq [System.Windows.Input.Key]::Enter) {
        $n = 1
        if ([int]::TryParse($s.Text.Trim(), [ref]$n)) { Sync-CharacterTabCount $n }
        else { $s.Text = $script:State.Characters.Count.ToString() }
        $e.Handled = $true
    }
})
$script:CharCountText.Add_LostFocus({
    $n = 1
    if ([int]::TryParse($script:CharCountText.Text.Trim(), [ref]$n)) {
        if ($n -ne $script:State.Characters.Count) { Sync-CharacterTabCount $n }
    } else {
        $script:CharCountText.Text = $script:State.Characters.Count.ToString()
    }
})

$chkIncludeDep.Add_Click({
    $script:Config.IncludeDeprecated = [bool]$chkIncludeDep.IsChecked
    Save-AppConfig $script:Config
})

$chkAutoSolo.Add_Click({
    $script:Config.AutoSolo = [bool]$chkAutoSolo.IsChecked
    Save-AppConfig $script:Config
    Invoke-CompilePrompts
})


# Full Prompt Save / Load / Reset
$btnSavePrompt.Add_Click({
    $charsOut = @()
    foreach ($ch in $script:State.Characters) {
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
    $full = [ordered]@{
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
            NL          = $script:State.Composition.NL
        }
        Negative = [ordered]@{
            Presets = (Convert-TagListToRaw $script:State.Negative.Presets)
            General = (Convert-TagListToRaw $script:State.Negative.General)
        }
    }
    Show-SaveJsonDialog -SubFolder "Prompts" -DefaultName "prompt_snapshot" -DataObject $full
})

$btnLoadPrompt.Add_Click({
    $loaded = Show-LoadJsonDialog -SubFolder "Prompts"
    if ($null -eq $loaded) { return }

    # Clear selection
    $script:SelectedChip = $null
    $script:SelectedBoxObj = $null
    Update-WeightBarUI

    # Meta
    if ($null -ne $loaded.Meta) {
        Load-RawIntoTagList -RawItems $loaded.Meta.Quality  -TargetList $script:State.Meta.Quality
        Load-RawIntoTagList -RawItems $loaded.Meta.MetaTags -TargetList $script:State.Meta.MetaTags
        Load-RawIntoTagList -RawItems $loaded.Meta.Artists  -TargetList $script:State.Meta.Artists
        & $script:MetaBoxes.Quality.RefreshChips $script:MetaBoxes.Quality
        & $script:MetaBoxes.MetaTags.RefreshChips $script:MetaBoxes.MetaTags
        & $script:MetaBoxes.Artists.RefreshChips $script:MetaBoxes.Artists
    }

    # Characters
    $loadedChars = @($loaded.Characters)
    $targetCount = [Math]::Max(1, $loadedChars.Count)
    # Bypass delete prompt by clearing existing models first
    foreach ($ch in $script:State.Characters) {
        foreach ($l in @($ch.Character, $ch.Series, $ch.Body, $ch.Hair, $ch.Face, $ch.Outfit, $ch.Pose, $ch.Expression)) { $l.Clear() }
    }
    Sync-CharacterTabCount $targetCount

    for ($i = 0; $i -lt $loadedChars.Count; $i++) {
        $src = $loadedChars[$i]
        $rec = $script:CharTabRecords[$i]
        $m   = $rec.Model
        if ($src.Id)       { $m.Id = [string]$src.Id }
        if ($src.Name)     { $m.Name = [string]$src.Name; $rec.TabHeaderText.Text = $m.Name; $rec.CompSubTab.Header = $m.Name }
        if ($src.Gender)   { $m.Gender = [string]$src.Gender; $rec.GenderCombo.SelectedItem = $m.Gender }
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

    # Composition
    if ($null -ne $loaded.Composition) {
        Load-RawIntoTagList -RawItems $loaded.Composition.Framing    -TargetList $script:State.Composition.Framing
        Load-RawIntoTagList -RawItems $loaded.Composition.Background -TargetList $script:State.Composition.Background
        & $script:CompBoxes.Framing.RefreshChips $script:CompBoxes.Framing
        & $script:CompBoxes.Background.RefreshChips $script:CompBoxes.Background

        if ($null -ne $loaded.Composition.NL) {
            foreach ($k in $script:NLTextBoxes.Keys) {
                $v = [string]$loaded.Composition.NL.$k
                $script:State.Composition.NL[$k] = $v
                $script:NLTextBoxes[$k].Text = $v
            }
        }
        $script:State.Composition.Description = [string]$loaded.Composition.Description
        $script:DescTextBox.Text = $script:State.Composition.Description
    }

    # Negative
    if ($null -ne $loaded.Negative) {
        Load-RawIntoTagList -RawItems $loaded.Negative.Presets -TargetList $script:State.Negative.Presets
        Load-RawIntoTagList -RawItems $loaded.Negative.General -TargetList $script:State.Negative.General
        & $script:NegBoxes.Presets.RefreshChips $script:NegBoxes.Presets
        & $script:NegBoxes.General.RefreshChips $script:NegBoxes.General
    }

    # Settings
    $script:State.ManualSubjectCount = [string]$loaded.ManualSubjectCount
    $script:ManualSubjTextBox.Text   = $script:State.ManualSubjectCount

    Refresh-AllTargetDropdowns
    Update-AllTabView
    Invoke-CompilePrompts
})

$btnClearAll.Add_Click({
    $ans = [System.Windows.MessageBox]::Show("Clear all tags, descriptions, and reset to 1 character tab?", "Reset Workspace", "YesNo", "Warning")
    if ($ans -ne "Yes") { return }

    $script:SelectedChip = $null
    $script:SelectedBoxObj = $null
    Update-WeightBarUI

    foreach ($l in @($script:State.Meta.Quality, $script:State.Meta.MetaTags, $script:State.Meta.Artists, $script:State.Composition.Framing, $script:State.Composition.Background, $script:State.Negative.Presets, $script:State.Negative.General)) {
        $l.Clear()
    }
    foreach ($ch in $script:State.Characters) {
        foreach ($l in @($ch.Character, $ch.Series, $ch.Body, $ch.Hair, $ch.Face, $ch.Outfit, $ch.Pose, $ch.Expression)) { $l.Clear() }
    }
    Sync-CharacterTabCount 1
    $m = $script:CharTabRecords[0].Model
    $m.Name = "Character 1"; $m.Gender = "girl"; $m.Position = "none"; $m.TargetCharId = ""
    $script:CharTabRecords[0].TabHeaderText.Text = "Character 1"
    $script:CharTabRecords[0].CompSubTab.Header  = "Character 1"
    $script:CharTabRecords[0].GenderCombo.SelectedItem = "girl"
    $script:CharTabRecords[0].PosCombo.SelectedItem    = "none"

    foreach ($k in $script:NLTextBoxes.Keys) { $script:State.Composition.NL[$k] = ""; $script:NLTextBoxes[$k].Text = "" }
    $script:State.Composition.Description = ""; $script:DescTextBox.Text = ""
    $script:State.ManualSubjectCount = ""; $script:ManualSubjTextBox.Text = ""

    foreach ($b in $script:TagBoxRegistry) { & $b.RefreshChips $b }
    Refresh-AllTargetDropdowns
    Update-AllTabView
    Invoke-CompilePrompts
})

# Weight Bar Events
$script:WbSlider.Add_ValueChanged({
    if ($script:UpdatingWeightUI -or $null -eq $script:SelectedChip) { return }
    Apply-WeightToSelected ([Math]::Round($script:WbSlider.Value, 2))
})

$script:WbBtnMinus.Add_Click({
    if ($null -eq $script:SelectedChip) { return }
    Apply-WeightToSelected ([Math]::Round($script:SelectedChip.Weight - 0.05, 2))
})

$script:WbBtnPlus.Add_Click({
    if ($null -eq $script:SelectedChip) { return }
    Apply-WeightToSelected ([Math]::Round($script:SelectedChip.Weight + 0.05, 2))
})

$script:WbBtnReset.Add_Click({ Apply-WeightToSelected 1.00 })
$script:WbBtnLeft.Add_Click({  Move-SelectedChip -1 })
$script:WbBtnRight.Add_Click({ Move-SelectedChip 1 })
$script:WbBtnRemove.Add_Click({ Remove-SelectedChip })

$CommitManualWeight = {
    if ($script:UpdatingWeightUI -or $null -eq $script:SelectedChip) { return }
    $val = 1.0
    if ([double]::TryParse($script:WbManualBox.Text.Trim(), [System.Globalization.NumberStyles]::Float, $script:InvCulture, [ref]$val)) {
        Apply-WeightToSelected $val
    } else {
        Update-WeightBarUI
    }
}
$script:WbManualBox.Add_KeyDown({
    param($s, $e)
    if ($e.Key -eq [System.Windows.Input.Key]::Enter) { & $CommitManualWeight; $e.Handled = $true }
})
$script:WbManualBox.Add_LostFocus({ & $CommitManualWeight })

# Copy & Export buttons (Positive & Negative)
$btnCopyPos.Add_Click({
    if (-not [string]::IsNullOrEmpty($script:PosOutputBox.Text)) {
        [System.Windows.Clipboard]::SetText($script:PosOutputBox.Text)
    }
})
$btnExportPos.Add_Click({
    Show-ExportTxtDialog -DefaultName "positive_prompt" -Content $script:PosOutputBox.Text
})

$btnCopyNeg.Add_Click({
    if (-not [string]::IsNullOrEmpty($script:NegOutputBox.Text)) {
        [System.Windows.Clipboard]::SetText($script:NegOutputBox.Text)
    }
})
$btnExportNeg.Add_Click({
    Show-ExportTxtDialog -DefaultName "negative_prompt" -Content $script:NegOutputBox.Text
})

# Global Delete key for selected chip (ignored while typing inside any TextBox)
$script:MainWindow.Add_PreviewKeyDown({
    param($sender, $e)
    if ($e.Key -eq [System.Windows.Input.Key]::Delete) {
        $focused = [System.Windows.Input.Keyboard]::FocusedElement
        if (-not ($focused -is [System.Windows.Controls.TextBox])) {
            if ($null -ne $script:SelectedChip) {
                Remove-SelectedChip
                $e.Handled = $true
            }
        }
    }
})

# Initial render
Refresh-AllTargetDropdowns
Update-WeightBarUI
Update-AllTabView
Invoke-CompilePrompts

# ==============================================================================
$chkLoadSample.Add_Click({
    $script:Config.LoadSampleOnLaunch = [bool]$chkLoadSample.IsChecked
    Save-AppConfig $script:Config
})

$btnOpenSetup = $script:MainWindow.FindName("BtnOpenSetup")
if ($null -ne $btnOpenSetup) {
    $btnOpenSetup.Add_Click({ Show-SetupComponentsDialog })
}

$samplePath = Join-Path $script:SavesRoot "Prompts\sample_tifa_aerith.json"
if ($script:Config.LoadSampleOnLaunch -and (Test-Path $samplePath)) {
    try {
        $rawSample = [System.IO.File]::ReadAllText($samplePath, [System.Text.Encoding]::UTF8)
        $loaded = $rawSample | ConvertFrom-Json

        if ($null -ne $loaded.Meta) {
            Load-RawIntoTagList -RawItems $loaded.Meta.Quality  -TargetList $script:State.Meta.Quality
            Load-RawIntoTagList -RawItems $loaded.Meta.MetaTags -TargetList $script:State.Meta.MetaTags
            Load-RawIntoTagList -RawItems $loaded.Meta.Artists  -TargetList $script:State.Meta.Artists
            & $script:MetaBoxes.Quality.RefreshChips  $script:MetaBoxes.Quality
            & $script:MetaBoxes.MetaTags.RefreshChips $script:MetaBoxes.MetaTags
            & $script:MetaBoxes.Artists.RefreshChips  $script:MetaBoxes.Artists
        }

        $loadedChars = @($loaded.Characters)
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

        if ($null -ne $loaded.Composition) {
            Load-RawIntoTagList -RawItems $loaded.Composition.Framing    -TargetList $script:State.Composition.Framing
            Load-RawIntoTagList -RawItems $loaded.Composition.Background -TargetList $script:State.Composition.Background
            & $script:CompBoxes.Framing.RefreshChips    $script:CompBoxes.Framing
            & $script:CompBoxes.Background.RefreshChips $script:CompBoxes.Background

            if ($null -ne $loaded.Composition.NL) {
                foreach ($k in $script:NLTextBoxes.Keys) {
                    $v = [string]$loaded.Composition.NL.$k
                    $script:State.Composition.NL[$k] = $v
                    $script:NLTextBoxes[$k].Text = $v
                }
            }
            $script:State.Composition.Description = [string]$loaded.Composition.Description
            $script:DescTextBox.Text = $script:State.Composition.Description
        }

        if ($null -ne $loaded.Negative) {
            Load-RawIntoTagList -RawItems $loaded.Negative.Presets -TargetList $script:State.Negative.Presets
            Load-RawIntoTagList -RawItems $loaded.Negative.General -TargetList $script:State.Negative.General
            & $script:NegBoxes.Presets.RefreshChips $script:NegBoxes.Presets
            & $script:NegBoxes.General.RefreshChips $script:NegBoxes.General
        }

        $script:State.ManualSubjectCount = [string]$loaded.ManualSubjectCount
        $script:ManualSubjTextBox.Text   = $script:State.ManualSubjectCount

        Refresh-AllTargetDropdowns
        Update-AllTabView
        Invoke-CompilePrompts
    } catch {
        [System.Windows.MessageBox]::Show("Failed to auto-load sample_tifa_aerith.json:`r`n$($_.Exception.Message)", "Sample Load Error", "OK", "Warning") | Out-Null
    }
}

$magicModule = Join-Path $script:RootDir "MagicBackend\MagicPrompt.ps1"
if (Test-Path $magicModule) { . $magicModule }

$imgGenModule = Join-Path $script:RootDir "ImageBackend\ImageGen.ps1"
if (-not (Test-Path $imgGenModule)) { $imgGenModule = Join-Path $script:RootDir "ImageGen.ps1" }
if (Test-Path $imgGenModule) { . $imgGenModule }

# 13. LAUNCH APPLICATION
# ==============================================================================
try {
    $__icoPath = Join-Path (Split-Path -Parent $PSCommandPath) 'app.ico'
    if (-not (Test-Path $__icoPath)) { $__icoPath = Join-Path (Split-Path -Parent $PSCommandPath) 'icon.png' }
    if (Test-Path $__icoPath) {
        $__icoUri = New-Object System.Uri($__icoPath, [System.UriKind]::Absolute)
        $script:MainWindow.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create($__icoUri)
    }
# === MODEL LIFECYCLE PATCH START ===
function Test-LocalPortOpen {
    param([int]$Port, [int]$TimeoutMs = 250)
    $tcp = $null
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $ar = $tcp.BeginConnect("127.0.0.1", $Port, $null, $null)
        $ok = $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if ($ok -and $tcp.Connected) { $tcp.EndConnect($ar); return $true }
    } catch {} finally { if ($tcp) { try { $tcp.Close() } catch {} } }
    return $false
}

function Get-ActiveModelPids {
    $pids = New-Object System.Collections.Generic.HashSet[int]
    $ports = @()
    if ($script:ImgConfig -and $script:ImgConfig.Port) { $ports += [int]$script:ImgConfig.Port }
    if ($script:MagicPort) { $ports += [int]$script:MagicPort }
    foreach ($pt in ($ports | Select-Object -Unique)) {
        try {
            Get-NetTCPConnection -LocalPort $pt -State Listen -ErrorAction SilentlyContinue | ForEach-Object {
                if ($_.OwningProcess -gt 4) { [void]$pids.Add([int]$_.OwningProcess) }
            }
        } catch {}
    }
    try {
        Get-Process -Name "koboldcpp*" -ErrorAction SilentlyContinue | ForEach-Object { [void]$pids.Add([int]$_.Id) }
    } catch {}
    return @($pids)
}

$script:MainWindow.Add_Loaded({
    $connected = @()
    $imgPort = if ($script:ImgConfig -and $script:ImgConfig.Port) { [int]$script:ImgConfig.Port } else { 8188 }
    if (Test-LocalPortOpen -Port $imgPort) {
        $script:ImgExternalServer = $true
        if ($script:ImgStatusLabel) { $script:ImgStatusLabel.Text = "STATUS: Connected to existing ComfyUI (127.0.0.1:$imgPort)" }
        $connected += "ComfyUI ($imgPort)"
    }
    $magPort = if ($script:MagicPort) { [int]$script:MagicPort } else { 5002 }
    if (Test-LocalPortOpen -Port $magPort) {
        if ($script:MagicStatusLabel) { $script:MagicStatusLabel.Text = "STATUS: Connected to existing KoboldCPP (127.0.0.1:$magPort)" }
        $connected += "KoboldCPP ($magPort)"
    }
    if ($connected.Count -gt 0 -and $script:ImgStatusLabel) {
        # Connected silently to open backends on startup
    }
})

$script:MainWindow.Add_Closing({
    param($sender, $e)
    $openPids = @(Get-ActiveModelPids)
    $imgRunning = ($script:ImgHost -and $script:ImgHost.IsRunning) -or ($script:ImgConfig -and (Test-LocalPortOpen -Port ([int]$script:ImgConfig.Port)))
    $magRunning = ($script:MagicHost -and $script:MagicHost.IsRunning) -or ($script:MagicPort -and (Test-LocalPortOpen -Port ([int]$script:MagicPort)))

    if ($imgRunning -or $magRunning -or $openPids.Count -gt 0) {
        $msg = "One or more model backends appear to be running:`r`n"
        if ($imgRunning) { $msg += "- ComfyUI (port $($script:ImgConfig.Port))`r`n" }
        if ($magRunning) { $msg += "- KoboldCPP (port $($script:MagicPort))`r`n" }
        if (-not $imgRunning -and -not $magRunning -and $openPids.Count -gt 0) { $msg += "- Background model PIDs: $($openPids -join ', ')`r`n" }
        $msg += "`r`nForce-close all open models and free VRAM before exiting?"

        $choice = [System.Windows.MessageBox]::Show($msg, "Close Open Models?", "YesNoCancel", "Question")
        if ($choice -eq "Cancel") {
            $e.Cancel = $true
            return
        }
        if ($choice -eq "Yes") {
            if (Get-Command Stop-ImgGenBackend -ErrorAction SilentlyContinue) { try { Stop-ImgGenBackend } catch {} }
            if (Get-Command Stop-MagicBackend -ErrorAction SilentlyContinue) { try { Stop-MagicBackend } catch {} }
            foreach ($procId in @(Get-ActiveModelPids)) {
                try { Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue } catch {}
            }
        }
    }
})
# === MODEL LIFECYCLE PATCH END ===

function Show-SetupComponentsDialog {
    param([switch]$OnlyIfMissing)

    $magicDir  = Join-Path $script:RootDir "MagicBackend"
    $taggerDir = Join-Path $magicDir "Tagger"
    $koboldExe = Join-Path $magicDir "koboldcpp.exe"
    $onnxPath  = Join-Path $taggerDir "model.onnx"
    $csvPath   = Join-Path $taggerDir "selected_tags.csv"
    $jsonlPath = $script:JsonlPath

    $hasKobold = Test-Path -LiteralPath $koboldExe
    $hasTagger = (Test-Path -LiteralPath $onnxPath) -and (Test-Path -LiteralPath $csvPath)
    $hasTags   = (Test-Path -LiteralPath $jsonlPath) -or (Test-Path -LiteralPath $script:CachePath)

    $script:ResolvedPythonExe = ""
    $hasPython = $false
    $pyCandidates = New-Object System.Collections.Generic.List[string]

    foreach ($pyCmd in @("python", "python3", "py")) {
        $cmdInfo = Get-Command $pyCmd -ErrorAction SilentlyContinue
        if ($cmdInfo -and $cmdInfo.Source -and -not $pyCandidates.Contains($cmdInfo.Source)) {
            [void]$pyCandidates.Add($cmdInfo.Source)
        }
    }

    foreach ($scanRoot in @(
        (Join-Path $env:LOCALAPPDATA "Programs\Python"),
        "C:\Program Files",
        "C:\"
    )) {
        if (Test-Path -LiteralPath $scanRoot) {
            Get-ChildItem -LiteralPath $scanRoot -Filter "Python3*" -Directory -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending |
                ForEach-Object {
                    $exe = Join-Path $_.FullName "python.exe"
                    if ((Test-Path -LiteralPath $exe) -and -not $pyCandidates.Contains($exe)) {
                        [void]$pyCandidates.Add($exe)
                    }
                }
        }
    }

    foreach ($pyPath in $pyCandidates) {
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $pyPath
            $psi.Arguments = if ((Split-Path $pyPath -Leaf) -ieq "py.exe") { "-3 --version" } else { "--version" }
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $p = [System.Diagnostics.Process]::Start($psi)
            $out = $p.StandardOutput.ReadToEnd()
            $err = $p.StandardError.ReadToEnd()
            if ($p.WaitForExit(3000) -and $p.ExitCode -eq 0 -and "$out $err" -match 'Python 3\.') {
                $script:ResolvedPythonExe = $pyPath
                $hasPython = $true
                break
            } elseif (-not $p.HasExited) {
                try { $p.Kill() } catch {}
            }
        } catch { }
    }

    if ($OnlyIfMissing -and $hasKobold -and $hasTagger -and $hasTags -and $hasPython) { return }

    $dlg = New-Object System.Windows.Window
    $dlg.Title = "Prompt Designer - Optional Components"
    $dlg.Width = 540
    $dlg.Height = 435
    $dlg.WindowStartupLocation = "CenterScreen"
    $dlg.ResizeMode = "NoResize"
    $dlg.Background = Get-Brush "#14141B"
    $dlg.Foreground = Get-Brush "#E6E6F0"
    if ($script:MainWindow -and $script:MainWindow.IsVisible) { $dlg.Owner = $script:MainWindow }

    $root = New-Object System.Windows.Controls.StackPanel
    $root.Margin = "18"

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = "Optional Components Setup"
    $title.FontSize = 16
    $title.FontWeight = "SemiBold"
    $title.Margin = "0,0,0,6"
    [void]$root.Children.Add($title)

    $sub = New-Object System.Windows.Controls.TextBlock
    $sub.Text = "Download missing third-party backends directly from their official sources, or skip to run in barebones mode. LLM (.gguf) models and ComfyUI are managed separately."
    $sub.FontSize = 11.5
    $sub.Foreground = Get-Brush "#A1A1B5"
    $sub.TextWrapping = "Wrap"
    $sub.Margin = "0,0,0,14"
    [void]$root.Children.Add($sub)

    $chkKobold = New-Object System.Windows.Controls.CheckBox
    $chkKobold.Content = if ($hasKobold) { "KoboldCPP (koboldcpp.exe) — Installed" } else { "KoboldCPP (koboldcpp.exe) — Missing (~630 MB, GitHub Release)" }
    $chkKobold.IsChecked = (-not $hasKobold)
    $chkKobold.IsEnabled = (-not $hasKobold)
    $chkKobold.Foreground = if ($hasKobold) { Get-Brush "#4ADE80" } else { Get-Brush "#E6E6F0" }
    $chkKobold.Margin = "0,0,0,8"
    [void]$root.Children.Add($chkKobold)

    $chkTagger = New-Object System.Windows.Controls.CheckBox
    $chkTagger.Content = if ($hasTagger) { "WD EVA02-Large Tagger v3 (model.onnx + CSV) — Installed" } else { "WD EVA02-Large Tagger v3 (model.onnx + CSV) — Missing (~1.2 GB, Hugging Face)" }
    $chkTagger.IsChecked = (-not $hasTagger)
    $chkTagger.IsEnabled = (-not $hasTagger)
    $chkTagger.Foreground = if ($hasTagger) { Get-Brush "#4ADE80" } else { Get-Brush "#E6E6F0" }
    $chkTagger.Margin = "0,0,0,10"
    [void]$root.Children.Add($chkTagger)

    $chkTags = New-Object System.Windows.Controls.CheckBox
    $chkTags.Content = if ($hasTags) { "Gelbooru Tag Archive (gelbooru_tags.jsonl) — Installed" } else { "Gelbooru Tag Archive (gelbooru_tags.jsonl) — Missing (~138 MB, Hugging Face)" }
    $chkTags.IsChecked = (-not $hasTags)
    $chkTags.IsEnabled = (-not $hasTags)
    $chkTags.Foreground = if ($hasTags) { Get-Brush "#4ADE80" } else { Get-Brush "#E6E6F0" }
    $chkTags.Margin = "0,0,0,8"
    [void]$root.Children.Add($chkTags)

    $chkPython = New-Object System.Windows.Controls.CheckBox
    $chkPython.Content = if ($hasPython) { "Python 3 (for image tagger) — Installed" } else { "Python 3.12 (for image tagger) — Missing (installs via winget)" }
    $chkPython.IsChecked = (-not $hasPython)
    $chkPython.IsEnabled = (-not $hasPython)
    $chkPython.Foreground = if ($hasPython) { Get-Brush "#4ADE80" } else { Get-Brush "#E6E6F0" }
    $chkPython.Margin = "0,0,0,14"
    [void]$root.Children.Add($chkPython)

    $statusLbl = New-Object System.Windows.Controls.TextBlock
    $statusLbl.Text = "Ready."
    $statusLbl.FontSize = 11
    $statusLbl.Foreground = Get-Brush "#A1A1B5"
    $statusLbl.TextWrapping = "Wrap"
    $statusLbl.Margin = "0,0,0,8"
    [void]$root.Children.Add($statusLbl)

    $prog = New-Object System.Windows.Controls.ProgressBar
    $prog.Height = 6
    $prog.Minimum = 0
    $prog.Maximum = 100
    $prog.Value = 0
    $prog.Background = Get-Brush "#262634"
    $prog.Margin = "0,0,0,16"
    [void]$root.Children.Add($prog)

    $chkDontAsk = New-Object System.Windows.Controls.CheckBox
    $chkDontAsk.Content = "Don't ask again on launch (reopen anytime in Settings)"
    $chkDontAsk.IsChecked = [bool]$script:Config.SuppressSetupPrompt
    $chkDontAsk.Foreground = Get-Brush "#A1A1B5"
    $chkDontAsk.Margin = "0,0,0,14"
    [void]$root.Children.Add($chkDontAsk)

    $btnRow = New-Object System.Windows.Controls.StackPanel
    $btnRow.Orientation = "Horizontal"
    $btnRow.HorizontalAlignment = "Right"

    $darkBtnTemplate = [System.Windows.Markup.XamlReader]::Parse('<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" TargetType="Button"><Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="5" Padding="{TemplateBinding Padding}"><ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" /></Border><ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Opacity" Value="0.88" /></Trigger><Trigger Property="IsPressed" Value="True"><Setter TargetName="Bd" Property="Opacity" Value="0.75" /></Trigger><Trigger Property="IsEnabled" Value="False"><Setter TargetName="Bd" Property="Background" Value="#23232E" /><Setter TargetName="Bd" Property="BorderBrush" Value="#343446" /><Setter Property="Foreground" Value="#707085" /></Trigger></ControlTemplate.Triggers></ControlTemplate>')

    $btnDownload = New-SmallButton -Text "Download Selected" -BgHex "#5B3FD9" -Height 30 -Padding "14,2"
    $btnDownload.Template = $darkBtnTemplate
    $btnDownload.Margin = "0,0,8,0"
    $btnDownload.IsEnabled = ((-not $hasKobold) -or (-not $hasTagger) -or (-not $hasTags) -or (-not $hasPython))

    $btnClose = New-SmallButton -Text "Continue" -BgHex "#2A2A38" -Height 30 -Padding "14,2"
    $btnClose.Template = $darkBtnTemplate
    [void]$btnRow.Children.Add($btnDownload)
    [void]$btnRow.Children.Add($btnClose)
    [void]$root.Children.Add($btnRow)

    $dlg.Content = $root

    $DownloadFile = {
        param([string]$Url, [string]$DestPath, [string]$Label)
        $destDir = Split-Path -Parent $DestPath
        if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
        $tmpPath = "$DestPath.tmp"
        if (Test-Path -LiteralPath $tmpPath) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }

        $statusLbl.Text = "Downloading $Label..."
        $dlg.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "curl.exe"
        $psi.Arguments = "-fL --retry 2 -o `"$tmpPath`" `"$Url`""
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)

        while (-not $proc.HasExited) {
            $dlg.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
            Start-Sleep -Milliseconds 120
        }

        if ($proc.ExitCode -eq 0 -and (Test-Path -LiteralPath $tmpPath) -and (Get-Item -LiteralPath $tmpPath).Length -gt 0) {
            Move-Item -LiteralPath $tmpPath -Destination $DestPath -Force
            return $true
        } else {
            if (Test-Path -LiteralPath $tmpPath) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }
            return $false
        }
    }

    $btnDownload.Add_Click({
        $tasks = @()
        if ($chkKobold.IsEnabled -and [bool]$chkKobold.IsChecked) {
            $tasks += @{
                Label = "koboldcpp.exe"
                Url   = "https://github.com/LostRuins/koboldcpp/releases/latest/download/koboldcpp.exe"
                Dest  = $koboldExe
            }
        }
        if ($chkTagger.IsEnabled -and [bool]$chkTagger.IsChecked) {
            $tasks += @{
                Label = "selected_tags.csv"
                Url   = "https://huggingface.co/SmilingWolf/wd-eva02-large-tagger-v3/resolve/main/selected_tags.csv"
                Dest  = $csvPath
            }
            $tasks += @{
                Label = "model.onnx (WD EVA02 v3)"
                Url   = "https://huggingface.co/SmilingWolf/wd-eva02-large-tagger-v3/resolve/main/model.onnx"
                Dest  = $onnxPath
            }
        }
        if ($chkTags.IsEnabled -and [bool]$chkTags.IsChecked) {
            $tasks += @{
                Label = "gelbooru_tags.jsonl"
                Url   = "https://huggingface.co/datasets/DraconicDragon/Gelbooru-Tags-Full_2026-06-11/resolve/main/gelbooru_tags_2026-06-11.jsonl"
                Dest  = $jsonlPath
            }
        }
        $installPython = ($chkPython.IsEnabled -and [bool]$chkPython.IsChecked)

        if ($tasks.Count -eq 0 -and -not $installPython) {
            $statusLbl.Text = "No items selected."
            return
        }

        $btnDownload.IsEnabled = $false
        $btnClose.IsEnabled = $false
        $prog.IsIndeterminate = $true
        $okCount = 0

        for ($i = 0; $i -lt $tasks.Count; $i++) {
            $t = $tasks[$i]
            if (& $DownloadFile -Url $t.Url -DestPath $t.Dest -Label "$($t.Label) ($($i + 1)/$($tasks.Count))") {
                $okCount++
            } else {
                $statusLbl.Text = "Failed to download $($t.Label)."
                break
            }
        }

        if ($okCount -eq $tasks.Count -and $installPython) {
            $statusLbl.Text = "Installing Python 3.12 via winget..."
            $dlg.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
            $wingetCmd = Get-Command "winget" -ErrorAction SilentlyContinue
            if ($wingetCmd) {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $wingetCmd.Source
                $psi.Arguments = "install -e --id Python.Python.3.12 --accept-package-agreements --accept-source-agreements"
                $psi.UseShellExecute = $false
                $psi.CreateNoWindow = $true
                $pPy = [System.Diagnostics.Process]::Start($psi)
                while (-not $pPy.HasExited) {
                    $dlg.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
                    Start-Sleep -Milliseconds 150
                }
                if ($pPy.ExitCode -eq 0) {
                    $okCount++
                    $statusLbl.Text = "Installing onnxruntime-gpu via pip..."
                    $dlg.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
                    $pyExe = ""
                    foreach ($scanRoot in @(
                        (Join-Path $env:LOCALAPPDATA "Programs\Python"),
                        "C:\Program Files",
                        "C:\"
                    )) {
                        if (Test-Path -LiteralPath $scanRoot) {
                            $hit = Get-ChildItem -LiteralPath $scanRoot -Filter "Python3*" -Directory -ErrorAction SilentlyContinue |
                                Sort-Object Name -Descending |
                                ForEach-Object { Join-Path $_.FullName "python.exe" } |
                                Where-Object { Test-Path -LiteralPath $_ } |
                                Select-Object -First 1
                            if ($hit) { $pyExe = $hit; break }
                        }
                    }
                    if (-not $pyExe) {
                        $cmdInfo = Get-Command "python" -ErrorAction SilentlyContinue
                        if ($cmdInfo -and $cmdInfo.Source) { $pyExe = $cmdInfo.Source }
                    }
                    if ($pyExe) {
                        $psiPip = New-Object System.Diagnostics.ProcessStartInfo
                        $psiPip.FileName = $pyExe
                        $psiPip.Arguments = "-m pip install --upgrade `"onnxruntime-gpu[cuda,cudnn]`" numpy pillow"
                        $psiPip.UseShellExecute = $false
                        $psiPip.CreateNoWindow = $true
                        $pPip = [System.Diagnostics.Process]::Start($psiPip)
                        while (-not $pPip.HasExited) {
                            $dlg.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
                            Start-Sleep -Milliseconds 150
                        }
                    }
                    $tasks += @{ Label = "Python 3.12" }
                } else {
                    $statusLbl.Text = "winget Python install returned code $($pPy.ExitCode). Opening python.org..."
                    Start-Process "https://www.python.org/downloads/windows/"
                }
            } else {
                $statusLbl.Text = "winget not found. Opened python.org in your browser to install Python."
                Start-Process "https://www.python.org/downloads/windows/"
            }
        } elseif ($okCount -eq $tasks.Count -and $chkTagger.IsEnabled -and [bool]$chkTagger.IsChecked) {
            $pyExe = if (-not [string]::IsNullOrWhiteSpace($script:ResolvedPythonExe) -and (Test-Path -LiteralPath $script:ResolvedPythonExe)) {
                $script:ResolvedPythonExe
            } else {
                ""
            }
            if (-not $pyExe) {
                foreach ($scanRoot in @(
                    (Join-Path $env:LOCALAPPDATA "Programs\Python"),
                    "C:\Program Files",
                    "C:\"
                )) {
                    if (Test-Path -LiteralPath $scanRoot) {
                        $hit = Get-ChildItem -LiteralPath $scanRoot -Filter "Python3*" -Directory -ErrorAction SilentlyContinue |
                            Sort-Object Name -Descending |
                            ForEach-Object { Join-Path $_.FullName "python.exe" } |
                            Where-Object { Test-Path -LiteralPath $_ } |
                            Select-Object -First 1
                        if ($hit) { $pyExe = $hit; break }
                    }
                }
            }
            if (-not $pyExe) {
                $cmdInfo = Get-Command "python" -ErrorAction SilentlyContinue
                if ($cmdInfo -and $cmdInfo.Source) { $pyExe = $cmdInfo.Source }
            }
            if ($pyExe) {
                $statusLbl.Text = "Ensuring onnxruntime-gpu is installed..."
                $dlg.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
                foreach ($pipArgs in @("-m pip uninstall -y onnxruntime", "-m pip install --upgrade `"onnxruntime-gpu[cuda,cudnn]`" numpy pillow")) {
                    $psiPip = New-Object System.Diagnostics.ProcessStartInfo
                    $psiPip.FileName = $pyExe
                    $psiPip.Arguments = $pipArgs
                    $psiPip.UseShellExecute = $false
                    $psiPip.CreateNoWindow = $true
                    $pPip = [System.Diagnostics.Process]::Start($psiPip)
                    while (-not $pPip.HasExited) {
                        $dlg.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
                        Start-Sleep -Milliseconds 150
                    }
                }
            }
        }

        $prog.IsIndeterminate = $false
        if ($okCount -eq $tasks.Count) {
            $prog.Value = 100
            $statusLbl.Text = "Done! Downloaded $okCount file(s)."
            $statusLbl.Foreground = Get-Brush "#4ADE80"
            $script:Config.SuppressSetupPrompt = [bool]$chkDontAsk.IsChecked
            Save-AppConfig $script:Config
            [System.Windows.MessageBox]::Show(
                "Downloaded $okCount file(s).`r`n`r`nPrompt Designer will now restart to initialize the new dependencies.",
                "Prompt Designer - Restart Required",
                "OK",
                "Information"
            ) | Out-Null
            $dlg.Close()
            if ($script:MainWindow -and $script:MainWindow.IsVisible) {
                $script:MainWindow.Close()
            }
            $exePath = Join-Path $script:RootDir "Prompt Designer.exe"
            if (Test-Path -LiteralPath $exePath) {
                Start-Process -FilePath $exePath -WorkingDirectory $script:RootDir
            }
            exit 0
        } else {
            $statusLbl.Foreground = Get-Brush "#F87171"
            $btnDownload.IsEnabled = $true
        }
        $btnClose.IsEnabled = $true
    })

    $btnClose.Add_Click({
        $script:Config.SuppressSetupPrompt = [bool]$chkDontAsk.IsChecked
        Save-AppConfig $script:Config
        $dlg.Close()
    })

    [void]$dlg.ShowDialog()
}

if (-not [bool]$script:Config.SuppressSetupPrompt) {
    Show-SetupComponentsDialog -OnlyIfMissing
}

    [void]$script:MainWindow.ShowDialog()
} catch {
    [System.Windows.MessageBox]::Show(
        "Unexpected runtime error:`r`n$($_.Exception.Message)`r`n`r`n$($_.ScriptStackTrace)",
        "Prompt Designer - Runtime Error",
        "OK",
        "Error"
    ) | Out-Null
}
