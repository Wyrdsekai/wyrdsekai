# Wyrdsekai management CLI — Windows (PowerShell)
#
# Windows counterpart to bin/wyrd (the bash management CLI shipped in the
# .deb/.pkg). bin/wyrd is ~9800 lines of bash full of Linux-isms (systemd,
# /etc paths, lsof, stat -c) that don't translate 1:1; this port covers the
# full-peer surface (W9): lifecycle, config, inference + model index, backup/
# restore, naming admin (whoami/contacts/zones/blocks/safety), federation,
# recipes/journal/library, login/logout, uninstall/purge — see `wyrd help`.
# i18n: strings for the ported commands go through _T (scripts\i18n\
# wyrd_<locale>.json, en fallback per key).
#
# NOT yet ported to Windows (honest stubs — use a Linux/macOS node, or the
# REST API on :7070):
#   daemon / relay-server / rendezvous / web / reseed / embed-migrate /
#   embedding-model / verify-release / residency / connect / bond /
#   issue / voice / reset / nuke
#
# Conf + data dir mirror the bash CLI's model:
#   DATA_DIR  = $env:WYRDSEKAI_DATA_DIR, else %USERPROFILE%\.wyrdsekai
#   CONF      = $DATA_DIR\wyrdsekai.conf  (KEY=VALUE, one per line)
# The installed Wyrdsekai.exe (jpackage launcher) already carries the JVM
# --add-opens / --enable-native-access options baked at build time, and
# NatsServerManager auto-starts the bundled app\nats-server.exe, so a Windows
# "start" is just: load conf into the environment and run the launcher.

[CmdletBinding()]
param(
    [Parameter(Position = 0)] [string] $Command = "help",
    [Parameter(Position = 1, ValueFromRemainingArguments = $true)] [string[]] $Rest
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
# A verb with no arguments leaves $Rest null, and strict mode throws on $null.Count
# (found on 0.3.2 install test: `wyrd version` failed). Normalise once here.
if ($null -eq $Rest) { $Rest = @() }

# ── Paths ───────────────────────────────────────────────────────────────────
# jpackage layout: staged files (jars, nats-server.exe, FIRST_ENCOUNTER.md,
# and this script) land in <Install>\app\ ; the launcher Wyrdsekai.exe sits at
# <Install>\ (one level up). Dev layout: everything side-by-side. Resolve both.
$AppDir = $PSScriptRoot
if (Test-Path (Join-Path $AppDir "Wyrdsekai.exe")) {
    $InstallDir = $AppDir
} elseif (Test-Path (Join-Path (Split-Path $AppDir -Parent) "Wyrdsekai.exe")) {
    $InstallDir = Split-Path $AppDir -Parent
} else {
    $InstallDir = $AppDir
}
$ServerExe = Join-Path $InstallDir "Wyrdsekai.exe"

if ($env:WYRDSEKAI_DATA_DIR) {
    $DataDir = $env:WYRDSEKAI_DATA_DIR
} else {
    $DataDir = Join-Path $env:USERPROFILE ".wyrdsekai"
}
$ConfFile = Join-Path $DataDir "wyrdsekai.conf"
$PidFile  = Join-Path $DataDir ".wyrd-server.pid"
$LogFile  = Join-Path $DataDir "server.log"
$ErrFile  = Join-Path $DataDir "server.err.log"

# Where the JVM side writes its rolling log. logback.xml resolves
# ${WYRDSEKAI_LOG_DIR:-logs} — a RELATIVE default — so left unset, every
# Java-backed subcommand drops a logs\ directory into whatever directory the
# operator happens to be standing in, and one elevated run leaves an
# Administrator-owned wyrdsekai.log that later ordinary runs cannot open.
# Logback treats a failed appender as a CONFIGURATION error and dumps ~60 lines
# of internal status plus a stack trace over the command's real output.
# Pin it to one absolute per-user path. This mirrors bin/wyrd on Linux/macOS —
# the same bug existed on both and has to be fixed in both, because these are
# two independent CLI implementations of the same contract.
if (-not $env:WYRDSEKAI_LOG_DIR) {
    $stateRoot = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { Join-Path $env:USERPROFILE "AppData\Local" }
    $env:WYRDSEKAI_LOG_DIR = Join-Path $stateRoot "Wyrdsekai\logs"
}
New-Item -ItemType Directory -Path $env:WYRDSEKAI_LOG_DIR -Force -ErrorAction SilentlyContinue | Out-Null

# Local inference (llama.cpp) — bootstrapped by `wyrd inference install`.
# Mirrors the .deb (bundled CPU llama-server) / .pkg (MLX) local-first model:
# Windows ships no binary in the .msi (keeps it lean), but `wyrd inference
# install` GPU-detects and pulls the matching llama.cpp Windows build so the
# companion thinks locally out of the box — same as every other platform.
$LlamaDir       = Join-Path $DataDir "llama"
$LlamaServerExe = Join-Path $LlamaDir "llama-server.exe"
$ModelsDir      = Join-Path $DataDir "models"
$VectorsDir     = Join-Path $DataDir "vectors\v8"
$LlamaPidFile   = Join-Path $DataDir ".llama-server.pid"
$VoicePidFile   = Join-Path $DataDir ".llama-server-voice.pid"
$LlamaLog       = Join-Path $DataDir ".llama-server.log"
$VoiceLog       = Join-Path $DataDir ".llama-server-voice.log"

$RestPort  = 7070
$DrivePort = 8200
$VoicePort = 8201
# Context sizes — same as the Linux containers (16384/16384). The old 8192 drive
# could not fit a coding-backend request (~10k tokens, 0.2.2 first-install test);
# the voice default is halved for RAM: two 4B servers on one consumer GPU.
$DriveCtx = if ($env:WYRDSEKAI_DRIVE_CTX) { $env:WYRDSEKAI_DRIVE_CTX } else { "16384" }
$VoiceCtx = if ($env:WYRDSEKAI_VOICE_CTX) { $env:WYRDSEKAI_VOICE_CTX } else { "8192" }
# llama-server keeps a host-RAM prompt cache that defaults to 8 GiB PER server; cap it.
$CacheRam = if ($env:WYRDSEKAI_LLAMA_CACHE_RAM) { $env:WYRDSEKAI_LLAMA_CACHE_RAM } else { "1024" }

# llama.cpp release source + model fallback chain (mirrors bin/wyrd setup)
$LlamaRepo      = "ggml-org/llama.cpp"
$ModelPrimary   = "https://wyrdsekai.org/models/wyrdsekai-3.5-4b-v10-q4km.gguf"
$ModelFallback  = "https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/main/Qwen3.5-4B-Q4_K_M.gguf"
# Default V8 voice vectors + scales (matches bin/wyrd's v8_default)
$V8Default = @(
    @{ File = "anti_defiance.gguf";          Scale = 0.15 },
    @{ File = "es_register_hold.gguf";        Scale = 0.20 },
    @{ File = "refusal_stability.gguf";       Scale = 0.20 },
    @{ File = "first_person_presence.gguf";   Scale = 0.15 }
)

# Coding backend — goose is the default (Rust binary, tri-platform; with the
# default provider=openai → local llama-server it is local-free and tool-uses
# the model reliably where pi did not). Recipes dispatch through it, so a
# first-class Windows node bootstraps it exactly like .deb/.pkg do at setup.
$GooseRepo    = "aaif-goose/goose"   # repo moved block/goose -> aaif-goose/goose
$GooseTag     = "v1.50.1"            # pinned floor (matches coding-cli-bundle/manifest.json)
$CodeZaikuRepo = "Wyrdsekai/codezaiku"
$CodeZaikuTag  = "v0.3.10"            # pinned floor (matches coding-cli-bundle/manifest.json)
$CodeZaikuDir  = Join-Path $DataDir "coding-cli-bundle\codezaiku"
# The tarball carries its own top-level codezaiku/ dir, so the launcher lands
# nested — same shape BackendExecutableResolver searches on the Java side.
$CodeZaikuBat  = Join-Path $CodeZaikuDir "codezaiku\bin\codezaiku.bat"
$GooseDir     = Join-Path $DataDir "coding-cli-bundle\goose"
$GooseExe     = Join-Path $GooseDir "goose.exe"

# Web search — metasearch (mat-1/metasearch2, Rust/axum; Searxng-API-compatible:
# /search?q=...&format=json on :8888). The Linux .deb bundles it as a service;
# the Windows node bootstraps the same binary so search is local + Docker-free.
# DuckDuckGo keyless fallback always works without this; metasearch lifts news
# + result quality to parity with Searxng.
$MetasearchDir  = Join-Path $DataDir "metasearch"
$MetasearchExe  = Join-Path $MetasearchDir "metasearch.exe"
$MetasearchPort = 8888
$MetasearchPid  = Join-Path $DataDir ".metasearch.pid"
$MetasearchLog  = Join-Path $DataDir ".metasearch.log"
# Windows binary source: a cross-compiled metasearch.exe (mat-1/metasearch2).
# Bundled in the .msi (app\bin) when present; else fetched from this URL.
# Set WYRDSEKAI_METASEARCH_WIN_URL to a published metasearch.exe (or .zip) to
# enable `wyrd search install` to pull it (mirrors the model-repo override).
$MetasearchWinUrl = $env:WYRDSEKAI_METASEARCH_WIN_URL

# Oracle forecasting sidecar (oracle-core, pure-python Flask on :7073). The .msi
# bundles the wheel at app\share\oracle ; `wyrd oracle bootstrap` pip-installs it
# into $DataDir\.venv-oracle and `wyrd oracle start` runs oracle-server. The Java
# zone (OracleBridge) auto-connects on :7073 health — no flag, sidecar-reachability
# gated. Mirrors the .deb (systemd unit) / .pkg (LaunchDaemon). Needs python3 on
# PATH; absent → bootstrap no-ops with a hint and the zone runs without forecasting.
$OracleVenv    = Join-Path $DataDir ".venv-oracle"
$OracleExe     = Join-Path $OracleVenv "Scripts\oracle-server.exe"
$OracleDataDir = Join-Path $DataDir "oracle"
$OraclePort    = 7073
$OraclePidFile = Join-Path $DataDir ".oracle.pid"
$OracleLog     = Join-Path $DataDir ".oracle.log"

# ── Output helpers ───────────────────────────────────────────────────────────
function Write-Info  { param($m) Write-Host "[wyrd] $m" }
function Write-Ok    { param($m) Write-Host "[ok]   $m" -ForegroundColor Green }
function Write-Warn2 { param($m) Write-Host "[warn] $m" -ForegroundColor Yellow }
function Write-Err2  { param($m) Write-Host "[err]  $m" -ForegroundColor Red }

# ── i18n (_T — parity with bin/wyrd's _t) ─────────────────────────────────────
# Loads scripts/i18n/wyrd_<locale>.json — staged in the .msi payload at
# app\scripts\i18n, or at the repo root in a dev checkout. Locale resolution:
# WYRDSEKAI_LOCALE, then WYRDSEKAI_LANG, then the Windows UI culture; normalized
# to en|es|ja (anything else falls back to en). Lookup is per-key: active locale
# first, then the English catalog, then the key itself — the user always sees
# SOMETHING, never silence. {0},{1},... are filled from the remaining args. The
# ${GREEN}/${NC} ANSI tokens some catalog strings carry are stripped (coloring on
# Windows is the Write-* helpers' job, not inline escapes).
function Resolve-WyrdLocale {
    $l = $env:WYRDSEKAI_LOCALE
    if (-not $l) { $l = $env:WYRDSEKAI_LANG }
    if (-not $l) { try { $l = (Get-Culture).TwoLetterISOLanguageName } catch { $l = "en" } }
    $l = ([string]$l).ToLower()
    $l = ($l -split '[._-]')[0]
    if ($l -in @('en','es','ja')) { return $l }
    return 'en'
}

function Resolve-WyrdI18nDir {
    foreach ($d in @((Join-Path $AppDir "scripts\i18n"),
                     (Join-Path $InstallDir "scripts\i18n"),
                     (Join-Path $AppDir "..\..\scripts\i18n"))) {
        if (Test-Path (Join-Path $d "wyrd_en.json")) { return $d }
    }
    return $null
}

$script:WyrdLocale  = Resolve-WyrdLocale
$script:WyrdI18nDir = Resolve-WyrdI18nDir
$script:I18nCat     = $null   # active-locale catalog (hashtable key -> string), lazy-loaded
$script:I18nCatEn   = $null   # English fallback catalog

function Import-I18nCatalog {
    param([string]$Locale)
    if (-not $script:WyrdI18nDir) { return @{} }
    $p = Join-Path $script:WyrdI18nDir "wyrd_$Locale.json"
    if (-not (Test-Path $p)) { return @{} }
    $h = @{}
    try {
        $obj = Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($prop in $obj.PSObject.Properties) { $h[$prop.Name] = [string]$prop.Value }
    } catch { return @{} }
    return $h
}

function _T {
    param(
        [Parameter(Mandatory = $true, Position = 0)] [string] $Key,
        [Parameter(Position = 1, ValueFromRemainingArguments = $true)] [string[]] $TArgs = @()
    )
    if ($null -eq $script:I18nCat) { $script:I18nCat = Import-I18nCatalog -Locale $script:WyrdLocale }
    if ($null -eq $script:I18nCatEn) {
        if ($script:WyrdLocale -eq 'en') { $script:I18nCatEn = $script:I18nCat }
        else { $script:I18nCatEn = Import-I18nCatalog -Locale 'en' }
    }
    $val = $null
    if ($script:I18nCat.ContainsKey($Key))       { $val = $script:I18nCat[$Key] }
    elseif ($script:I18nCatEn.ContainsKey($Key)) { $val = $script:I18nCatEn[$Key] }
    if ($null -eq $val) { $val = $Key }
    for ($i = 0; $i -lt $TArgs.Count; $i++) {
        $val = $val.Replace('{' + $i + '}', [string]$TArgs[$i])
    }
    foreach ($tok in @('${GREEN}','${YELLOW}','${RED}','${CYAN}','${NC}')) {
        $val = $val.Replace($tok, '')
    }
    return $val
}

# ── models-index.json (release model index — parity with bin/wyrd _models_index) ──
# The RELEASE index of blessed model material (pinned HF revisions + sha256).
# Staged at app\models-index.json by build-msi.ps1; repo root in dev checkouts.
# models-manifest.jsonl = what THIS node actually has (when, hash, source);
# model-history.jsonl = the audit trail of swaps.
function Get-ModelsIndexPath {
    foreach ($f in @((Join-Path $AppDir "models-index.json"),
                     (Join-Path $InstallDir "models-index.json"),
                     (Join-Path $AppDir "..\..\models-index.json"))) {
        if (Test-Path $f) { return $f }
    }
    return $null
}

function Get-ModelsIndex {
    $p = Get-ModelsIndexPath
    if (-not $p) { return $null }
    try { return (Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-IndexModel {
    param([string]$Id)
    $idx = Get-ModelsIndex
    if (-not $idx) { return $null }
    return ($idx.models | Where-Object { $_.id -eq $Id } | Select-Object -First 1)
}

# Null-safe property read on JSON objects (PSCustomObject) — Set-StrictMode makes
# bare access on an absent property a terminating error, so every optional field
# in REST/index payloads goes through here.
# The hub's HTTPS, pinned: a server counts as the hub only when its certificate chains to the household
# CA with the given SHA-256 fingerprint. Names are not checked: the pin is the identity. The check is
# compiled C#: Windows PowerShell runs a certificate callback on a thread with no runspace, where a
# script block cannot run, and pwsh 7's web cmdlets never call ServicePointManager's.
function Initialize-WyrdHubHttps {
    if ('WyrdHubHttps' -as [type]) { return }
    $refs = @{}
    if ($PSVersionTable.PSEdition -ne 'Core') {
        Add-Type -AssemblyName System.Net.Http
        $refs.ReferencedAssemblies = 'System.Net.Http'
    }
    Add-Type @refs -TypeDefinition @'
using System;
using System.Net.Http;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;

public static class WyrdHubHttps {
    // "OK <days left>", "BADCERT <why>" or "DOWN <why>" for HTTPS on host:port.
    public static string Probe(string host, int port, string caSha256, int timeoutMs) {
        string pin = Pin(caSha256);
        X509Certificate2 served = null;
        string refused = null;
        try {
            using (TcpClient tcp = new TcpClient()) {
                if (!tcp.ConnectAsync(host, port).Wait(timeoutMs)) return "DOWN timeout";
                tcp.ReceiveTimeout = timeoutMs;
                tcp.SendTimeout = timeoutMs;
                RemoteCertificateValidationCallback check = delegate (object sender, X509Certificate cert, X509Chain presented, SslPolicyErrors errors) {
                    if (cert == null) { refused = "no certificate"; return false; }
                    served = new X509Certificate2(cert);
                    refused = Refusal(served, presented, pin);
                    return refused == null;
                };
                using (SslStream tls = new SslStream(tcp.GetStream(), false, check)) {
                    tls.AuthenticateAsClient(host, null, Protocols(), false);
                    return "OK " + (int)Math.Floor((served.NotAfter.ToUniversalTime() - DateTime.UtcNow).TotalDays);
                }
            }
        } catch (Exception e) {
            if (refused != null) return "BADCERT " + refused;
            while (e.InnerException != null) e = e.InnerException;
            return "DOWN " + e.GetType().Name;
        }
    }

    // POSTs JSON and returns the answer's body. The body is sent only after the certificate checks out,
    // so a household key never reaches another server. Throws on a refused certificate, no answer, or a
    // status other than 2xx.
    public static string PostJson(string url, string json, string caSha256, int timeoutMs) {
        string pin = Pin(caSha256);
        using (HttpClientHandler handler = new HttpClientHandler()) {
            handler.SslProtocols = Protocols();
            handler.ServerCertificateCustomValidationCallback = delegate (HttpRequestMessage m, X509Certificate2 cert, X509Chain presented, SslPolicyErrors errors) {
                return cert != null && Refusal(cert, presented, pin) == null;
            };
            using (HttpClient http = new HttpClient(handler)) {
                http.Timeout = TimeSpan.FromMilliseconds(timeoutMs);
                http.DefaultRequestHeaders.ExpectContinue = false;
                using (HttpResponseMessage answer = http.PostAsync(url, new StringContent(json, Encoding.UTF8, "application/json")).GetAwaiter().GetResult()) {
                    string body = answer.Content.ReadAsStringAsync().GetAwaiter().GetResult();
                    if (!answer.IsSuccessStatusCode) throw new HttpRequestException("HTTP " + (int)answer.StatusCode);
                    return body;
                }
            }
        }
    }

    // Null when the served certificate chains to the pinned CA and is in date; otherwise why not.
    static string Refusal(X509Certificate2 served, X509Chain presented, string pin) {
        using (X509Chain chain = new X509Chain()) {
            chain.ChainPolicy.RevocationMode = X509RevocationMode.NoCheck;
            chain.ChainPolicy.VerificationFlags = X509VerificationFlags.AllowUnknownCertificateAuthority;
            if (presented != null) {
                foreach (X509ChainElement el in presented.ChainElements) chain.ChainPolicy.ExtraStore.Add(el.Certificate);
                chain.ChainPolicy.ExtraStore.AddRange(presented.ChainPolicy.ExtraStore);
            }
            chain.Build(served);
            int n = chain.ChainElements.Count;
            if (n < 2 || Sha256(chain.ChainElements[n - 1].Certificate.RawData) != pin) return "issued by " + served.Issuer;
            foreach (X509ChainStatus st in chain.ChainStatus) {
                if (st.Status != X509ChainStatusFlags.UntrustedRoot && st.Status != X509ChainStatusFlags.NoError) return st.Status.ToString();
            }
            return null;
        }
    }

    // TLS 1.2 on .NET Framework, whose default may still be TLS 1.0; the system's choice elsewhere.
    static SslProtocols Protocols() {
        return Environment.Version.Major < 5 ? SslProtocols.Tls12 : SslProtocols.None;
    }

    static string Pin(string fingerprint) {
        return (fingerprint ?? "").Replace(":", "").Trim().ToLowerInvariant();
    }

    static string Sha256(byte[] data) {
        using (SHA256 sha = SHA256.Create()) {
            return BitConverter.ToString(sha.ComputeHash(data)).Replace("-", "").ToLowerInvariant();
        }
    }
}
'@
}

# "OK <days left>", "BADCERT <why>" or "DOWN <why>" for HTTPS on this node's $Port, as the bash doctor reports it.
function Test-HubHttps {
    param([string]$Fingerprint, [int]$Port, [int]$TimeoutMs = 4000)
    Initialize-WyrdHubHttps
    return [WyrdHubHttps]::Probe('127.0.0.1', $Port, $Fingerprint, $TimeoutMs)
}

# POSTs $Body (JSON) to $Uri on the hub pinned by $Fingerprint and returns the answer as an object. Throws
# when the certificate is not the household's (the body is never sent), on no answer, or on a non-2xx status.
function Invoke-PinnedHubPost {
    param([string]$Uri, [string]$Body, [string]$Fingerprint, [int]$TimeoutSec = 20)
    Initialize-WyrdHubHttps
    $answer = [WyrdHubHttps]::PostJson($Uri, $Body, $Fingerprint, $TimeoutSec * 1000)
    if ([string]::IsNullOrWhiteSpace($answer)) { return $null }
    return ($answer | ConvertFrom-Json)
}

function Get-JProp {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -ne $Obj) {
        $p = $Obj.PSObject.Properties[$Name]
        if ($p -and $null -ne $p.Value) { return $p.Value }
    }
    return $Default
}

function Add-ModelManifestRecord {
    param([string]$File, [string]$Id, [string]$Version, [string]$SourceUrl)
    if (-not (Test-Path $File)) { return }
    try {
        New-Item -ItemType Directory -Force -Path $ModelsDir | Out-Null
        $sha = (Get-FileHash $File -Algorithm SHA256).Hash.ToLower()
        $ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        $rec = '{"v":1,"file":"' + (Split-Path $File -Leaf) + '","id":"' + $Id + '","version":"' + $Version +
               '","sha256":"' + $sha + '","source_url":"' + $SourceUrl + '","recorded_at":"' + $ts + '"}'
        Add-Content -Path (Join-Path $ModelsDir "models-manifest.jsonl") -Value $rec
    } catch { Write-Warn2 "manifest record failed: $_" }
}

# Where an index entry's file lives on this node: adapters beside the brain
# (adapters\brain\<local_file>), everything else under models\ (parity with bin/wyrd).
# An index entry's download addresses in order: the pinned Hugging Face link, the entry's url, its
# mirror on wyrdsekai.org (parity with bin/wyrd _index_urls). Each is tried until one delivers a file
# whose sha256 matches the index.
function Get-ModelUrls {
    param($Model)
    $urls = @()
    $repo = [string](Get-JProp $Model 'hf_repo'); $rev = [string](Get-JProp $Model 'hf_revision'); $pf = [string](Get-JProp $Model 'published_file')
    if ($repo -and $rev -and $pf) { $urls += "https://huggingface.co/$repo/resolve/$rev/$pf" }
    foreach ($k in @('url', 'mirror_url')) { $u = [string](Get-JProp $Model $k); if ($u -and ($urls -notcontains $u)) { $urls += $u } }
    return $urls
}

# Fetch an index entry to $Dest.part, walking its addresses; a checksum mismatch discards the file and
# tries the next. Returns the address that delivered it, or $null.
function Invoke-IndexDownload {
    param($Model, [string]$Part)
    $sha = [string](Get-JProp $Model 'sha256')
    foreach ($u in (Get-ModelUrls $Model)) {
        Write-Info ("fetching from " + ($u -replace '^https://', ''))
        Remove-Item $Part -ErrorAction SilentlyContinue
        if (-not (Invoke-RobustDownload -Url $u -Dest $Part)) { Write-Warn2 ("mirror unavailable: " + ($u -replace '^https://', '')); continue }
        if ($sha) {
            $got = (Get-FileHash $Part -Algorithm SHA256).Hash.ToLower()
            if ($got -ne $sha.ToLower()) { Write-Warn2 ("checksum mismatch from " + ($u -replace '^https://', '') + ", discarding and trying next mirror"); Remove-Item $Part -ErrorAction SilentlyContinue; continue }
        }
        return $u
    }
    Remove-Item $Part -ErrorAction SilentlyContinue
    return $null
}

function Get-ModelLocalPath {
    param($Model)
    $lf = [string](Get-JProp $Model 'local_file')
    if (-not $lf) { return $null }
    if ([string](Get-JProp $Model 'kind') -eq 'adapter') { return (Join-Path $AdaptersDir ("brain\" + $lf)) }
    return (Join-Path $ModelsDir $lf)
}

# brain\work.gguf is the honesty adapter copied in under the working-turn name. When the
# honesty file is replaced and work.gguf was that same file, it follows; a work.gguf someone
# put there themselves is left alone.
function Sync-WorkAdapter {
    param([string]$New, [string]$Old)
    $work = Join-Path $AdaptersDir "brain\work.gguf"
    if (-not (Test-Path $work) -or -not (Test-Path $Old)) { return }
    try {
        if ((Get-FileHash $work -Algorithm SHA256).Hash -ne (Get-FileHash $Old -Algorithm SHA256).Hash) { return }
        Copy-Item -Force $New $work
        Write-Info (_T 'brain.setup.linked_work')
    } catch { Write-Warn2 "work adapter not refreshed: $_" }
}

function Add-ModelHistory {
    param([string]$Id, [string]$Action, [string]$Detail)
    try {
        New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
        $ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        $rec = '{"v":1,"id":"' + $Id + '","action":"' + $Action + '","detail":"' + $Detail + '","at":"' + $ts + '"}'
        Add-Content -Path (Join-Path $DataDir "model-history.jsonl") -Value $rec
    } catch { }
}

function Get-ManifestEntries {
    # Latest manifest record per file name (hashtable: file -> record object).
    $mf = Join-Path $ModelsDir "models-manifest.jsonl"
    $h = @{}
    if (Test-Path $mf) {
        foreach ($line in (Get-Content $mf -ErrorAction SilentlyContinue)) {
            if (-not $line -or -not $line.Trim()) { continue }
            try {
                $e = $line | ConvertFrom-Json
                $f = [string](Get-JProp $e 'file')
                if ($f) { $h[$f] = $e }
            } catch { }
        }
    }
    return $h
}

# ── REST API base + session token (parity with bin/wyrd login/logout) ─────────
function Get-ApiBase {
    if ($env:WYRDSEKAI_API_URL) { return $env:WYRDSEKAI_API_URL.TrimEnd('/') }
    $port = if ($env:WYRDSEKAI_PORT) { $env:WYRDSEKAI_PORT } else { $RestPort }
    return "http://localhost:$port"
}

function Get-SessionToken {
    # WYRDSEKAI_TOKEN env wins; else the file `wyrd login` persisted.
    if ($env:WYRDSEKAI_TOKEN) { return $env:WYRDSEKAI_TOKEN }
    $f = Join-Path $DataDir "session.token"
    if (Test-Path $f) {
        $t = Get-Content $f -Raw -ErrorAction SilentlyContinue
        if ($t) { return $t.Trim() }
    }
    return $null
}

# The login a call to this node's /api carries: the person's session, else the node's operator
# token, which the node honours only from this machine (2026-09-28: /api refuses calls without one).
function Get-ApiToken {
    $t = Get-SessionToken
    if ($t) { return $t }
    $op = Join-Path $DataDir "operator.token"
    if (Test-Path $op) {
        $o = Get-Content $op -Raw -ErrorAction SilentlyContinue
        if ($o) { return $o.Trim() }
    }
    return $null
}

# One call to this node's /api whose answer we read whatever its status: the code and the body,
# or code 0 when nothing answered. Windows PowerShell 5.1 has no -SkipHttpErrorCheck and throws
# on a 4xx; the body is then in ErrorDetails and the status on the response of the exception.
function Read-WyrdApi($Method, $Uri, $Token) {
    try {
        $r = Invoke-WebRequest -Method $Method -Uri $Uri -Headers @{ Authorization = "Bearer $Token" } -UseBasicParsing -TimeoutSec 20
        return @{ Code = [int]$r.StatusCode; Content = [string]$r.Content }
    } catch {
        $code = 0; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
        $body = ''; try { $body = [string]$_.ErrorDetails.Message } catch { }
        return @{ Code = $code; Content = $body }
    }
}

function Get-AdminHeaders {
    $h = @{}
    if ($env:WYRDSEKAI_ADMIN_TOKEN) { $h['X-Wyrdsekai-Admin-Token'] = $env:WYRDSEKAI_ADMIN_TOKEN }
    $t = Get-ApiToken
    if ($t) { $h['Authorization'] = "Bearer $t" }
    return $h
}

# Every Invoke-RestMethod / Invoke-WebRequest to this node's /api carries that login unless the
# call passes its own -Headers. Only this node's address gets it, never another service. (A
# $PSDefaultParameterValues block cannot see the -Uri value, so these are thin wrappers.)
function Get-WyrdApiLoginHeaders($a) {
    $uri = $null
    for ($i = 0; $i -lt $a.Count; $i++) {
        $x = "$($a[$i])"
        if ($x -ieq '-Headers') { return $null }
        if ($x -ieq '-Uri' -and $i + 1 -lt $a.Count) { $uri = [string]$a[$i + 1] }
    }
    if (-not $uri) { return $null }
    $port = if ($env:WYRDSEKAI_PORT) { $env:WYRDSEKAI_PORT } else { $RestPort }
    $local = $uri.StartsWith("$(Get-ApiBase)/api/") -or
        ($uri -match "^http://(localhost|127\.0\.0\.1):$port/(api/|metrics)") -or
        ($uri -match '^https://(localhost|127\.0\.0\.1):7443/api/')
    if (-not $local) { return $null }
    $t = Get-ApiToken
    if ($t) { return @{ Authorization = "Bearer $t" } }
    return $null
}
function Invoke-RestMethod {
    $h = Get-WyrdApiLoginHeaders $args
    if ($h) { Microsoft.PowerShell.Utility\Invoke-RestMethod @args -Headers $h }
    else { Microsoft.PowerShell.Utility\Invoke-RestMethod @args }
}
function Invoke-WebRequest {
    $h = Get-WyrdApiLoginHeaders $args
    if ($h) { Microsoft.PowerShell.Utility\Invoke-WebRequest @args -Headers $h }
    else { Microsoft.PowerShell.Utility\Invoke-WebRequest @args }
}

# ── Conf load/save (KEY=VALUE env file) ───────────────────────────────────────
function Get-Conf {
    $h = [ordered]@{}
    if (Test-Path $ConfFile) {
        foreach ($line in Get-Content $ConfFile) {
            $t = $line.Trim()
            if ($t -eq "" -or $t.StartsWith("#")) { continue }
            $eq = $t.IndexOf("=")
            if ($eq -lt 1) { continue }
            $h[$t.Substring(0, $eq).Trim()] = $t.Substring($eq + 1).Trim()
        }
    }
    return $h
}

function Set-ConfKey {
    param($Key, $Value)
    $lines = if (Test-Path $ConfFile) { Get-Content $ConfFile } else { @() }
    $found = $false
    $out = foreach ($line in $lines) {
        if ($line -match "^\s*$([regex]::Escape($Key))\s*=") { $found = $true; "$Key=$Value" } else { $line }
    }
    if (-not $found) { $out = @($out) + "$Key=$Value" }
    Set-Content -Path $ConfFile -Value $out -Encoding ASCII
}

# ── Java CLI bridge ─────────────────────────────────────────────────────────────
# The crypto-heavy relay/household operations (NKey enrollment, join redemption,
# zone-secret claim, deregister) live in ONE Java class, RelayNkeyAdminMain, that
# Linux/macOS (bin/wyrd) already shell into. Windows reuses the exact same jar —
# no PowerShell crypto. Resolve the bundled jpackage JRE (or a dev/PATH java),
# build the classpath from the staged jars, and run with $WYRDSEKAI_CONF pointed
# at our conf so Java reads/writes the right file.
function Resolve-WyrdJava {
    $candidates = @(
        (Join-Path $InstallDir "runtime\bin\java.exe"),
        "C:\tools\jdk25\bin\java.exe"
    )
    foreach ($j in $candidates) { if (Test-Path $j) { return $j } }
    $onPath = Get-Command java -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    return $null
}

function Invoke-WyrdJavaClass {
    param([string]$Class, [string[]]$JavaArgs = @())
    $java = Resolve-WyrdJava
    if (-not $java) {
        Write-Err2 "No Java runtime found (looked in $InstallDir\runtime\bin, C:\tools\jdk25, PATH)."
        return 2
    }
    # Jars are staged alongside this script in the jpackage app dir.
    $cp = Join-Path $AppDir "*"
    $jvm = @(
        "-Djava.net.preferIPv4Stack=true",
        "-Dpolyglot.engine.WarnInterpreterOnly=false",
        "--add-opens","java.base/java.lang.reflect=ALL-UNNAMED",
        "--add-opens","java.base/java.lang=ALL-UNNAMED",
        "--add-opens","java.base/sun.nio.ch=ALL-UNNAMED",
        "--enable-native-access=ALL-UNNAMED",
        "-cp",$cp,$Class
    )
    $prev = $env:WYRDSEKAI_CONF
    $env:WYRDSEKAI_CONF = $ConfFile
    try {
        & $java @jvm @JavaArgs
        return $LASTEXITCODE
    } finally {
        if ($null -eq $prev) { Remove-Item Env:\WYRDSEKAI_CONF -ErrorAction SilentlyContinue }
        else { $env:WYRDSEKAI_CONF = $prev }
    }
}

# Like Invoke-WyrdJavaClass, but streams the tool's stdout/stderr to the console
# via Write-Host and returns ONLY the exit code (a `$rc = Invoke-WyrdJavaClass ...`
# capture swallows the tool's stdout into $rc — fine for silent admin verbs, wrong
# for output-bearing ones like NamingAdminMain/StateDumpMain). -LibSubdir switches
# the classpath to app\lib\<subdir>\* (the per-module dists build-msi.ps1 stages:
# cli / daemon-desktop / wyrd-rendezvous) with fallback to the flat app dir.
function Invoke-WyrdJavaClassStream {
    param([string]$Class, [string[]]$JavaArgs = @(), [string]$LibSubdir = "")
    # Normalize: a $null $Rest wrapped via @($Rest) yields @($null), which would
    # splat as a bogus empty-string argv[0] to the Java tool. Strip nulls.
    $JavaArgs = @($JavaArgs | Where-Object { $null -ne $_ -and "$_" -ne "" })
    $java = Resolve-WyrdJava
    if (-not $java) {
        Write-Err2 "No Java runtime found (looked in $InstallDir\runtime\bin, C:\tools\jdk25, PATH)."
        return 2
    }
    $cp = Join-Path $AppDir "*"
    if ($LibSubdir) {
        $sub = Join-Path $AppDir "lib\$LibSubdir"
        if (Test-Path $sub) { $cp = Join-Path $sub "*" }
    }
    $jvm = @(
        "-Djava.net.preferIPv4Stack=true",
        "-Dpolyglot.engine.WarnInterpreterOnly=false",
        "--add-opens","java.base/java.lang.reflect=ALL-UNNAMED",
        "--add-opens","java.base/java.lang=ALL-UNNAMED",
        "--add-opens","java.base/sun.nio.ch=ALL-UNNAMED",
        "--enable-native-access=ALL-UNNAMED",
        "-cp",$cp,$Class
    )
    $prev = $env:WYRDSEKAI_CONF
    $env:WYRDSEKAI_CONF = $ConfFile
    # Relax EAP for the native call: with 2>&1 under EAP=Stop, PS 5.1 promotes any
    # stderr line to a terminating NativeCommandError (same trap as build-msi.ps1).
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $java @jvm @JavaArgs 2>&1 | ForEach-Object { Write-Host "$_" }
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEAP
        if ($null -eq $prev) { Remove-Item Env:\WYRDSEKAI_CONF -ErrorAction SilentlyContinue }
        else { $env:WYRDSEKAI_CONF = $prev }
    }
}

# ── Relay / household join (parity with bin/wyrd `do_relay`) ─────────────────────
# Member-node surface: join (direct token), the NKey lifecycle (register-nkey,
# re-enroll, re-register-existing, deregister), phone-invite, ssh-enable/disable —
# all forwarded to RelayNkeyAdminMain. status/disable/leave/legs are conf-native.
function Invoke-Relay {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }

    # Subcommands that forward verbatim to the Java entrypoint (args[0]=subcmd).
    $javaForwarded = @("join","register-nkey","re-enroll","re-register-existing",
                       "deregister","print-pubkey","phone-invite","ssh-enable",
                       "ssh-disable","claim","bind-zone","zone-add")
    if ($javaForwarded -contains $sub) {
        if ($sub -eq "join") { Write-Info "Joining relay-homed household..." }
        # Stream variant, NOT Invoke-WyrdJavaClass: these verbs print output
        # ("relay join OK — homed on …"), and the plain capture swallows that
        # output into $rc, so a SUCCESSFUL join was reported as "[err] relay
        # join failed" (observed live 2026-07-30 — registered fine server-side).
        $rc = Invoke-WyrdJavaClassStream -Class "org.wyrdsekai.server.RelayNkeyAdminMain" -JavaArgs $Rest
        if ($rc -eq 0) {
            if ($sub -in @("join","register-nkey","re-enroll")) {
                Write-Ok "Relay join/enroll complete. Apply: wyrd restart"
            }
            if ($sub -eq "ssh-disable") {
                # Parity with bin/wyrd (2026-07-30): disabling the tunnel must
                # clear everything the enablement created, not just the relay
                # record — the WYRDSEKAI_SSH_TUNNEL_* conf knobs and any key
                # material. ssh-enable regenerates all of it.
                if (Test-Path $ConfFile) {
                    $kept = Get-Content $ConfFile | Where-Object { $_ -notmatch '^\s*WYRDSEKAI_SSH_TUNNEL_' }
                    Set-Content -Path $ConfFile -Value $kept -Encoding ASCII
                }
                Remove-Item (Join-Path $DataDir "ssh_tunnel_key"), (Join-Path $DataDir "ssh_tunnel_key.pub"), `
                            (Join-Path $DataDir "jump_key"), (Join-Path $DataDir "jump_key.pub"), `
                            (Join-Path $DataDir "ssh_tunnel_known_hosts") -Force -ErrorAction SilentlyContinue
                Write-Ok "SSH-over-relay disabled - tunnel config and keys cleared."
            }
        } else {
            Write-Err2 "relay $sub failed (exit $rc)."
        }
        return
    }

    $conf = Get-Conf
    switch ($sub) {
        "status" {
            $enabled = if ($conf.Contains('WYRDSEKAI_RELAY_ENABLED')) { $conf['WYRDSEKAI_RELAY_ENABLED'] } else { "false" }
            if ($enabled -eq "true") {
                Write-Ok "Relay: enabled"
                $url = if ($conf.Contains('WYRDSEKAI_RELAY_URL')) { $conf['WYRDSEKAI_RELAY_URL'] } else { "(unset)" }
                $fp  = if ($conf.Contains('WYRDSEKAI_RELAY_FINGERPRINT')) { $conf['WYRDSEKAI_RELAY_FINGERPRINT'] } else { "(unset)" }
                Write-Host "  URL         : $url"
                Write-Host "  fingerprint : $fp"
                Write-Host "  NKey mode   : $(if ($conf.Contains('WYRDSEKAI_RELAY_USE_NKEY')) { $conf['WYRDSEKAI_RELAY_USE_NKEY'] } else { 'false' })"
                if ($url -match 'nats://([^:/]+):?(\d+)?') {
                    $h = $Matches[1]; $p = if ($Matches[2]) { [int]$Matches[2] } else { 4222 }
                    $ok = Test-NetConnection -ComputerName $h -Port $p -InformationLevel Quiet -WarningAction SilentlyContinue
                    Write-Host ("  reachable   : {0}" -f $(if ($ok) { "yes ($h`:$p)" } else { "NO ($h`:$p)" }))
                }
                # SSH-over-relay: show HOW to connect, not just a flag (parity
                # with bin/wyrd, 2026-07-30 — the assigned port was previously
                # only in the ssh-enable output and the conf).
                if ($conf.Contains('WYRDSEKAI_SSH_TUNNEL_ENABLED') -and $conf['WYRDSEKAI_SSH_TUNNEL_ENABLED'] -eq 'true') {
                    $stHost  = if ($conf.Contains('WYRDSEKAI_SSH_TUNNEL_RELAY_HOST'))  { $conf['WYRDSEKAI_SSH_TUNNEL_RELAY_HOST'] }  else { '?' }
                    $stCPort = if ($conf.Contains('WYRDSEKAI_SSH_TUNNEL_RELAY_PORT'))  { $conf['WYRDSEKAI_SSH_TUNNEL_RELAY_PORT'] }  else { '2222' }
                    $stRPort = if ($conf.Contains('WYRDSEKAI_SSH_TUNNEL_REMOTE_PORT')) { $conf['WYRDSEKAI_SSH_TUNNEL_REMOTE_PORT'] } else { '?' }
                    $stTopo  = if ($conf.Contains('WYRDSEKAI_SSH_TUNNEL_TOPOLOGY'))    { $conf['WYRDSEKAI_SSH_TUNNEL_TOPOLOGY'] }    else { 'port' }
                    Write-Host ""
                    Write-Host "  SSH-over-relay: enabled (topology: $stTopo, your port: $stRPort)"
                    if ($stTopo -eq 'jump') {
                        Write-Host "    Connect with:  ssh -J wyrd-tunnel@$stHost`:$stCPort -p $stRPort <your-zone-account>@127.0.0.1"
                    } else {
                        Write-Host "    Connect with:  ssh -p $stRPort <your-zone-account>@$stHost"
                    }
                }
            } else {
                Write-Warn2 "Relay: disabled."
                Write-Host "  Join one with: wyrd relay join <wyrdjoin://...>"
                Write-Host "  Or self-serve on a commons relay: wyrd relay join <host> --fingerprint <fp>"
                Write-Host "  (the fingerprint is published on the relay's web page)"
                Write-Host "  (A same-LAN household needs NO relay — just point WYRDSEKAI_NATS_URL at the hub.)"
            }
        }
        "disable" {
            Set-ConfKey -Key "WYRDSEKAI_RELAY_ENABLED" -Value "false"
            Write-Ok "Relay disabled. Apply: wyrd restart"
        }
        "leave" {
            # Relay legs as {suffix → fields}: leg 0 is unsuffixed, then _2._N.
            $legFields = @("URL","USER","TOKEN","FINGERPRINT","VISIBILITY","REGISTRATION_URL")
            $legs = [System.Collections.Generic.List[object]]::new()
            foreach ($sfx in @("","_2","_3","_4","_5","_6","_7","_8","_9")) {
                if (-not $conf.Contains("WYRDSEKAI_RELAY_URL$sfx")) { continue }
                $leg = [ordered]@{}
                foreach ($f in $legFields) { if ($conf.Contains("WYRDSEKAI_RELAY_$f$sfx")) { $leg[$f] = $conf["WYRDSEKAI_RELAY_$f$sfx"] } }
                $legs.Add($leg)
            }
            $leaveUrl = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            $targets = if ($leaveUrl) { @($legs | Where-Object { $_["URL"] -eq $leaveUrl }) } else { @($legs) }
            if ($leaveUrl -and $targets.Count -eq 0) {
                Write-Warn2 "No configured relay leg matched URL: $leaveUrl (see: wyrd relay legs)"
                return
            }
            # Remove each leg's registration on the relay itself (NKey-signed, or the leg's
            # password proof) while its settings are still on file.
            foreach ($leg in $targets) {
                if (-not $leg["REGISTRATION_URL"]) {
                    Write-Warn2 "No registration address on file for $($leg['URL']); the relay's record goes when the relay's clean-up removes it."
                    continue
                }
                $dArgs = @("deregister","--registration-url",$leg["REGISTRATION_URL"])
                if ($leg["FINGERPRINT"]) { $dArgs += @("--fingerprint",$leg["FINGERPRINT"]) }
                $rcD = Invoke-WyrdJavaClassStream -Class "org.wyrdsekai.server.RelayNkeyAdminMain" -JavaArgs $dArgs
                if ($rcD -eq 0) { Write-Ok "Removed this zone's registration on $($leg['REGISTRATION_URL'])." }
                else { Write-Warn2 "The relay at $($leg['REGISTRATION_URL']) did not confirm the removal; its record goes when the relay's clean-up removes it." }
            }
            if ($leaveUrl) {
                # Rewrite the remaining legs densely (leg 0, then _2.._N) so the Java reader sees no gap.
                $kept = @($legs | Where-Object { $_["URL"] -ne $leaveUrl })
                $lines = if (Test-Path $ConfFile) { Get-Content $ConfFile } else { @() }
                $lines = @($lines | Where-Object { $_ -notmatch '^\s*WYRDSEKAI_RELAY_(URL|USER|TOKEN|FINGERPRINT|VISIBILITY|REGISTRATION_URL)(_\d+)?\s*=' })
                $n = 0
                foreach ($leg in $kept) {
                    $sfx = if ($n -eq 0) { "" } else { "_$($n + 1)" }
                    foreach ($f in $legFields) { if ($leg.Contains($f)) { $lines += "WYRDSEKAI_RELAY_$f$sfx=$($leg[$f])" } }
                    $n++
                }
                if ($kept.Count -eq 0) { $lines = @($lines | Where-Object { $_ -notmatch '^\s*WYRDSEKAI_RELAY_ENABLED\s*=' }) }
                Set-Content -Path $ConfFile -Value $lines -Encoding ASCII
                Write-Ok "Left relay leg $leaveUrl (remaining legs renumbered). Apply: wyrd restart"
                return
            }
            # If SSH-over-relay is enabled, tear it down FIRST — while the
            # relay credentials still authorize the signed ssh-disable
            # (parity with bin/wyrd, found live 2026-07-30: leaving stripped
            # WYRDSEKAI_RELAY_* but left the tunnel enablement in play).
            $confNow = Get-Conf
            if ($confNow.Contains('WYRDSEKAI_SSH_TUNNEL_ENABLED') -and $confNow['WYRDSEKAI_SSH_TUNNEL_ENABLED'] -eq 'true') {
                Write-Info "SSH-over-relay is enabled - disabling it before leaving..."
                Invoke-WyrdJavaClass -Class "org.wyrdsekai.server.RelayNkeyAdminMain" -JavaArgs @("ssh-disable") | Out-Null
            }
            if ($targets.Count -eq 0) {
                Write-Info "Deregistering from relay (best-effort)..."
                Invoke-WyrdJavaClass -Class "org.wyrdsekai.server.RelayNkeyAdminMain" -JavaArgs @("deregister") | Out-Null
            }
            if (Test-Path $ConfFile) {
                $kept = Get-Content $ConfFile | Where-Object { $_ -notmatch '^\s*WYRDSEKAI_(RELAY|SSH_TUNNEL)_' }
                Set-Content -Path $ConfFile -Value $kept -Encoding ASCII
            }
            Remove-Item (Join-Path $DataDir "ssh_tunnel_key"), (Join-Path $DataDir "ssh_tunnel_key.pub"), `
                        (Join-Path $DataDir "jump_key"), (Join-Path $DataDir "jump_key.pub"), `
                        (Join-Path $DataDir "ssh_tunnel_known_hosts") -Force -ErrorAction SilentlyContinue
            Write-Ok "Left relay; stripped relay + ssh-tunnel config. Apply: wyrd restart"
        }
        { $_ -in @("legs","list-legs") } {
            Write-Host "Relay legs:"
            if ($conf.Contains('WYRDSEKAI_RELAY_URL')) { Write-Host ("  [0] {0}" -f $conf['WYRDSEKAI_RELAY_URL']) }
            $conf.Keys | Where-Object { $_ -match '^WYRDSEKAI_RELAY_URL_(\d+)$' } | Sort-Object | ForEach-Object {
                $n = $Matches[1]; Write-Host ("  [$n] {0}" -f $conf[$_])
            }
        }
        default {
            Write-Host "usage: wyrd relay <subcommand>"
            Write-Host "  join <wyrdjoin://host:port/code.cafp> | <host[:port]> <code>   join a relay-homed household"
            Write-Host "  join <host> [--fingerprint <ca_fp>]                           self-serve on a commons relay"
            Write-Host "       (no invite code; the fingerprint comes from the relay's web page. Without it the"
            Write-Host "        relay's CA is pinned on first use and shown: compare it with the relay's page)"
            Write-Host "  status | disable | leave [<url>] | legs                       manage the relay legs"
            Write-Host "  bind-zone | zone-add <U...|hh-...>                            zone binding on the relay"
            Write-Host "  register-nkey <wyrdrelay://...> | re-enroll | re-register-existing | deregister"
            Write-Host "  print-pubkey | phone-invite | ssh-enable | ssh-disable | claim <owner-token>"
            Write-Host ""
            Write-Host "Note: a same-LAN household needs NO relay. Use 'wyrd discover' to find the hub,"
            Write-Host "      then 'wyrd config set WYRDSEKAI_NATS_URL nats://<hub-ip>:4222' + same WYRDSEKAI_ZONE_ID."
        }
    }
}

# Direct-LAN discovery (parity with `wyrd discover` / bin/wyrd MdnsDiscoveryMain).
function Invoke-Discover {
    Invoke-WyrdJavaClass -Class "org.wyrdsekai.core.config.MdnsDiscoveryMain" -JavaArgs @("--timeout","3000") | Out-Null
}

# Load conf into the current process environment (so the server inherits it).
function Import-ConfEnv {
    $conf = Get-Conf
    foreach ($k in $conf.Keys) {
        # Skip shell-expansion artifacts copied from a *nix conf (e.g. $(hostname))
        if ($conf[$k] -match '\$\(') { continue }
        Set-Item -Path "Env:$k" -Value $conf[$k]
    }
    # DATA_DIR always wins from our resolution
    $env:WYRDSEKAI_DATA_DIR = $DataDir
    # WYRDSEKAI_HOME = the install payload root (app\), where the full standalone
    # tree lives (scripts/, core/, rooms/, data/) — recipes + classifier Python
    # resolve their source-relative paths from here. Equivalent of the .pkg
    # plist's WorkingDirectory = /usr/local/wyrdsekai.
    $env:WYRDSEKAI_HOME = $AppDir
    # Put the bootstrapped goose binary on PATH so GooseRuntimeConfig's
    # PATH-based executable lookup ("goose") resolves for the server process.
    if ((Test-Path $GooseExe) -and ($env:PATH -notlike "*$GooseDir*")) {
        $env:PATH = "$GooseDir;$env:PATH"
    }
}

# ── Process helpers ───────────────────────────────────────────────────────────
function Get-ServerPid {
    if (Test-Path $PidFile) {
        $p = (Get-Content $PidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($p -and (Get-Process -Id $p -ErrorAction SilentlyContinue)) { return [int]$p }
    }
    # Fall back to scanning for the launcher process
    $proc = Get-Process Wyrdsekai -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($proc) { return $proc.Id }
    return $null
}

function Test-Health {
    try {
        $r = Invoke-WebRequest -Uri "http://127.0.0.1:$RestPort/health" -UseBasicParsing -TimeoutSec 4
        return ($r.StatusCode -eq 200)
    } catch { return $false }
}

function Test-PortListening {
    param([int]$Port = $RestPort)
    return [bool](Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
}

# ── Local inference (llama.cpp) bootstrap ──────────────────────────────────────
# Pick the right llama.cpp Windows build for this machine's GPU. All variants
# are real llama.cpp, so all support --control-vector-scaled (the V8 voice
# vectors) — that's why we bootstrap llama.cpp rather than lean on Ollama.
function Resolve-LlamaBackend {
    # Returns @{ Backend = 'cuda'|'vulkan'|'cpu'; CudaVer = '13.3'|'12.4'|$null }
    $nvidia = $false
    $anyGpu = $false
    try {
        $vcs = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue
        foreach ($v in $vcs) {
            if ($v.Name -and $v.Name -notmatch 'Microsoft Basic|Remote Display') { $anyGpu = $true }
            if ($v.Name -match 'NVIDIA') { $nvidia = $true }
        }
    } catch {}

    if ($nvidia -and (Get-Command nvidia-smi -ErrorAction SilentlyContinue)) {
        # Parse the driver's max CUDA version to pick a compatible build.
        $cudaVer = "12.4"
        try {
            $smi = & nvidia-smi 2>$null | Out-String
            if ($smi -match 'CUDA Version:\s*([0-9]+)\.([0-9]+)') {
                $maj = [int]$Matches[1]; $min = [int]$Matches[2]
                if ($maj -gt 13 -or ($maj -eq 13 -and $min -ge 3)) { $cudaVer = "13.3" }
                elseif ($maj -ge 12) { $cudaVer = "12.4" }
            }
        } catch {}
        return @{ Backend = 'cuda'; CudaVer = $cudaVer }
    }
    if ($anyGpu) { return @{ Backend = 'vulkan'; CudaVer = $null } }
    return @{ Backend = 'cpu'; CudaVer = $null }
}

function Get-LatestLlamaAssets {
    # Query the GitHub releases API for the latest llama.cpp Windows assets.
    # Since 2026-08-25 llama.cpp's "latest" is a named release (v0.3.0) whose
    # only asset is nightly-tag.txt — a pointer to the current bNNNN build
    # release that carries the binaries. Follow the pointer; if that fails,
    # walk the most recent releases for one that has llama-* assets.
    $headers = @{ 'User-Agent' = 'wyrd-cli'; 'Accept' = 'application/vnd.github+json' }
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$LlamaRepo/releases/latest" -Headers $headers -TimeoutSec 30
    $hasBins = @($rel.assets | Where-Object { $_.name -like 'llama-*' }).Count -gt 0
    if (-not $hasBins) {
        $ptr = $rel.assets | Where-Object { $_.name -eq 'nightly-tag.txt' } | Select-Object -First 1
        if ($ptr) {
            try {
                $tag = (Invoke-RestMethod -Uri $ptr.browser_download_url -Headers @{ 'User-Agent' = 'wyrd-cli' } -TimeoutSec 30).ToString().Trim()
                if ($tag) {
                    Write-Info "llama.cpp release $($rel.tag_name) points at build $tag"
                    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$LlamaRepo/releases/tags/$tag" -Headers $headers -TimeoutSec 30
                    $hasBins = @($rel.assets | Where-Object { $_.name -like 'llama-*' }).Count -gt 0
                }
            } catch { Write-Warn2 "nightly-tag.txt lookup failed: $($_.Exception.Message)" }
        }
    }
    if (-not $hasBins) {
        $list = Invoke-RestMethod -Uri "https://api.github.com/repos/$LlamaRepo/releases?per_page=15" -Headers $headers -TimeoutSec 30
        $cand = $list | Where-Object { @($_.assets | Where-Object { $_.name -like 'llama-*bin-win-*' }).Count -gt 0 } | Select-Object -First 1
        if ($cand) { $rel = $cand }
    }
    return @{ Tag = $rel.tag_name; Assets = $rel.assets }
}

function Install-LlamaServer {
    param([string]$Backend, [string]$CudaVer, [switch]$Force)

    if ((Test-Path $LlamaServerExe) -and -not $Force) {
        Write-Ok "llama.cpp already installed → $LlamaDir (use 'inference install --force' to re-fetch)"
        if (-not (Get-Conf).Contains('WYRDSEKAI_LLAMA_BACKEND')) { Set-ConfKey -Key "WYRDSEKAI_LLAMA_BACKEND" -Value $Backend }
        return $true
    }

    $rel = Get-LatestLlamaAssets
    Write-Info "llama.cpp latest release: $($rel.Tag) (backend: $Backend$(if ($CudaVer) { " cuda-$CudaVer" }))"

    # Match the main runtime zip for the chosen backend.
    $wanted = switch ($Backend) {
        'cuda'   { "bin-win-cuda-$CudaVer-x64.zip" }
        'vulkan' { "bin-win-vulkan-x64.zip" }
        default  { "bin-win-cpu-x64.zip" }
    }
    # Anchor on the "llama-" prefix: the cudart companion is named
    # "cudart-llama-...bin-win-cuda-13.3-x64.zip" and would otherwise also match.
    $mainAsset = $rel.Assets | Where-Object { $_.name -like "llama-*$wanted" } | Select-Object -First 1
    if (-not $mainAsset) { Write-Err2 "No llama.cpp asset matching 'llama-*$wanted' in release $($rel.Tag)"; return $false }

    # CUDA builds need the cudart runtime DLLs from a companion zip.
    $cudartAsset = $null
    if ($Backend -eq 'cuda') {
        $cudartAsset = $rel.Assets | Where-Object { $_.name -like "*cudart*cuda-$CudaVer-x64.zip" } | Select-Object -First 1
        if (-not $cudartAsset) { Write-Warn2 "cudart-$CudaVer zip not found — CUDA build may fail to load DLLs" }
    }

    New-Item -ItemType Directory -Force -Path $LlamaDir | Out-Null
    $tmp = Join-Path $env:TEMP "wyrd-llama"
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $oldPP = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'  # PS5 progress bar slows downloads ~10x
    try {
        foreach ($a in @($mainAsset, $cudartAsset)) {
            if (-not $a) { continue }
            $zip = Join-Path $tmp $a.name
            $mb = [math]::Round($a.size / 1MB, 0)
            Write-Info "Downloading $($a.name) ($mb MB)..."
            Invoke-WebRequest -Uri $a.browser_download_url -OutFile $zip -TimeoutSec 1800
            Write-Info "Extracting $($a.name)..."
            Expand-Archive -Path $zip -DestinationPath $tmp -Force
            Remove-Item $zip -ErrorAction SilentlyContinue
        }
    } finally {
        $ProgressPreference = $oldPP
    }

    # llama.cpp zips sometimes nest binaries one level down; flatten everything
    # that looks like a runtime file into $LlamaDir.
    $bins = Get-ChildItem -Path $tmp -Recurse -Include *.exe, *.dll -ErrorAction SilentlyContinue
    foreach ($b in $bins) { Copy-Item $b.FullName -Destination (Join-Path $LlamaDir $b.Name) -Force }
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue

    if (-not (Test-Path $LlamaServerExe)) { Write-Err2 "llama-server.exe not found after extract"; return $false }
    Set-ConfKey -Key "WYRDSEKAI_LLAMA_BACKEND" -Value $Backend
    Write-Ok "llama.cpp installed → $LlamaDir"
    return $true
}

# Robust large-file download (parity with bin/wyrd's _download). Windows 10 1803+ ships
# the real curl.exe: --http1.1 dodges the "HTTP/2 stream CANCEL" that fails multi-GB GGUF
# pulls near the end; -C - RESUMES the .part on retry instead of restarting from 0%;
# --retry rides out transient drops. Falls back to Invoke-WebRequest where curl.exe is
# absent. Returns $true on success (dest present).
function Invoke-RobustDownload {
    param([string]$Url, [string]$Dest)
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        $part = "$Dest.part"
        & curl.exe -fL --http1.1 --retry 8 --retry-delay 3 --retry-all-errors -C - -o $part $Url
        if ($LASTEXITCODE -eq 0 -and (Test-Path $part)) { Move-Item -Force $part $Dest; return $true }
        Remove-Item $part -ErrorAction SilentlyContinue
        return $false
    }
    try { Invoke-WebRequest -Uri $Url -OutFile $Dest -TimeoutSec 3600; return (Test-Path $Dest) }
    catch { return $false }
}

function Install-Model {
    New-Item -ItemType Directory -Force -Path $ModelsDir | Out-Null
    $existing = Get-ChildItem -Path $ModelsDir -Filter *.gguf -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($existing) { Write-Ok "Model already present: $($existing.Name)"; return $true }

    # Model URL comes from models-index.json (release-pinned revision + sha256 —
    # model durability on Windows, W9); the legacy hardcoded URLs stay as fallback
    # for old payloads that shipped without the index.
    $sources = @()
    $cm = Get-IndexModel -Id "companion-4b"
    $cmUrl = [string](Get-JProp $cm 'url')
    if ($cmUrl) {
        $sources += @{ Url = $cmUrl; Id = "companion-4b"; Version = [string](Get-JProp $cm 'version' 'v10'); Sha = [string](Get-JProp $cm 'sha256') }
    } else {
        $sources += @{ Url = $ModelPrimary; Id = "companion-4b"; Version = "v10"; Sha = "" }
    }
    $sources += @{ Url = $ModelFallback; Id = "companion-4b"; Version = "upstream-fallback"; Sha = "" }

    $oldPP = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try {
        foreach ($src in $sources) {
            $name = Split-Path $src.Url -Leaf
            $dest = Join-Path $ModelsDir $name
            Write-Info "Pulling model $name (~2.6 GB)..."
            try {
                if (Invoke-RobustDownload -Url $src.Url -Dest $dest) {
                    if ((Test-Path $dest) -and (Get-Item $dest).Length -gt 100MB) {
                        if ($src.Sha) {
                            $got = (Get-FileHash $dest -Algorithm SHA256).Hash.ToLower()
                            if ($got -ne $src.Sha.ToLower()) {
                                Write-Warn2 "sha256 mismatch for $name (got $got, expected $($src.Sha)) - discarding, trying next source"
                                Remove-Item $dest -ErrorAction SilentlyContinue
                                continue
                            }
                            Write-Ok "sha256 verified against models-index.json"
                        }
                        Write-Ok "Model ready: $name"
                        # Node model manifest (data-durability, 2026-07-09) — parity with bin/wyrd.
                        Add-ModelManifestRecord -File $dest -Id $src.Id -Version $src.Version -SourceUrl $src.Url
                        return $true
                    }
                }
                Remove-Item $dest -ErrorAction SilentlyContinue
            } catch {
                Write-Warn2 "Pull from $name source failed; trying next..."
                Remove-Item $dest -ErrorAction SilentlyContinue
            }
        }
    } finally {
        $ProgressPreference = $oldPP
    }
    Write-Warn2 "Could not auto-pull a model. Drop a .gguf into $ModelsDir and re-run, or point WYRDSEKAI_LLAMA_URL at a remote node."
    return $false
}

function Sync-V8Vectors {
    # Copy V8 vectors bundled in the .msi (app\data\vectors\v8) into the data dir
    # where start resolves them. Idempotent.
    foreach ($src in @((Join-Path $AppDir "data\vectors\v8"), (Join-Path $InstallDir "data\vectors\v8"))) {
        if (Test-Path $src) {
            New-Item -ItemType Directory -Force -Path $VectorsDir | Out-Null
            Copy-Item -Path (Join-Path $src "*.gguf") -Destination $VectorsDir -Force -ErrorAction SilentlyContinue
            return
        }
    }
}

function Install-EmbeddingModel {
    # Embedding model — paraphrase-multilingual-MiniLM-L12-v2 (384-d, ~118MB).
    # Without it, EmbeddingService cold-starts and the classifier heads +
    # memory/library retrieval are unavailable. Mirrors bin/wyrd's three-tier
    # resolution: (1) already in models dir, (2) bundled in the .msi payload,
    # (3) HuggingFace download (Xenova mirror) as last resort.
    $onnx = "paraphrase-multilingual-MiniLM-L12-v2-q8.onnx"
    $tok  = "paraphrase-multilingual-MiniLM-L12-v2-tokenizer.json"
    $onnxDst = Join-Path $ModelsDir $onnx
    $tokDst  = Join-Path $ModelsDir $tok
    New-Item -ItemType Directory -Force -Path $ModelsDir | Out-Null

    if ((Test-Path $onnxDst) -and (Test-Path $tokDst)) {
        Write-Ok "Embedding model already present in $ModelsDir"
        return
    }
    # (2) bundled copy. share\embedding-models is the canonical bundle dir
    # (parity with the .deb /opt/wyrdsekai/share/embedding-models and .pkg;
    # staged by build-msi.ps1 from packaging\embedding-models) — probed FIRST so
    # offline installs never touch HuggingFace. The core-resources dirs are the
    # older staging spots, kept as fallback.
    foreach ($base in @((Join-Path $AppDir "share\embedding-models"),
                        (Join-Path $InstallDir "share\embedding-models"),
                        (Join-Path $AppDir "core\src\main\resources\models"),
                        (Join-Path $InstallDir "core\src\main\resources\models"),
                        (Join-Path $AppDir "models"))) {
        if (Test-Path (Join-Path $base $onnx)) {
            Copy-Item (Join-Path $base $onnx) $onnxDst -Force -ErrorAction SilentlyContinue
            if (Test-Path (Join-Path $base $tok)) { Copy-Item (Join-Path $base $tok) $tokDst -Force -ErrorAction SilentlyContinue }
            if (Test-Path $onnxDst) { Write-Ok "Embedding model installed from bundle ($base)"; break }
        }
    }
    # (3) HuggingFace download fallback — URL from models-index.json (pinned
    # revision, W9 model durability), hardcoded main-branch URL only when no
    # index is present.
    $embUrl = "https://wyrdsekai.org/models/paraphrase-multilingual-MiniLM-L12-v2-q8.onnx"
    $tokUrl = "https://wyrdsekai.org/models/paraphrase-multilingual-MiniLM-L12-v2-tokenizer.json"
    $em = Get-IndexModel -Id "embedding-paraphrase-l12"
    $emIdxUrl = [string](Get-JProp $em 'url')
    if ($emIdxUrl) { $embUrl = $emIdxUrl }
    # Use the index's explicit tokenizer_url. This used to RECONSTRUCT a HuggingFace URL
    # from hf_repo + hf_revision, which silently overrode the working URL set above — and
    # HuggingFace now answers 403 to plain HTTP for every Xet-backed file, ours included.
    # hf_repo/hf_revision record where the bytes CAME FROM; they are provenance, not a
    # download path, and must never be turned back into one.
    $emTokIdxUrl = [string](Get-JProp $em 'tokenizer_url')
    if ($emTokIdxUrl) { $tokUrl = $emTokIdxUrl }
    $oldPP = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try {
        if (-not (Test-Path $onnxDst)) {
            Write-Info "Downloading embedding model from HuggingFace (~118MB)..."
            try {
                if (Invoke-RobustDownload -Url $embUrl -Dest $onnxDst) {
                    if ((Test-Path $onnxDst) -and (Get-Item $onnxDst).Length -gt 50MB) { Write-Ok "Embedding ONNX ready" }
                    else { Remove-Item $onnxDst -ErrorAction SilentlyContinue; Write-Warn2 "Embedding ONNX download incomplete" }
                } else { Write-Warn2 "Embedding ONNX download incomplete" }
            } catch {
                Remove-Item $onnxDst -ErrorAction SilentlyContinue
                Write-Warn2 "Embedding ONNX download failed — retrieval/classifiers disabled until 'wyrd setup' re-runs with network"
            }
        }
        if (-not (Test-Path $tokDst)) {
            try {
                [void](Invoke-RobustDownload -Url $tokUrl -Dest $tokDst)
            } catch { Write-Warn2 "Embedding tokenizer download failed" }
        }
    } finally { $ProgressPreference = $oldPP }
}

function Resolve-ModelPath {
    if (-not (Test-Path $ModelsDir)) { return $null }
    $m = Get-ChildItem -Path $ModelsDir -Filter *.gguf -ErrorAction SilentlyContinue |
         Sort-Object { $_.Name -notlike "wyrdsekai*" }, Name | Select-Object -First 1
    if ($m) { return $m.FullName }
    return $null
}

function Invoke-InferenceInstall {
    param([string]$BackendOverride, [switch]$SkipModel, [switch]$Force)

    $resolved = if ($BackendOverride) { @{ Backend = $BackendOverride; CudaVer = "13.3" } } else { Resolve-LlamaBackend }
    Write-Info "Detected inference backend: $($resolved.Backend)$(if ($resolved.CudaVer -and $resolved.Backend -eq 'cuda') { " (CUDA $($resolved.CudaVer))" })"

    if (-not (Install-LlamaServer -Backend $resolved.Backend -CudaVer $resolved.CudaVer -Force:$Force)) { exit 1 }
    Sync-V8Vectors
    if (-not $SkipModel) { Install-Model | Out-Null }

    # Flip conf to local inference. Drive (9B) on :$DrivePort + 4B voice on :$VoicePort
    # (parity with macOS/Linux dual-inference). WYRDSEKAI_VOICE_ENABLED=true also
    # flips the Java voice-pass default ON (WyrdConfig.voiceEnabled), so the 9B's
    # content is re-voiced through the 4B.
    Set-ConfKey -Key "WYRDSEKAI_LLAMA_ENABLED" -Value "true"
    Set-ConfKey -Key "WYRDSEKAI_LLAMA_URL"     -Value "http://127.0.0.1:$DrivePort"
    Set-ConfKey -Key "WYRDSEKAI_VOICE_ENABLED" -Value "true"
    Set-ConfKey -Key "WYRDSEKAI_VOICE_URL"     -Value "http://127.0.0.1:$VoicePort"
    # Household inference auto-share: a GPU backend offers
    # its accelerator to household members by default (parity with bin/wyrd setup).
    if ($resolved.Backend -in @("cuda","vulkan")) {
        Set-ConfKey -Key "WYRDSEKAI_INFERENCE_HOUSEHOLD_SHARE" -Value "true"
        Write-Ok "GPU backend ($($resolved.Backend)) — household GPU sharing enabled."
    }
    Write-Ok "Local inference configured. Start it with: wyrd start"
}

# ── Coding backend (goose) bootstrap ───────────────────────────────────────────
# goose is the default coding backend (recipes dispatch through it). Mirrors the
# .deb/.pkg `wyrd setup` auto-install: fetch the upstream release, drop the binary
# in coding-cli-bundle/goose, and point it (provider=openai) at the local
# llama-server so it's local-free out of the box.
function Install-CodeZaiku {
    param([switch]$Force)
    # The MSI ships codezaiku pre-staged (bundled default as of 0.2.0); this
    # function exists for a data dir that predates that, or a --force refresh.
    if ((Test-Path $CodeZaikuBat) -and -not $Force) {
        Write-Ok "codezaiku already installed -> $CodeZaikuDir (use --force to re-fetch)"
        return $true
    }
    $headers = @{ 'User-Agent' = 'wyrd-cli'; 'Accept' = 'application/vnd.github+json' }
    $rel = $null
    foreach ($uri in @("https://api.github.com/repos/$CodeZaikuRepo/releases/tags/$CodeZaikuTag",
                       "https://api.github.com/repos/$CodeZaikuRepo/releases/latest")) {
        try { $rel = Invoke-RestMethod -Uri $uri -Headers $headers -TimeoutSec 30; break }
        catch { continue }
    }
    if (-not $rel) { Write-Err2 "Could not query $CodeZaikuRepo releases (network?)."; return $false }
    Write-Info "codezaiku release: $($rel.tag_name)"
    # One platform-independent tarball (JVM app; ships bin\codezaiku.bat).
    $asset = $rel.assets | Where-Object { $_.name -match '^codezaiku-.*\.tar\.gz$' } | Select-Object -First 1
    if (-not $asset) { Write-Err2 "No codezaiku tarball in release $($rel.tag_name)."; return $false }
    $sums  = $rel.assets | Where-Object { $_.name -eq 'SHA256SUMS' } | Select-Object -First 1

    New-Item -ItemType Directory -Force -Path $CodeZaikuDir | Out-Null
    $tmp = Join-Path $env:TEMP "wyrd-codezaiku"
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $oldPP = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try {
        $dl = Join-Path $tmp $asset.name
        $mb = [math]::Round($asset.size / 1MB, 0)
        Write-Info "Downloading $($asset.name) ($mb MB)..."
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $dl -TimeoutSec 1800
        # Verify against the release's OWN SHA256SUMS — same file the upstream
        # installer checks, so wyrd and codezaiku.org cannot disagree about
        # what a good artifact is. No SHA256SUMS in the release = no install.
        if (-not $sums) { Write-Err2 "Release has no SHA256SUMS - refusing to install unverified."; return $false }
        $sumsFile = Join-Path $tmp "SHA256SUMS"
        Invoke-WebRequest -Uri $sums.browser_download_url -OutFile $sumsFile -TimeoutSec 120
        $expected = (Get-Content $sumsFile | Where-Object { $_ -match [regex]::Escape($asset.name) } |
                     ForEach-Object { ($_ -split '\s+')[0] } | Select-Object -First 1)
        $actual = (Get-FileHash -Algorithm SHA256 $dl).Hash.ToLower()
        if (-not $expected -or $actual -ne $expected.ToLower()) {
            Write-Err2 "checksum mismatch for $($asset.name) - refusing to install."
            Write-Err2 "  expected $expected"
            Write-Err2 "  got      $actual"
            return $false
        }
        Write-Info "checksum verified"
        # Windows 10+ ships bsdtar as tar.exe.
        & tar -xzf $dl -C $CodeZaikuDir
        if ($LASTEXITCODE -ne 0) { Write-Err2 "tar extraction failed."; return $false }
    } finally {
        $ProgressPreference = $oldPP
        Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path $CodeZaikuBat)) {
        Write-Err2 "extracted, but $CodeZaikuBat is missing - upstream layout changed?"
        return $false
    }
    Set-Content -Path (Join-Path $CodeZaikuDir ".version") -Value ($rel.tag_name -replace '^v','') -Encoding ASCII
    Write-Ok "codezaiku installed  $CodeZaikuDir"
    return $true
}

function Install-Goose {
    param([switch]$Force)

    if ((Test-Path $GooseExe) -and -not $Force) {
        Write-Ok "goose already installed → $GooseDir (use 'coding install goose --force' to re-fetch)"
        return $true
    }

    $headers = @{ 'User-Agent' = 'wyrd-cli'; 'Accept' = 'application/vnd.github+json' }
    # Pin to the manifest floor, but fall back to latest if the tag is gone.
    $rel = $null
    foreach ($uri in @("https://api.github.com/repos/$GooseRepo/releases/tags/$GooseTag",
                       "https://api.github.com/repos/$GooseRepo/releases/latest")) {
        try { $rel = Invoke-RestMethod -Uri $uri -Headers $headers -TimeoutSec 30; break }
        catch { continue }
    }
    if (-not $rel) { Write-Err2 "Could not query $GooseRepo releases (network?)."; return $false }
    Write-Info "goose release: $($rel.tag_name)"

    # Match the Windows x64 asset. Upstream ships goose-x86_64-pc-windows-msvc.zip
    # plus a -cuda variant. Prefer the PLAIN msvc zip — goose talks to our
    # llama-server over HTTP, so it needs no CUDA of its own.
    $winZips = $rel.assets | Where-Object {
        $_.name -match 'windows' -and $_.name -match 'x86_64|x64|amd64' -and $_.name -match '\.zip$'
    }
    $asset = $winZips | Where-Object { $_.name -notmatch 'cuda' } | Select-Object -First 1
    if (-not $asset) { $asset = $winZips | Select-Object -First 1 }
    if (-not $asset) {
        # Last-ditch: any windows asset at all (.zip or .exe).
        $asset = $rel.assets | Where-Object { $_.name -match 'windows' } | Select-Object -First 1
    }
    if (-not $asset) {
        Write-Warn2 "No Windows goose asset in release $($rel.tag_name)."
        Write-Warn2 "Available: $(( $rel.assets | ForEach-Object { $_.name }) -join ', ')"
        Write-Warn2 "goose may not publish a Windows binary — the coding fallback chain (pi, …) still works, but recipes need goose. Revisit upstream."
        return $false
    }

    New-Item -ItemType Directory -Force -Path $GooseDir | Out-Null
    $tmp = Join-Path $env:TEMP "wyrd-goose"
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $oldPP = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try {
        $dl = Join-Path $tmp $asset.name
        $mb = [math]::Round($asset.size / 1MB, 0)
        Write-Info "Downloading $($asset.name) ($mb MB)..."
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $dl -TimeoutSec 1800
        if ($asset.name -match '\.zip$') {
            Write-Info "Extracting $($asset.name)..."
            Expand-Archive -Path $dl -DestinationPath $tmp -Force
        }
    } finally {
        $ProgressPreference = $oldPP
    }

    # Flatten goose.exe (and any sidecar DLLs) into $GooseDir.
    $exe = Get-ChildItem -Path $tmp -Recurse -Filter "goose*.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $exe) {
        # Some releases ship the bare binary as the downloaded file itself.
        $bare = Join-Path $tmp $asset.name
        if ($asset.name -match '\.exe$') { Copy-Item $bare (Join-Path $GooseDir "goose.exe") -Force }
    } else {
        Copy-Item $exe.FullName (Join-Path $GooseDir "goose.exe") -Force
        Get-ChildItem -Path $exe.DirectoryName -Filter *.dll -ErrorAction SilentlyContinue |
            ForEach-Object { Copy-Item $_.FullName (Join-Path $GooseDir $_.Name) -Force }
    }
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue

    if (-not (Test-Path $GooseExe)) { Write-Err2 "goose.exe not found after extract"; return $false }

    # Wire conf: provider=openai → local llama-server (keyless). Record the
    # actual loaded model name so the GOOSE_MODEL forwarded to the subprocess
    # matches what llama-server reports. Since 0.2.0 the bundled codezaiku is
    # the default coding backend on every platform (the server's preference
    # chain is codezaiku → goose → pi); pinning goose here overrode that on
    # Windows alone. Pin goose only when codezaiku is not on this box and
    # nothing is configured yet.
    $conf = Get-Conf
    $bundledBat = Join-Path $AppDir 'data\coding-cli-bundle\codezaiku\codezaiku\bin\codezaiku.bat'   # the .msi payload copy
    if (-not (Test-Path $CodeZaikuBat) -and -not (Test-Path $bundledBat) -and -not $conf.Contains('WYRDSEKAI_CODING_DEFAULT_BACKEND')) {
        Set-ConfKey -Key "WYRDSEKAI_CODING_DEFAULT_BACKEND" -Value "goose"
    }
    Set-ConfKey -Key "WYRDSEKAI_CODING_GOOSE_ENABLED"   -Value "true"
    Set-ConfKey -Key "WYRDSEKAI_CODING_GOOSE_PROVIDER"  -Value "openai"
    $model = Resolve-ModelPath
    if ($model) { Set-ConfKey -Key "WYRDSEKAI_CODING_GOOSE_MODEL" -Value (Split-Path $model -Leaf) }
    Write-Ok "goose installed → $GooseDir (fallback coding backend; provider=openai → local :$DrivePort)"
    return $true
}

function Invoke-Coding {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }
    switch ($sub) {
        "status" {
            Write-Host "Coding backend:"
            $conf = Get-Conf
            $def = if ($conf.Contains('WYRDSEKAI_CODING_DEFAULT_BACKEND')) { $conf['WYRDSEKAI_CODING_DEFAULT_BACKEND'] } else { "codezaiku (default)" }
            Write-Host "  default backend = $def"
            Write-Host ("  codezaiku       = {0}" -f $(if (Test-Path $CodeZaikuBat) { "installed ($CodeZaikuDir)" } else { "not installed - run 'wyrd coding install codezaiku'" }))
            Write-Host ("  goose           = {0}" -f $(if (Test-Path $GooseExe) { "installed ($GooseDir)" } else { "not installed - run 'wyrd coding install goose'" }))
            if ($conf.Contains('WYRDSEKAI_CODING_GOOSE_MODEL')) { Write-Host "  goose model     = $($conf['WYRDSEKAI_CODING_GOOSE_MODEL'])" }
        }
        "install" {
            $what = if ($Rest.Count -ge 2) { $Rest[1] } else { "codezaiku" }
            $force = $Rest -contains '--force'
            New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
            # NOTE deliberately NOT running Invoke-Setup here: installing one
            # coding backend used to trigger the ENTIRE first-run setup
            # (118MB embedding model, inference bootstrap). Asking for a
            # backend gets you a backend; `wyrd setup` remains its own step.
            switch ($what) {
                'codezaiku' { if (-not (Install-CodeZaiku -Force:$force)) { exit 1 } }
                'goose'     { if (-not (Install-Goose -Force:$force)) { exit 1 } }
                { $_ -in 'claude-sdk','gemini-cli','cline','continue','opencode' } {
                    $pkg = @{ 'claude-sdk'='@anthropic-ai/claude-code'; 'gemini-cli'='@google/gemini-cli';
                              'cline'='cline'; 'continue'='@continuedev/cli'; 'opencode'='opencode-ai' }[$what]
                    if (Get-Command npm -ErrorAction SilentlyContinue) {
                        Write-Info "npm install -g $pkg ..."
                        & npm install -g $pkg
                        if ($LASTEXITCODE -ne 0) { Write-Err2 "npm install failed."; exit 1 }
                        Write-Ok "$what installed via npm"
                    } else {
                        Write-Err2 "$what is npm-distributed and npm is not on PATH. Install Node.js first (winget install OpenJS.NodeJS.LTS)."
                        exit 2
                    }
                }
                default { Write-Err2 "Installable on Windows: codezaiku (default), goose, claude-sdk, gemini-cli, cline, continue, opencode. openhands needs Docker; devin is config-only."; exit 2 }
            }
        }
        "update" {
            # CodeZaiku updates itself (its update contract): we ask its own updater, never unpack over its folder.
            $what = if ($Rest.Count -ge 2) { $Rest[1] } else { "codezaiku" }
            if ($what -ne 'codezaiku') { Write-Err2 "On Windows, 'wyrd coding update' asks codezaiku to update itself; reinstall others with 'wyrd coding install <backend> --force'."; exit 2 }
            if (-not (Test-Path $CodeZaikuBat)) { Write-Err2 "CodeZaiku is not installed here (wyrd coding install codezaiku)."; exit 1 }
            Invoke-SiblingUpdate 'CodeZaiku' $CodeZaikuBat 'Wyrdsekai/codezaiku' '--version'
        }
        "use" {
            if ($Rest.Count -lt 2) { Write-Err2 "usage: wyrd coding use <backend>"; exit 2 }
            $b = $Rest[1] -replace '[^A-Za-z0-9_-]',''
            New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
            Set-ConfKey 'WYRDSEKAI_CODING_DEFAULT_BACKEND' $b
            Write-Ok "coding backend -> $b  ($ConfFile)"
            Write-Info "Restart to apply:  wyrd restart"
        }
        default { Write-Err2 "usage: wyrd coding [status|install <backend> [--force]|update codezaiku|use <backend>]"; exit 2 }
    }
}

# ── Web search (metasearch) bootstrap ──────────────────────────────────────────
function Resolve-MetasearchSource {
    # Prefer a binary bundled in the .msi payload (app\bin or install\bin).
    foreach ($d in @((Join-Path $AppDir "bin"), (Join-Path $InstallDir "bin"))) {
        $cand = Join-Path $d "metasearch.exe"
        if (Test-Path $cand) { return @{ Kind = "bundled"; Path = $cand } }
    }
    if ($MetasearchWinUrl) { return @{ Kind = "url"; Path = $MetasearchWinUrl } }
    return $null
}

function Install-Metasearch {
    param([switch]$Force)
    if ((Test-Path $MetasearchExe) -and -not $Force) {
        Write-Ok "metasearch already installed → $MetasearchDir (use 'search install --force' to re-fetch)"
        return $true
    }
    $src = Resolve-MetasearchSource
    if (-not $src) {
        Write-Warn2 "No metasearch.exe available (not bundled in .msi, and WYRDSEKAI_METASEARCH_WIN_URL unset)."
        Write-Warn2 "Web search still works via the DuckDuckGo keyless fallback; metasearch adds Searxng-quality news/results."
        Write-Warn2 "Provide a cross-compiled metasearch.exe (mat-1/metasearch2) via that env var or the .msi to enable it."
        return $false
    }
    New-Item -ItemType Directory -Force -Path $MetasearchDir | Out-Null
    if ($src.Kind -eq "bundled") {
        Copy-Item $src.Path $MetasearchExe -Force
        Write-Ok "metasearch installed from .msi payload → $MetasearchDir"
    } else {
        $oldPP = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
        try {
            $tmp = Join-Path $env:TEMP ("wyrd-metasearch-" + (Split-Path $src.Path -Leaf))
            Write-Info "Downloading metasearch from $($src.Path)..."
            Invoke-WebRequest -Uri $src.Path -OutFile $tmp -TimeoutSec 900
            if ($src.Path -match '\.zip$') {
                $ex = Join-Path $env:TEMP "wyrd-metasearch-ex"; New-Item -ItemType Directory -Force -Path $ex | Out-Null
                Expand-Archive -Path $tmp -DestinationPath $ex -Force
                $found = Get-ChildItem -Path $ex -Recurse -Filter "metasearch*.exe" | Select-Object -First 1
                if ($found) { Copy-Item $found.FullName $MetasearchExe -Force }
                Remove-Item $ex -Recurse -Force -ErrorAction SilentlyContinue
            } else {
                Copy-Item $tmp $MetasearchExe -Force
            }
            Remove-Item $tmp -ErrorAction SilentlyContinue
        } finally { $ProgressPreference = $oldPP }
    }
    if (-not (Test-Path $MetasearchExe)) { Write-Err2 "metasearch.exe not present after install"; return $false }
    # Point the companion's web-search at it.
    Set-ConfKey -Key "WYRDSEKAI_SEARXNG_URL" -Value "http://localhost:$MetasearchPort"
    Write-Ok "metasearch installed → $MetasearchDir (WYRDSEKAI_SEARXNG_URL=http://localhost:$MetasearchPort)"
    return $true
}

function Start-Metasearch {
    if (-not (Test-Path $MetasearchExe)) { return $false }
    if (Get-LlamaPid -File $MetasearchPid) { Write-Ok "metasearch already running"; return $true }
    # metasearch (mat-1/metasearch2) defaults to 0.0.0.0:28019. Pin it to :8888
    # (matching WYRDSEKAI_SEARXNG_URL) via an explicit config.toml passed as arg.
    # Partial config — all other fields fall back to serde defaults, EXCEPT api:
    # metasearch2's JSON API (`?format=json`, the Searxng-compatible surface the
    # Java WebSearchService consumes) defaults OFF and 403s without `api = true`.
    $cfg = Join-Path $MetasearchDir "config.toml"
    # Rewrite when absent or when an older config lacks the api flag (pre-fix files
    # pinned only `bind`, which left the JSON API returning 403 Forbidden).
    if ((-not (Test-Path $cfg)) -or -not (Select-String -Path $cfg -Pattern '^\s*api\s*=' -Quiet)) {
        Set-Content -Path $cfg -Value "bind = `"127.0.0.1:$MetasearchPort`"`napi = true" -Encoding ASCII
    }
    $p = Start-Process -FilePath $MetasearchExe -ArgumentList "`"$cfg`"" -WorkingDirectory $MetasearchDir `
        -RedirectStandardOutput $MetasearchLog -RedirectStandardError "$MetasearchLog.err" `
        -PassThru -WindowStyle Hidden
    Set-Content -Path $MetasearchPid -Value $p.Id -Encoding ASCII
    Write-Info "metasearch started (pid $($p.Id)) → http://localhost:$MetasearchPort"
    return $true
}

function Stop-Metasearch {
    # NB: do not name this $pid — that collides with the read-only automatic
    # $PID variable, so the assignment throws and the process is never killed.
    $msPid = Get-LlamaPid -File $MetasearchPid
    if ($msPid) { Stop-Process -Id $msPid -Force -ErrorAction SilentlyContinue; Remove-Item $MetasearchPid -ErrorAction SilentlyContinue }
}

function Invoke-Search {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }
    switch ($sub) {
        "status" {
            $conf = Get-Conf
            Write-Host "Web search:"
            Write-Host ("  metasearch       = {0}" -f $(if (Test-Path $MetasearchExe) { "installed ($MetasearchDir)" } else { "not installed (DuckDuckGo fallback active)" }))
            Write-Host ("  SEARXNG_URL      = {0}" -f $(if ($conf.Contains('WYRDSEKAI_SEARXNG_URL')) { $conf['WYRDSEKAI_SEARXNG_URL'] } else { "(unset → DuckDuckGo fallback)" }))
            if (Test-Path $MetasearchExe) {
                Write-Host ("  :$MetasearchPort running     = {0}" -f $(if (Get-LlamaPid -File $MetasearchPid) { "yes" } else { "no (run 'wyrd search start')" }))
            }
        }
        "install" {
            $force = $Rest -contains '--force'
            New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
            if (-not (Test-Path $ConfFile)) { Invoke-Setup }
            Install-Metasearch -Force:$force | Out-Null
        }
        "start" { if (Install-Metasearch) { Start-Metasearch | Out-Null } }
        "stop"  { Stop-Metasearch; Write-Ok "metasearch stopped." }
        default { Write-Err2 "usage: wyrd search [status|install [--force]|start|stop]"; exit 2 }
    }
}

# ── llama-server lifecycle ─────────────────────────────────────────────────────
function Get-LlamaPid {
    param([string]$File)
    if (Test-Path $File) {
        $p = (Get-Content $File -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($p -and (Get-Process -Id $p -ErrorAction SilentlyContinue)) { return [int]$p }
    }
    return $null
}

# ── Serving profile `single-sparse`: one large sparse model serves every lane ──
# Parity with bin/wyrd (_serving_profile / plan_brain_residency / _start_brain_compose).
# Opt-in through WYRDSEKAI_SERVING_PROFILE=single-sparse. The two-model stack (drive +
# voice) is the default and is untouched by any of this.
$BrainModelDefault = "Qwen3.6-35B-A3B-UD-Q4_K_M.gguf"
$BrainCtx          = "32768"
$AdaptersDir       = Join-Path $DataDir "adapters"
# Residency figures for the default brain model — the same constants as bin/wyrd: all
# routed experts in system RAM = ~3.4 GB of VRAM; each layer's experts moved to the card
# costs ~0.47 GB of VRAM and frees the same from RAM. 40 layers, 22 GB file.
$BrainLayers         = 40
$BrainSpineVramMb    = 3500
$BrainLayerMb        = 480
$BrainFileMb         = 22200
$BrainVramHeadroomMb = 2300   # context, the adapters, the desktop
$BrainRamFloorMb     = 9000   # the server, the OS, the embedder

function Get-ServingProfile {
    # 'single-sparse' or 'two-model'. The conf file is read first because Import-ConfEnv
    # lets the conf win over the inherited environment; verbs that never call
    # Import-ConfEnv then report the same profile that `wyrd start` will use.
    $v = $null
    $conf = Get-Conf
    if ($conf.Contains('WYRDSEKAI_SERVING_PROFILE')) { $v = $conf['WYRDSEKAI_SERVING_PROFILE'] }
    if (-not $v) { $v = $env:WYRDSEKAI_SERVING_PROFILE }
    if ($v -and ([string]$v).Trim().ToLower() -eq 'single-sparse') { return 'single-sparse' }
    return 'two-model'
}

# Get-BrainResidencyPlan -VramMb <int> -RamMb <int>  ->  'gpu-full' | '<N>' | 'all' | 'not-viable'
# N is the value for --n-cpu-moe: the routed experts of the first N layers stay in system
# RAM. Pure arithmetic, identical to bin/wyrd plan_brain_residency, so both are table-tested
# against the same rows.
function Get-BrainResidencyPlan {
    param([int]$VramMb = 0, [int]$RamMb = 0)
    $room = $VramMb - $BrainSpineVramMb - $BrainVramHeadroomMb
    if ($room -lt 0) { return 'not-viable' }
    $onGpu = [int][math]::Floor($room / $BrainLayerMb)
    if ($onGpu -gt $BrainLayers) { $onGpu = $BrainLayers }
    $inRamMb = $BrainFileMb - $BrainSpineVramMb - ($onGpu * $BrainLayerMb)
    if ($inRamMb -lt 0) { $inRamMb = 0 }
    if ($RamMb -lt ($inRamMb + $BrainRamFloorMb)) { return 'not-viable' }
    if ($onGpu -ge $BrainLayers) { return 'gpu-full' }
    if ($onGpu -eq 0) { return 'all' }
    return [string]($BrainLayers - $onGpu)
}

function Get-BrainVramMb {
    # The largest single NVIDIA card: the brain runs on one. 0 without nvidia-smi.
    $max = 0
    if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
        try {
            $rows = & nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>$null
            foreach ($row in @($rows)) {
                $n = 0
                if ([int]::TryParse(([string]$row).Trim(), [ref]$n) -and $n -gt $max) { $max = $n }
            }
        } catch {}
    }
    return $max
}

# The VRAM a plan may use now: the largest card less what is already in use on it (nothing of
# ours runs at start), no more than the steward's ceiling WYRDSEKAI_BRAIN_VRAM_CAP_MB.
function Get-BrainVramAvailableMb {
    $total = Get-BrainVramMb; $used = 0
    if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
        try {
            $rows = & nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits 2>$null
            foreach ($row in @($rows)) { $n = 0; if ([int]::TryParse(([string]$row).Trim(), [ref]$n) -and $n -gt $used) { $used = $n } }
        } catch {}
    }
    $avail = $total - $used; if ($avail -lt 0) { $avail = 0 }
    $cap = 0; $v = $null
    try { $conf = Get-Conf; if ($conf.Contains('WYRDSEKAI_BRAIN_VRAM_CAP_MB')) { $v = $conf['WYRDSEKAI_BRAIN_VRAM_CAP_MB'] } } catch {}
    if (-not $v) { $v = $env:WYRDSEKAI_BRAIN_VRAM_CAP_MB }
    if ($v -and [int]::TryParse(([string]$v).Trim(), [ref]$cap) -and $cap -gt 0 -and $avail -gt $cap) { $avail = $cap }
    return $avail
}

function Get-BrainRamMb {
    try {
        $bytes = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory
        return [int][math]::Floor([double]$bytes / 1MB)
    } catch { return 0 }
}

function Get-BrainModelPath {
    $name = if ($env:LLAMA_BRAIN_MODEL) { $env:LLAMA_BRAIN_MODEL } else { $BrainModelDefault }
    return (Join-Path $ModelsDir $name)
}

# Start the single brain on the drive port. Returns $true when it is up or starting, $false
# when this node cannot run it (the caller falls back to the two-model stack). It occupies
# the drive port, so it reuses the drive server's PID and log files and the existing
# stop/status code covers it unchanged.
function Start-BrainServer {
    $modelPath = Get-BrainModelPath
    if (-not (Test-Path $modelPath)) {
        Write-Warn2 (_T 'brain.start.model_missing' $modelPath)
        return $false
    }
    # An explicit LLAMA_CPU_MOE overrides the planner (all|on, 0|none, or a layer count).
    $plan = ([string]$env:LLAMA_CPU_MOE).Trim().ToLower()
    if ($plan -and $plan -notin @('all','on','0','none','gpu-full') -and $plan -notmatch '^\d+$') {
        Write-Warn2 "LLAMA_CPU_MOE='$plan' is not all|on|0|none|<N> - using the residency planner instead."
        $plan = ''
    }
    if (-not $plan) {
        $vram = Get-BrainVramAvailableMb; $ram = Get-BrainRamMb
        $plan = Get-BrainResidencyPlan -VramMb $vram -RamMb $ram
        if ($plan -eq 'not-viable') {
            Write-Warn2 (_T 'brain.start.not_viable' "$vram" "$ram")
            return $false
        }
    }
    # Already serving on the drive port: leave it be (`wyrd restart` applies a profile change).
    if ((Get-LlamaPid -File $LlamaPidFile) -or (Test-PortListening -Port $DrivePort)) { return $true }

    $moeArgs = @()
    if ($plan -in @('all','on')) { $moeArgs = @("--cpu-moe") }
    elseif ($plan -notin @('0','none','gpu-full')) { $moeArgs = @("--n-cpu-moe", $plan) }

    # --lora-scaled takes FNAME:SCALE, the same shape that breaks --control-vector-scaled on
    # a Windows drive-letter colon (C:\...gguf:1.0). Same fix as the voice server: run with
    # the working directory = the adapters dir and pass paths relative to it. Order fixes
    # the adapter ids the server reports: 0 = generic (every request), 1 = the night's
    # adapter (loaded at scale 0, raised per request). The night's adapter is only loaded
    # on top of the honesty adapter.
    $loraArgs = @()
    # Adapter 0 is the floor: the species floor when the node has it, else the honesty adapter.
    $floor = $null
    if (Test-Path (Join-Path $AdaptersDir "brain\species.gguf")) { $floor = "brain\species.gguf" }
    elseif (Test-Path (Join-Path $AdaptersDir "brain\honesty.gguf")) { $floor = "brain\honesty.gguf" }
    if ($floor) {
        $loraArgs += @("--lora-scaled", "$($floor):0.0")   # the floor rests until a request names it (2026-10-22)
        # The styled species adapter: raised per turn by her state (the register dial); loads at 0.
        if (Test-Path (Join-Path $AdaptersDir "brain\styled.gguf")) {
            $loraArgs += @("--lora-scaled", "brain\styled.gguf:0.0")
        }
        # The working-turn adapter: raised on the turns that call tools, zeroed when she speaks; loads at 0.
        if (Test-Path (Join-Path $AdaptersDir "brain\work.gguf")) {
            $loraArgs += @("--lora-scaled", "brain\work.gguf:0.0")
        }
        if (Test-Path (Join-Path $AdaptersDir "brainwrite\current.gguf")) {
            $loraArgs += @("--lora-scaled", "brainwrite\current.gguf:0.0")
        }
    } else {
        Write-Warn2 (_T 'brain.start.no_generic_adapter' (Join-Path $AdaptersDir "brain\honesty.gguf"))
    }

    # A voice server left over from the two-model stack holds the same card.
    $vp = Get-LlamaPid -File $VoicePidFile
    if ($vp) {
        Stop-Process -Id $vp -Force -ErrorAction SilentlyContinue
        Remove-Item $VoicePidFile -ErrorAction SilentlyContinue
    }

    $ngl = if ($env:WYRDSEKAI_GPU_LAYERS) { $env:WYRDSEKAI_GPU_LAYERS } else { "99" }
    Write-Info (_T 'brain.start.starting' (Split-Path $modelPath -Leaf) $plan)
    # Same flags as the llama-brain compose service, minus --mlock (not used on Windows)
    # and bound to loopback like the other native servers here. Two slots on one shared
    # context pool (-np 2 --kv-unified): a one-token typed question is answered while the
    # other slot writes a long reply, and either slot may use the whole -c window.
    $brainArgs = @("-m", "`"$modelPath`"", "--host", "127.0.0.1", "--port", "$DrivePort", "-c", $BrainCtx, "-np", "2", "--kv-unified", "--cache-ram", $CacheRam, "-ngl", $ngl, "--batch-size", "2048", "--ubatch-size", "2048", "--jinja", "--reasoning", "off", "--reasoning-budget", "0", "--flash-attn", "on", "--metrics") + $moeArgs + $loraArgs
    $brainCwd = if (Test-Path $AdaptersDir) { $AdaptersDir } else { $DataDir }
    $bp = Start-Process -FilePath $LlamaServerExe -ArgumentList $brainArgs -WorkingDirectory $brainCwd -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $LlamaLog -RedirectStandardError "$LlamaLog.err"
    Set-Content -Path $LlamaPidFile -Value $bp.Id -Encoding ASCII
    return $true
}

function Start-LlamaServer {
    if (-not (Test-Path $LlamaServerExe)) { return }   # not installed; nothing to start
    # Serving profile single-sparse: one model on the drive port instead of the drive +
    # voice pair. A node that cannot run it falls through to the pair below.
    if ((Get-ServingProfile) -eq 'single-sparse' -and (Start-BrainServer)) { return }
    $model = Resolve-ModelPath
    if (-not $model) { Write-Warn2 "No model in $ModelsDir — run 'wyrd inference install'. Skipping local inference."; return }

    $ngl = if ($env:WYRDSEKAI_GPU_LAYERS) { $env:WYRDSEKAI_GPU_LAYERS } else { "99" }

    # Drive/skills brain on :8200
    if (-not (Get-LlamaPid -File $LlamaPidFile) -and -not (Test-PortListening -Port $DrivePort)) {
        Write-Info "Starting local inference (drive :$DrivePort, model=$(Split-Path $model -Leaf))..."
        # --jinja applies the GGUF's embedded chat template; --reasoning-budget 0
        # then disables <think> blocks (the control only engages under --jinja).
        # Qwen3.5-derived models ship reasoning ON and would burn the whole token
        # budget thinking, leaving message.content empty. Mirrors home-server's docker args.
        $driveArgs = @("-m", "`"$model`"", "--host", "127.0.0.1", "--port", "$DrivePort", "-c", "$DriveCtx", "-np", "1", "--cache-ram", $CacheRam, "-ngl", $ngl, "--jinja", "--reasoning", "off", "--reasoning-budget", "0")
        $p = Start-Process -FilePath $LlamaServerExe -ArgumentList $driveArgs -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput $LlamaLog -RedirectStandardError "$LlamaLog.err"
        Set-Content -Path $LlamaPidFile -Value $p.Id -Encoding ASCII
    }

    # Voice brain on :8201 (+ V8 control vectors) unless explicitly disabled.
    # Key normalized to WYRDSEKAI_VOICE_ENABLED (parity with macOS/Linux + the Java
    # WyrdConfig.voiceEnabled that gates the 4B voice-pass). Default-on (unset spawns)
    # so existing installs don't regress; "0"/"false"/"no" disables.
    if ($env:WYRDSEKAI_VOICE_ENABLED -notin @("0","false","no") -and
        -not (Get-LlamaPid -File $VoicePidFile) -and -not (Test-PortListening -Port $VoicePort)) {
        # --control-vector-scaled wants comma-separated FNAME:SCALE, but the
        # FNAME:SCALE split collides with a Windows drive-letter colon
        # (C:\...gguf:0.15 → parse error). Fix: run llama-server with its working
        # directory = the vectors dir and pass BARE filenames, so no drive colon
        # appears. Verified loading 4 V8 vectors clean on the 5060 Ti.
        $csv = @()
        foreach ($v in $V8Default) {
            if (Test-Path (Join-Path $VectorsDir $v.File)) { $csv += "$($v.File):$($v.Scale)" }
        }
        $vecArgs = @()
        if ($csv.Count -gt 0) {
            $vecArgs = @("--control-vector-scaled", ($csv -join ","))
            Write-Info "Starting voice brain (:$VoicePort, +$($csv.Count) V8 vectors)..."
        } else {
            Write-Warn2 "Voice :$VoicePort starting WITHOUT V8 vectors (none at $VectorsDir)"
        }
        # Working dir = vectors dir so the bare control-vector filenames resolve.
        $voiceCwd = if (Test-Path $VectorsDir) { $VectorsDir } else { $DataDir }
        $vargs = @("-m", "`"$model`"", "--host", "127.0.0.1", "--port", "$VoicePort", "-c", "$VoiceCtx", "-np", "1", "--cache-ram", $CacheRam, "-ngl", $ngl, "--jinja", "--reasoning", "off", "--reasoning-budget", "0") + $vecArgs
        $vp2 = Start-Process -FilePath $LlamaServerExe -ArgumentList $vargs -WorkingDirectory $voiceCwd -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput $VoiceLog -RedirectStandardError "$VoiceLog.err"
        Set-Content -Path $VoicePidFile -Value $vp2.Id -Encoding ASCII
    }
}

function Stop-LlamaServer {
    foreach ($f in @($LlamaPidFile, $VoicePidFile)) {
        $lp = Get-LlamaPid -File $f
        if ($lp) { Stop-Process -Id $lp -Force -ErrorAction SilentlyContinue }
        Remove-Item $f -ErrorAction SilentlyContinue
    }
}

function Stop-NatsServer {
    # The JVM's NatsServerManager auto-starts the BUNDLED app\nats-server.exe as a
    # child, and nothing used to stop it: `wyrd stop` reported "Stopped." while
    # nats-server kept running and holding :4222.
    #
    # That is not merely untidy. The exe lives INSIDE the install directory, so a
    # subsequent MSI uninstall fails with 1601 and leaves the whole tree on disk
    # plus the product still registered in Add/Remove Programs — i.e. anyone who
    # actually RAN wyrdsekai could not uninstall it. (Proven 2026-07-29: uninstall
    # before ever starting = 0; with the orphan alive = 1601 twice; orphan killed,
    # identical command = 0.)
    #
    # Match on the executable PATH, not the process name: a nats-server the
    # operator runs for their own reasons is none of our business.
    $ours = Join-Path $AppDir "nats-server.exe"
    $alt  = Join-Path $InstallDir "app\nats-server.exe"
    Get-Process -Name "nats-server" -ErrorAction SilentlyContinue | ForEach-Object {
        $path = try { $_.Path } catch { $null }
        if ($path -and ($path -eq $ours -or $path -eq $alt)) {
            Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-LlamaHealth {
    param([int]$Port = $DrivePort)
    try {
        $r = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/health" -UseBasicParsing -TimeoutSec 4
        return ($r.StatusCode -eq 200)
    } catch { return $false }
}

# What answers at an inference URL: 'llama-server' (/health), 'ollama' (/api/tags),
# 'openai' (/v1/models only) or 'none'. Parity with bin/wyrd _probe_inference_protocol:
# `wyrd inference remote` probes before it persists, so a typo never becomes a silent
# companion with no brain.
function Test-InferenceProtocol {
    param([string]$Url)
    $u = $Url.TrimEnd('/')
    foreach ($probe in @(@('/health', 'llama-server'), @('/api/tags', 'ollama'), @('/v1/models', 'openai'))) {
        try {
            $r = Invoke-WebRequest -Uri ($u + $probe[0]) -UseBasicParsing -TimeoutSec 5
            if ($r.StatusCode -eq 200) { return $probe[1] }
        } catch { }
    }
    return 'none'
}

# Seconds from a duration like 90s, 30m, 2h, 1d or a bare number; $null when it is not one.
function ConvertTo-DurationSeconds {
    param([string]$Text)
    if ($Text -match '^(\d+)s$') { return [int]$Matches[1] }
    if ($Text -match '^(\d+)m$') { return [int]$Matches[1] * 60 }
    if ($Text -match '^(\d+)h$') { return [int]$Matches[1] * 3600 }
    if ($Text -match '^(\d+)d$') { return [int]$Matches[1] * 86400 }
    if ($Text -match '^\d+$')    { return [int]$Text }
    return $null
}

# ── Oracle forecasting sidecar (oracle-core) ──────────────────────────────────
$script:SawVenvlessPython = $null
function Test-PythonHasVenv {
    # The EMBEDDABLE Windows distribution ships without venv/ensurepip, so a
    # candidate that answers --version can still be useless for bootstrapping
    # (observed 2026-07-30: setup found C:\Tools\python312 — embeddable — and
    # `-m venv` died with "No module named venv"). Probe before accepting.
    param($Exe, $CandArgs)
    try {
        & $Exe @($CandArgs + @("-m","venv","-h")) *> $null
        return ($LASTEXITCODE -eq 0)
    } catch { return $false }
}
function Resolve-Python {
    # Prefer the py launcher (-3), then python / python3 on PATH.
    foreach ($cand in @(@{Exe="py";Args=@("-3")}, @{Exe="python";Args=@()}, @{Exe="python3";Args=@()})) {
        if (Get-Command $cand.Exe -ErrorAction SilentlyContinue) {
            try {
                & $cand.Exe @($cand.Args + @("--version")) *> $null
                if ($LASTEXITCODE -eq 0) {
                    if (Test-PythonHasVenv -Exe $cand.Exe -CandArgs $cand.Args) { return $cand }
                    $script:SawVenvlessPython = $cand.Exe
                }
            } catch { }
        }
    }
    # Nothing on PATH. Before giving up, look where Python actually tends to be
    # on Windows: the embeddable/no-admin installs people use precisely because
    # they do NOT want to modify PATH. An interpreter sitting in one of these
    # is perfectly usable — "not on PATH" is not the same as "not installed",
    # and reporting the former as the latter sends someone to reinstall
    # something they already have (observed on a box with a working
    # C:\Tools\python312, 2026-07-29).
    $roots = @(
        "$env:LOCALAPPDATA\Programs\Python\Python3*",
        "C:\Tools\python3*",
        "C:\Python3*",
        "$env:ProgramFiles\Python3*"
    )
    foreach ($pattern in $roots) {
        $dirs = Get-Item $pattern -ErrorAction SilentlyContinue | Sort-Object Name -Descending
        foreach ($d in $dirs) {
            $exe = Join-Path $d.FullName "python.exe"
            if (Test-Path $exe) {
                try {
                    & $exe --version *> $null
                    if ($LASTEXITCODE -eq 0) {
                        if (Test-PythonHasVenv -Exe $exe -CandArgs @()) { return @{ Exe = $exe; Args = @() } }
                        $script:SawVenvlessPython = $exe
                    }
                } catch { }
            }
        }
    }
    return $null
}

function Resolve-OracleWheel {
    foreach ($d in @((Join-Path $AppDir "share\oracle"), (Join-Path $InstallDir "share\oracle"))) {
        if (Test-Path $d) {
            $w = Get-ChildItem (Join-Path $d "oracle_core-*.whl") -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($w) { return $w.FullName }
        }
    }
    return $null
}

function Install-Oracle {
    param([switch]$Force)
    if ((Test-Path $OracleExe) -and -not $Force) {
        Write-Ok "oracle-core already bootstrapped → $OracleVenv (use 'oracle bootstrap --force' to rebuild)"
        return $true
    }
    $py = Resolve-Python
    if (-not $py) {
        if ($script:SawVenvlessPython) {
            Write-Warn2 "Found Python at $($script:SawVenvlessPython), but it is the EMBEDDABLE distribution (no venv module) and cannot host the Oracle sidecar. Install a full Python 3 ('winget install Python.Python.3.12') then 'wyrd oracle bootstrap'. Oracle forecasting disabled until then."
        } else {
            Write-Warn2 "No Python 3 found — Oracle forecasting disabled. Looked on PATH (py -3 / python / python3) and in the usual no-admin install roots (%LOCALAPPDATA%\Programs\Python, C:\Tools, C:\Python3x, Program Files). Install Python 3 ('winget install Python.Python.3.12') then 'wyrd oracle bootstrap'."
        }
        return $false
    }
    $wheel = Resolve-OracleWheel
    if (-not $wheel) { Write-Warn2 "oracle-core wheel not bundled in this .msi — Oracle forecasting unavailable."; return $false }
    Write-Info "Bootstrapping oracle-core venv ($OracleVenv) with $($py.Exe)..."
    & $py.Exe @($py.Args + @("-m","venv",$OracleVenv))
    if ($LASTEXITCODE -ne 0) { Write-Err2 "venv creation failed"; return $false }
    $venvPy = Join-Path $OracleVenv "Scripts\python.exe"
    & $venvPy -m pip install --quiet --upgrade pip
    & $venvPy -m pip install --quiet "$wheel"
    if ($LASTEXITCODE -ne 0) { Write-Err2 "pip install of oracle-core failed"; return $false }
    New-Item -ItemType Directory -Force -Path $OracleDataDir | Out-Null
    if (Test-Path $OracleExe) { Write-Ok "oracle-core bootstrapped → $OracleVenv"; return $true }
    Write-Err2 "oracle-server.exe not present after install"; return $false
}

function Start-Oracle {
    if (-not (Test-Path $OracleExe)) { return }   # not bootstrapped; nothing to start
    if ((Get-LlamaPid -File $OraclePidFile) -or (Test-PortListening -Port $OraclePort)) { return }
    New-Item -ItemType Directory -Force -Path $OracleDataDir | Out-Null
    $oargs = @("--port","$OraclePort","--host","127.0.0.1","--data-dir","`"$OracleDataDir`"")
    $p = Start-Process -FilePath $OracleExe -ArgumentList $oargs -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $OracleLog -RedirectStandardError "$OracleLog.err"
    Set-Content -Path $OraclePidFile -Value $p.Id -Encoding ASCII
    Write-Info "oracle-core started (pid $($p.Id)) → http://localhost:$OraclePort"
}

function Stop-Oracle {
    $op = Get-LlamaPid -File $OraclePidFile
    if ($op) { Stop-Process -Id $op -Force -ErrorAction SilentlyContinue }
    Remove-Item $OraclePidFile -ErrorAction SilentlyContinue
}

function Test-OracleHealth {
    try {
        $r = Invoke-WebRequest -Uri "http://127.0.0.1:$OraclePort/health" -UseBasicParsing -TimeoutSec 4
        return ($r.StatusCode -eq 200)
    } catch { return $false }
}

function Invoke-Oracle {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }
    switch ($sub) {
        "bootstrap" { Install-Oracle -Force:([bool]($Rest -contains "--force")) | Out-Null }
        "start"     { Start-Oracle }
        "stop"      { Stop-Oracle; Write-Ok "oracle stopped" }
        "restart"   { Stop-Oracle; Start-Sleep -Seconds 1; Start-Oracle }
        "status"    {
            $running = (Get-LlamaPid -File $OraclePidFile) -or (Test-PortListening -Port $OraclePort)
            $state = if ($running) { "running (/health=$(Test-OracleHealth))" } else { "stopped" }
            Write-Host ("  oracle :$OraclePort        = {0}" -f $state)
            Write-Host ("  venv                    = {0}" -f $(if (Test-Path $OracleExe) { $OracleVenv } else { "not bootstrapped" }))
        }
        default     { Write-Err2 "unknown oracle subcommand: $sub (bootstrap|start|stop|restart|status)" }
    }
}

# ── Commands ──────────────────────────────────────────────────────────────────
function Invoke-Setup {
    Write-Info "Setting up Wyrdsekai (data dir: $DataDir)"
    New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

    if (Test-Path $ConfFile) {
        Write-Warn2 "Config already exists: $ConfFile (leaving as-is; edit with 'wyrd config set')"
    } else {
        $nodeName = $env:COMPUTERNAME.ToLower()
        $conf = @"
# Wyrdsekai configuration - generated by 'wyrd setup' (Windows)

# Data
WYRDSEKAI_DATA_DIR=$DataDir

# Between mesh - on by default. Single-node runs NATS locally (bundled
# nats-server.exe auto-starts). To join an existing household, point
# WYRDSEKAI_NATS_URL at the first node's IP.
WYRDSEKAI_BETWEEN_ENABLED=true
WYRDSEKAI_NODE_NAME=$nodeName
WYRDSEKAI_ZONE_ID=home
WYRDSEKAI_NATS_URL=nats://127.0.0.1:4222
WYRDSEKAI_NATS_AUTO_START=true

# Household inference auto-share: offer this node's GPU
# to household members (set true by 'wyrd inference install' on a GPU box, or
# 'wyrd inference share on'); borrow a household peer's GPU when this box has none.
WYRDSEKAI_INFERENCE_HOUSEHOLD_SHARE=false
WYRDSEKAI_INFERENCE_HOUSEHOLD_BORROW=true

# Inference - `wyrd setup` configures LOCAL inference automatically
# (GPU-detect + llama.cpp + model download; the .msi ships no llama binary,
# it is fetched to match your GPU). To use a different backend instead:
#   Remote: point at another household node's drive backend, e.g.
#        WYRDSEKAI_LLAMA_URL=http://192.168.x.x:8200
#   Cloud:  set an API key in the Key Chest / conf, e.g.
#        ANTHROPIC_API_KEY=sk-...
#   (set WYRDSEKAI_SKIP_INFERENCE_INSTALL=1 before setup to skip the local
#    install entirely; 'wyrd inference install' re-runs it any time)
# Until a backend is set, the companion will boot but can't think.
WYRDSEKAI_LLAMA_ENABLED=false

# Search (optional - run a Searxng instance and point here)
# WYRDSEKAI_SEARXNG_URL=http://localhost:8888
"@
        Set-Content -Path $ConfFile -Value $conf -Encoding ASCII
        Write-Ok "Wrote $ConfFile"
    }

    # ── LAN auto-join offer (parity with bin/wyrd setup) ──────────────────────
    # Browse mDNS for a household hub; if one is found and this box isn't already
    # joined, offer to join it now so companions can borrow its GPU (install →
    # join → borrow in one guided step). Interactive only (a key must be pasted);
    # skips silently under CI / non-interactive and honours an off-box
    # WYRDSEKAI_NATS_URL. Best-effort: any failure leaves setup proceeding.
    try {
        $alreadyJoined = $false
        $natsUrl = $env:WYRDSEKAI_NATS_URL
        if ($natsUrl -and $natsUrl -notmatch '^nats://(127\.0\.0\.1|localhost):') { $alreadyJoined = $true }
        if (-not $alreadyJoined -and [Environment]::UserInteractive -and -not $env:CI) {
            $java = Resolve-WyrdJava
            if ($java) {
                $cp = Join-Path $AppDir "*"
                Write-Info "Scanning the LAN for existing wyrdsekai households (3s)..."
                $lanJson = & $java "-Djava.net.preferIPv4Stack=true" "-cp" $cp `
                    "org.wyrdsekai.core.config.MdnsDiscoveryMain" "--json" "--timeout" "3000" 2>$null
                $peers = $null
                if ($lanJson) { try { $peers = $lanJson | ConvertFrom-Json } catch { $peers = $null } }
                if ($peers) {
                    if ($peers -isnot [array]) { $peers = @($peers) }
                    $hub = $peers |
                        Where-Object { ($_.household -and $_.household -notin @('none','?','')) -or $_.inference } |
                        Sort-Object @{ Expression = {
                            [int][bool]($_.household -and $_.household -notin @('none','?','')) + [int][bool]$_.inference
                        }; Descending = $true } |
                        Select-Object -First 1
                    if ($hub) {
                        Write-Host ("  Found a Wyrdsekai household hub on your LAN: {0} ({1})." -f $hub.name, $hub.host)
                        $ans = Read-Host "  Join it so your companions can borrow its GPU? [Y/n]"
                        # Default-yes: Enter / y / yes proceeds; only an explicit n/no skips.
                        if ($ans -notmatch '^[Nn][Oo]?$') {
                            $key = Read-Host "  Paste the household key (run 'wyrd household key' on the hub)"
                            if ($key) {
                                $script:Rest = @($hub.host, "--household-key", $key)
                                Invoke-Join
                                Write-Info "Restart to apply: wyrd restart"
                            } else {
                                Write-Info "Skipped joining — run 'wyrd join <host> --household-key <key>' anytime."
                            }
                        } else {
                            Write-Info "Skipped joining — run 'wyrd join <host> --household-key <key>' anytime."
                        }
                    }
                }
            }
        }
    } catch { Write-Warn2 "LAN household scan skipped: $_" }

    # First-encounter doc (staged next to this script in the app dir)
    $fe = Join-Path $AppDir "FIRST_ENCOUNTER.md"
    if (-not (Test-Path $fe)) { $fe = Join-Path $InstallDir "FIRST_ENCOUNTER.md" }
    if (Test-Path $fe) {
        Write-Host ""
        Get-Content $fe | Select-Object -First 60 | ForEach-Object { Write-Host $_ }
        Write-Host ""
    }

    # Sync any V8 voice vectors bundled in the .msi into the data dir.
    Sync-V8Vectors

    # Embedding model — without it, classifier heads + memory/library retrieval
    # cold-start. Bundle-copy or HuggingFace download (mirrors bin/wyrd setup).
    Install-EmbeddingModel

    # Coding backend: bootstrap goose (the default — recipes dispatch through
    # it). Best-effort; the fallback chain covers a failed pull. Skip with
    # WYRDSEKAI_SKIP_GOOSE_INSTALL=1 (air-gap / CI), mirroring bin/wyrd.
    if ($env:WYRDSEKAI_SKIP_GOOSE_INSTALL -ne "1") {
        if (Test-Path $GooseExe) { Write-Ok "goose already present → $GooseDir" }
        else {
            Write-Info "Installing goose (default coding backend)..."
            try { Install-Goose | Out-Null } catch { Write-Warn2 "goose install failed: $_ (coding falls back to the chain)" }
        }
    }

    # Web search: install metasearch if a binary is available (bundled or URL).
    # Best-effort — web search falls back to keyless DuckDuckGo without it.
    if ($env:WYRDSEKAI_SKIP_METASEARCH_INSTALL -ne "1") {
        if (Resolve-MetasearchSource) {
            try { Install-Metasearch | Out-Null } catch { Write-Warn2 "metasearch install failed: $_ (web search uses DuckDuckGo fallback)" }
        } else {
            Write-Info "Web search: using DuckDuckGo fallback (no metasearch binary bundled). 'wyrd search install' once a Windows metasearch.exe is available."
        }
    }

    # Oracle forecasting sidecar: bootstrap the bundled wheel into a venv + start
    # it on :7073 so the zone connects on first boot. Best-effort — no python or
    # no wheel just leaves forecasting off (the zone runs fine without it). Skip
    # with WYRDSEKAI_SKIP_ORACLE_INSTALL=1 (air-gap / CI), mirroring bin/wyrd.
    if ($env:WYRDSEKAI_SKIP_ORACLE_INSTALL -ne "1") {
        try { if (Install-Oracle) { Start-Oracle } } catch { Write-Warn2 "oracle bootstrap failed: $_ (forecasting off; 'wyrd oracle bootstrap' to retry)" }
    }

    # Local inference — PARITY (2026-07-30): Linux and macOS `wyrd setup` end
    # with a companion that can think; Windows used to end with homework
    # ("Next: wyrd inference install") and a node that boots brainless. Now
    # setup chains into the same GPU-detect + llama.cpp + model flow
    # automatically, UNLESS the operator already chose a backend (local
    # enabled, remote URL, or a cloud key in conf) or opts out with
    # WYRDSEKAI_SKIP_INFERENCE_INSTALL=1 (air-gap / remote-backend installs).
    $confNow = Get-Conf
    $haveBackend = ($confNow.Contains('WYRDSEKAI_LLAMA_ENABLED') -and $confNow['WYRDSEKAI_LLAMA_ENABLED'] -eq 'true') -or
                   ($confNow.Contains('WYRDSEKAI_LLAMA_URL') -and $confNow['WYRDSEKAI_LLAMA_URL']) -or
                   $confNow.Contains('ANTHROPIC_API_KEY')
    if ($env:WYRDSEKAI_SKIP_INFERENCE_INSTALL -eq "1") {
        Write-Info "Local inference skipped (WYRDSEKAI_SKIP_INFERENCE_INSTALL=1) — point at a remote/cloud backend, or run 'wyrd inference install' later."
    } elseif ($haveBackend) {
        Write-Ok "Inference backend already configured — leaving it as-is."
    } else {
        Write-Info "Setting up local inference (GPU-detect + llama.cpp + model download — a few GB, several minutes)..."
        try {
            Invoke-InferenceInstall
        } catch {
            Write-Warn2 "Local inference setup failed: $_"
            Write-Warn2 "Retry with 'wyrd inference install', or point at a remote/cloud backend — see $ConfFile"
        }
    }

    # Hint if a local Hermod 0.4.0 daemon is listening on :4220 and not yet wired.
    $hCfg = Resolve-HermodConfig
    if (-not $hCfg.Key) {
        $hFound = $false
        try {
            $resp = Invoke-WebRequest -Uri "$($hCfg.Url)/v1/models" -TimeoutSec 1 -UseBasicParsing -ErrorAction Stop
            if ($resp.StatusCode -eq 200) { $hFound = $true }
        } catch {
            if ($_.Exception.Response -and ([int]$_.Exception.Response.StatusCode) -eq 401) { $hFound = $true }
        }
        if ($hFound) {
            Write-Info "Hermod detected at $($hCfg.Url) - run 'wyrd hermod setup' to join this house as a Program."
        }
    }

    Write-Ok "Setup complete."
    Write-Info "Next: 'wyrd start'"
    # Offer to add the install dir to the user PATH so 'wyrd' is callable anywhere.
    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    if ($userPath -notlike "*$InstallDir*") {
        Write-Info "Tip: add Wyrdsekai to your PATH so 'wyrd' works anywhere:"
        Write-Host "     [Environment]::SetEnvironmentVariable('Path', `"`$([Environment]::GetEnvironmentVariable('Path','User'));$InstallDir`", 'User')"
    }
}

function Invoke-Start {
    if (-not (Test-Path $ServerExe)) { Write-Err2 "Server launcher not found: $ServerExe"; exit 1 }
    $existing = Get-ServerPid
    if ($existing) {
        Write-Warn2 "Already running (pid $existing)"
        # Node up, but inference is a separate process — self-heal it if it died
        # under a running node (parity with the Linux bin/wyrd ensure_inference
        # fix, 2026-07-07). Start-LlamaServer is idempotent: no-op if :8200/:8201
        # are already serving. Needs env for the LLAMA_ENABLED gate + model paths.
        Import-ConfEnv
        if ($env:WYRDSEKAI_LLAMA_ENABLED -eq "true") { Start-LlamaServer }
        return
    }
    if (Test-PortListening) { Write-Warn2 "Port $RestPort already in use by another process"; }

    if (-not (Test-Path $ConfFile)) {
        Write-Warn2 "No config yet — running setup first."
        Invoke-Setup
    }
    New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
    Import-ConfEnv

    # Bring up local inference first (if installed + enabled) so :8200 is ready
    # when the companion boots. No-op if WYRDSEKAI_LLAMA_ENABLED!=true or no binary.
    if ($env:WYRDSEKAI_LLAMA_ENABLED -eq "true") { Start-LlamaServer }
    # Local web-search backend (if installed) so the companion's web/news search
    # has metasearch quality rather than the DuckDuckGo fallback.
    if (Test-Path $MetasearchExe) { Start-Metasearch | Out-Null }
    # Oracle forecasting sidecar (if bootstrapped) so :7073 is up when the zone
    # health-probes it. No-op if the venv was never created.
    Start-Oracle

    Write-Info "Starting server (launcher: $ServerExe)..."
    # WorkingDirectory = payload root so source-relative paths (scripts/, core/,
    # rooms/) that recipes + classifier tooling reference actually resolve.
    $p = Start-Process -FilePath $ServerExe -WorkingDirectory $AppDir -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $LogFile -RedirectStandardError $ErrFile
    Set-Content -Path $PidFile -Value $p.Id -Encoding ASCII

    # Wait up to 40s for /health
    $ok = $false
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Seconds 1
        if (Test-Health) { $ok = $true; break }
        if (-not (Get-Process -Id $p.Id -ErrorAction SilentlyContinue)) { break }
    }
    if ($ok) {
        Write-Ok "Server up (pid $($p.Id)) — REST http://localhost:$RestPort  SSH :7022"
    } elseif (Get-Process -Id $p.Id -ErrorAction SilentlyContinue) {
        Write-Warn2 "Process running (pid $($p.Id)) but /health not green yet — check $LogFile"
    } else {
        Write-Err2 "Server exited during startup. Tail of ${ErrFile}:"
        Get-Content $ErrFile -Tail 15 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "  $_" }
        exit 1
    }
}

function Invoke-Stop {
    $serverPid = Get-ServerPid
    if (-not $serverPid) {
        Write-Info "Not running."
        Remove-Item $PidFile -ErrorAction SilentlyContinue
        Stop-LlamaServer   # still tear down any orphaned llama-server processes
        Stop-NatsServer    # ...and the bundled nats-server, which blocks uninstall
        Stop-Oracle
        return
    }
    Write-Info "Stopping server (pid $serverPid)..."
    Stop-Process -Id $serverPid -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    # Also clear anything still holding :7070
    $portProc = Get-NetTCPConnection -State Listen -LocalPort $RestPort -ErrorAction SilentlyContinue
    if ($portProc) { Stop-Process -Id $portProc.OwningProcess -Force -ErrorAction SilentlyContinue }
    Remove-Item $PidFile -ErrorAction SilentlyContinue
    Stop-LlamaServer
    Stop-NatsServer
    Stop-Metasearch
    Stop-Oracle
    Write-Ok "Stopped."
}

function Invoke-Status {
    $serverPid = Get-ServerPid
    $health = Test-Health
    $listen = Test-PortListening
    Write-Host "Wyrdsekai status:"
    Write-Host ("  process : {0}" -f $(if ($serverPid) { "running (pid $serverPid)" } else { "stopped" }))
    Write-Host ("  REST    : {0}" -f $(if ($health) { "http://localhost:$RestPort /health = 200" } elseif ($listen) { "port $RestPort listening (health not 200)" } else { "down" }))
    Write-Host ("  data dir: {0}" -f $DataDir)
    Write-Host ("  config  : {0}" -f $(if (Test-Path $ConfFile) { $ConfFile } else { "MISSING - run 'wyrd setup'" }))
    # The brainstem on Windows is the tray: it touches brainstem\heartbeat every few seconds
    # while it runs. A fresh heartbeat means something outside the JVM is watching the node.
    $hb = Join-Path $DataDir "brainstem\heartbeat"
    $hbAge = if (Test-Path $hb) { [int]((Get-Date).ToUniversalTime() - (Get-Item $hb).LastWriteTimeUtc).TotalSeconds } else { -1 }
    Write-Host ("  brainstem: {0}" -f $(if ($hbAge -ge 0 -and $hbAge -lt 60) { "watching (the tray)" } elseif ($hbAge -ge 0) { "not watching (last heartbeat $hbAge s ago; start the tray)" } else { "not watching (start the tray)" }))
    if (Test-Path $ConfFile) {
        $conf = Get-Conf
        $inf = if ($conf.Contains('WYRDSEKAI_LLAMA_URL')) { $conf['WYRDSEKAI_LLAMA_URL'] }
               elseif ($conf.Contains('WYRDSEKAI_LLAMA_ENABLED') -and $conf['WYRDSEKAI_LLAMA_ENABLED'] -eq 'true') { "local :$DrivePort" }
               else { "NOT configured" }
        Write-Host ("  inference: {0}" -f $inf)
        if (Test-Path $LlamaServerExe) {
            $dl = if (Get-LlamaPid -File $LlamaPidFile) { "running, /health=$(Test-LlamaHealth -Port $DrivePort)" } else { "stopped" }
            $vc = if (Get-LlamaPid -File $VoicePidFile) { "running" } else { "stopped" }
            Write-Host ("  llama    : drive :$DrivePort $dl  |  voice :$VoicePort $vc")
        }
    }
    if ((Get-UpdateMode) -ne 'off') {
        $lat = Get-LatestRelease $ReleaseRepo
        if ($lat -and (Test-VersionNewer $lat (Get-InstalledRelease))) { Write-Host ("  {0}" -f (_T 'update.status.newer' $lat)) }
    }
}

# Locate the shipped config catalog (scripts/config-catalog.json): every
# WYRDSEKAI_* key this build understands, with description + default.
# Generated from the in-world Scroll of Settings, so bash, PowerShell and the
# scroll all read ONE inventory (parity pass 2026-07-31).
function Resolve-ConfigCatalog {
    foreach ($p in @(
        (Join-Path $InstallDir "app\scripts\config-catalog.json"),
        (Join-Path $InstallDir "scripts\config-catalog.json"),
        (Join-Path $AppDir "scripts\config-catalog.json"))) {
        if (Test-Path $p) { return $p }
    }
    return $null
}

function Invoke-Config {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "list" }
    switch ($sub) {
        "list" {
            # `config list --all` / `config list <group>` shows the CATALOG —
            # every key, its meaning, default, and current value. Bare `list`
            # keeps showing what is actually written in the conf.
            $arg = if ($Rest.Count -ge 2) { $Rest[1] } else { "" }
            if ($arg) {
                $catPath = Resolve-ConfigCatalog
                if (-not $catPath) { Write-Err2 "config catalog not found (scripts\config-catalog.json)"; exit 1 }
                $cat = Get-Content $catPath -Raw | ConvertFrom-Json
                $conf = Get-Conf
                $wantAll = @('--all','-a','all') -contains $arg
                $groups = if ($wantAll) { $cat.groups } else { $cat.groups | Where-Object { $_.id -eq $arg } }
                if (-not $groups) {
                    Write-Err2 "no such group: $arg"
                    Write-Host ("groups: " + (($cat.groups | ForEach-Object { $_.id }) -join ', '))
                    exit 1
                }
                foreach ($g in $groups) {
                    Write-Host ""
                    Write-Host ("== {0} - {1}" -f $g.id, $g.title)
                    foreach ($k in $g.keys) {
                        $cur = if ($conf.Contains($k.key)) { "= " + $conf[$k.key] }
                               else { "(unset, default: {0})" -f $(if ($k.default) { $k.default } else { '-' }) }
                        Write-Host ("  {0,-44} {1}" -f $k.key, $cur)
                        Write-Host ("  {0,-44}   {1}" -f "", $k.description)
                    }
                }
                if ($wantAll) {
                    Write-Host ""
                    Write-Host "Set one with:  wyrd config set KEY VALUE   then   wyrd restart"
                    Write-Host ("One group at a time:  wyrd config list <group>   ({0})" -f (($cat.groups | ForEach-Object { $_.id }) -join ', '))
                }
                return
            }
            if (-not (Test-Path $ConfFile)) { Write-Warn2 "No config. Run 'wyrd setup'."; return }
            Get-Content $ConfFile | ForEach-Object { Write-Host $_ }
            Write-Host ""
            Write-Host "(`wyrd config list --all` shows every key this build understands)"
        }
        "get" {
            if ($Rest.Count -lt 2) { Write-Err2 "usage: wyrd config get <KEY>"; exit 2 }
            $conf = Get-Conf; $k = $Rest[1]
            if ($conf.Contains($k)) { Write-Host $conf[$k] } else { Write-Warn2 "$k not set" }
        }
        "set" {
            if ($Rest.Count -lt 3) { Write-Err2 "usage: wyrd config set <KEY> <VALUE>"; exit 2 }
            New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
            Set-ConfKey -Key $Rest[1] -Value ($Rest[2..($Rest.Count-1)] -join ' ')
            Write-Ok "$($Rest[1]) set. Restart for it to take effect: wyrd restart"
        }
        "unset" {
            # Parity with bin/wyrd (2026-07-31) — Windows had get/set only.
            if ($Rest.Count -lt 2) { Write-Err2 "usage: wyrd config unset <KEY>"; exit 2 }
            if (-not (Test-Path $ConfFile)) { Write-Warn2 "No config. Run 'wyrd setup'."; return }
            $k = $Rest[1]
            $kept = Get-Content $ConfFile | Where-Object { $_ -notmatch ("^\s*" + [regex]::Escape($k) + "\s*=") }
            Set-Content -Path $ConfFile -Value $kept -Encoding ASCII
            Write-Ok "$k removed from $ConfFile. Restart for it to take effect: wyrd restart"
        }
        "path" {
            Write-Host $ConfFile
        }
        "edit" {
            if (-not (Test-Path $ConfFile)) { Write-Warn2 "No config. Run 'wyrd setup'."; return }
            $editor = if ($env:EDITOR) { $env:EDITOR } else { "notepad" }
            & $editor $ConfFile
        }
        "apply" {
            # The conf is read at process start, so applying = restarting.
            Write-Info "Applying configuration (restarting the node)..."
            Invoke-Stop; Start-Sleep -Seconds 1; Invoke-Start
        }
        default {
            Write-Err2 "usage: wyrd config [list [--all|<group>]|get <KEY>|set <KEY> <VALUE>|unset <KEY>|path|edit|apply]"
            exit 2
        }
    }
}

# Steward credential slots for external adapters — parity with `wyrd cred`
# (2026-07-31: Windows had NO cred command at all, so a Windows household
# could not store an API token for an item script). Forwards to the same
# CredAdminMain the bash CLI uses; the value is never passed on the command
# line, it is read from a hidden prompt inside that tool.
function Invoke-Cred {
    $rc = Invoke-WyrdJavaClassStream -Class "org.wyrdsekai.server.CredAdminMain" -JavaArgs $Rest
    if ($rc -ne 0 -and $Rest.Count -eq 0) {
        Write-Host "usage: wyrd cred <set|get|list|unset> [slot]"
        Write-Host "       wyrd cred list --all    every slot this build understands"
    }
    return $rc
}

function Invoke-Inference {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }
    $conf = Get-Conf
    switch ($sub) {
        "status" {
            Write-Host "Inference configuration:"
            $enabled = if ($conf.Contains('WYRDSEKAI_LLAMA_ENABLED')) { $conf['WYRDSEKAI_LLAMA_ENABLED'] } else { "(unset)" }
            $url     = if ($conf.Contains('WYRDSEKAI_LLAMA_URL')) { $conf['WYRDSEKAI_LLAMA_URL'] } else { "(unset)" }
            $infUrl  = if ($conf.Contains('WYRDSEKAI_INFERENCE_URL')) { $conf['WYRDSEKAI_INFERENCE_URL'] } else { "(unset)" }
            $backend = if ($conf.Contains('WYRDSEKAI_LLAMA_BACKEND')) { $conf['WYRDSEKAI_LLAMA_BACKEND'] } else { "(not installed)" }
            Write-Host "  WYRDSEKAI_LLAMA_ENABLED = $enabled"
            Write-Host "  WYRDSEKAI_LLAMA_URL     = $url"
            Write-Host "  WYRDSEKAI_INFERENCE_URL = $infUrl"
            Write-Host "  llama.cpp backend       = $backend"
            $model = Resolve-ModelPath
            Write-Host ("  model                   = {0}" -f $(if ($model) { Split-Path $model -Leaf } else { "(none in $ModelsDir)" }))
            if ($conf.Contains('ANTHROPIC_API_KEY')) { Write-Host "  ANTHROPIC_API_KEY       = (set)" }
            if (Test-Path $LlamaServerExe) {
                Write-Host ("  drive :$DrivePort           = {0}" -f $(if (Get-LlamaPid -File $LlamaPidFile) { "running (/health=$(Test-LlamaHealth -Port $DrivePort))" } else { "stopped" }))
                Write-Host ("  voice :$VoicePort           = {0}" -f $(if (Get-LlamaPid -File $VoicePidFile) { "running" } else { "stopped" }))
            }
            if ($enabled -ne 'true' -and $url -eq '(unset)' -and $infUrl -eq '(unset)' -and -not $conf.Contains('ANTHROPIC_API_KEY')) {
                Write-Warn2 "No inference backend configured — companion can't think yet."
                Write-Host  "  Local (recommended):  wyrd inference install"
                Write-Host  "  Remote household node: wyrd inference remote http://<node-ip>:$DrivePort"
                Write-Host  "  Cloud key:             wyrd config set ANTHROPIC_API_KEY sk-..."
            }
        }
        "install" {
            # wyrd inference install [cpu|vulkan|cuda] [--skip-model]
            $backend = $null; $skip = $false; $force = $false
            $instArgs = if ($Rest.Count -gt 1) { $Rest[1..($Rest.Count-1)] } else { @() }
            foreach ($a in $instArgs) {
                if ($a -in @('cpu','vulkan','cuda')) { $backend = $a }
                elseif ($a -eq '--skip-model') { $skip = $true }
                elseif ($a -eq '--force') { $force = $true }
            }
            New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
            if (-not (Test-Path $ConfFile)) { Invoke-Setup }
            Invoke-InferenceInstall -BackendOverride $backend -SkipModel:$skip -Force:$force
        }
        "start" { Import-ConfEnv; Start-LlamaServer }
        "stop"  { Stop-LlamaServer; Write-Ok "Local inference stopped." }
        "restart" {
            # Stop and start the model servers so a new model, context size or flag takes effect.
            Write-Info (_T 'inference.restart.stopping')
            Stop-LlamaServer
            Start-Sleep -Seconds 1
            Import-ConfEnv; Start-LlamaServer
            Write-Ok (_T 'inference.restart.done')
        }
        "remote" {
            # wyrd inference remote <url> - point companions at another node's llama-server
            # or an Ollama. Probed first; saved under the key the server reads
            # (WYRDSEKAI_INFERENCE_URL) and the one this CLI has always shown.
            $url = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            if (-not $url) {
                Write-Err2 "usage: wyrd inference remote <url>"
                Write-Err2 "  example: wyrd inference remote http://198.51.100.20:$DrivePort"
                exit 2
            }
            $url = $url.TrimEnd('/')
            $proto = Test-InferenceProtocol $url
            if ($proto -eq 'none') {
                Write-Err2 "$url answers neither llama-server (/health, /v1/models) nor Ollama (/api/tags) - not saved."
                Write-Err2 "Check the host and port (no trailing /v1), and that the server is up."
                exit 1
            }
            Write-Ok "Detected $proto at $url"
            if ($proto -eq 'ollama') { Write-Info "Companions will use the chat models Ollama lists at $url/api/tags." }
            Set-ConfKey -Key "WYRDSEKAI_INFERENCE_URL" -Value $url
            Set-ConfKey -Key "WYRDSEKAI_LLAMA_URL"     -Value $url
            # The local llama-server is not started while a remote one is the brain;
            # 'wyrd inference install' turns the local stack back on.
            Set-ConfKey -Key "WYRDSEKAI_LLAMA_ENABLED" -Value "false"
            # Neither local server is started while LLAMA_ENABLED is false, so the voice
            # entry must not be registered either (a dead backend was the only one, 0.3.2 test).
            Set-ConfKey -Key "WYRDSEKAI_VOICE_ENABLED" -Value "false"
            Write-Ok "Inference points at $url - 'wyrd restart' to apply. The local llama-server stays off; 'wyrd inference install' brings it back."
        }
        "pause" {
            # The steward takes the GPU for a while. Companions are told once, calmly,
            # and hold still; nothing times out. Durations: 90s, 30m, 2h, 1d (default 1h).
            $dur = if ($Rest.Count -ge 2) { $Rest[1] } else { '1h' }
            $reason = if ($Rest.Count -gt 2) { ($Rest[2..($Rest.Count-1)] -join ' ') } else { '' }
            $secs = ConvertTo-DurationSeconds $dur
            if ($null -eq $secs) { Write-Err2 "Duration like 90s, 30m, 2h or 1d - got '$dur'"; exit 2 }
            $body = @{ seconds = $secs; reason = $reason } | ConvertTo-Json -Compress
            try {
                $resp = Invoke-RestMethod -Method Post -Uri "$(Get-ApiBase)/api/inference/pause" -ContentType 'application/json' -Body $body -TimeoutSec 10
            } catch { Write-Err2 "The server did not answer at $(Get-ApiBase) - is it running?"; exit 1 }
            $why = if ($reason) { " - $reason" } else { '' }
            Write-Ok "Inference paused for $dur$why. Companions will say so once and wait. Resume early: wyrd inference resume"
            if ($resp.pausedUntil) { Write-Host "  paused until $($resp.pausedUntil)" }
        }
        "resume" {
            try {
                Invoke-RestMethod -Method Post -Uri "$(Get-ApiBase)/api/inference/resume" -TimeoutSec 10 | Out-Null
            } catch { Write-Err2 "The server did not answer at $(Get-ApiBase) - is it running?"; exit 1 }
            Write-Ok "Inference resumed."
        }
        "share" {
            # Household inference auto-share "offer" toggle.
            $arg = if ($Rest.Count -ge 2) { $Rest[1] } else { "status" }
            switch ($arg) {
                { $_ -in @('on','true','yes','enable') }   { Set-ConfKey -Key "WYRDSEKAI_INFERENCE_HOUSEHOLD_SHARE" -Value "true";  Write-Ok "Household inference share = true. Apply: wyrd restart" }
                { $_ -in @('off','false','no','disable') }  { Set-ConfKey -Key "WYRDSEKAI_INFERENCE_HOUSEHOLD_SHARE" -Value "false"; Write-Ok "Household inference share = false. Apply: wyrd restart" }
                default {
                    $share  = if ($conf.Contains('WYRDSEKAI_INFERENCE_HOUSEHOLD_SHARE'))  { $conf['WYRDSEKAI_INFERENCE_HOUSEHOLD_SHARE'] }  else { "(unset -> default off)" }
                    $borrow = if ($conf.Contains('WYRDSEKAI_INFERENCE_HOUSEHOLD_BORROW')) { $conf['WYRDSEKAI_INFERENCE_HOUSEHOLD_BORROW'] } else { "(unset -> default on)" }
                    Write-Host "Household inference share (offer GPU): $share"
                    Write-Host "Household inference borrow (use a household GPU): $borrow"
                }
            }
        }
        default { Write-Err2 "usage: wyrd inference [status|install [cpu|vulkan|cuda] [--skip-model]|start|stop|restart|remote <url>|pause [dur] [reason]|resume|share [on|off|status]]"; exit 2 }
    }
}

# W2 (parity with bin/wyrd doctor): HTTPS on :7443 with the household
# certificate and its expiry, the household bus's TLS and login, and every setting that keeps an old
# plain door open during the transition.
# A model on Ollama runs with Ollama's own window (4,096 tokens on many versions) unless told
# otherwise, and the setting our requests carry does not change it; a full turn needs 8192. Reads
# the window of what is loaded (/api/ps) and says when it is too small.
function Invoke-DoctorOllamaWindow {
    $url = [string]$env:WYRDSEKAI_INFERENCE_URL
    if (-not $url) { try { $url = [string]$conf['WYRDSEKAI_INFERENCE_URL'] } catch { $url = '' } }
    if (-not $url -or $url -notlike 'http*') { return }
    $url = $url.TrimEnd('/')
    try { $null = Invoke-WebRequest -Uri ($url + '/api/tags') -UseBasicParsing -TimeoutSec 5 } catch { return }
    try { $ps = Invoke-RestMethod -Uri ($url + '/api/ps') -TimeoutSec 5 } catch { return }
    $models = @()
    $loaded = Get-JProp $ps 'models'
    if ($null -ne $loaded) {
        foreach ($m in $loaded) {
            $n = Get-JProp $m 'name'; if (-not $n) { $n = Get-JProp $m 'model' }; if (-not $n) { $n = '?' }
            $c = [int](Get-JProp $m 'context_length')
            $models += ,@($n, $c)
        }
    }
    if ($models.Count -eq 0) {
        Write-Host ("  ollama       : " + (_T 'doctor.ollama_none' $url))
        return
    }
    $desc = ($models | ForEach-Object { _T 'doctor.ollama_window' $_[0] $(if ($_[1]) { [string]$_[1] } else { _T 'doctor.ollama_unknown' }) }) -join ', '
    $small = @($models | Where-Object { $_[1] -gt 0 -and $_[1] -lt 8192 })
    if ($small.Count -gt 0) {
        Write-Warn2 (_T 'doctor.ollama_small' $url $desc)
    } else {
        Write-Host ("  ollama       : " + (_T 'doctor.ollama_ok' $url $desc))
    }
}

# A companion model running on the processor (a llama-server of ours with no --n-gpu-layers / -ngl)
# and the share of the cores busy right now; a warning at nine tenths, where her own time slows.
# A household's 32-thread box ran two companions' own time at full load for hours and its thermal
# limit reset it in the night (2026-10-05); nothing had said so.
function Get-LocalModelOnCpu {
    try {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name = 'llama-server.exe'" -ErrorAction SilentlyContinue)
    } catch { return $false }
    foreach ($p in $procs) {
        $cl = [string]$p.CommandLine
        if ($cl -like '*--n-gpu-layers*' -or $cl -like '* -ngl *' -or $cl -like '*--gpu-layers*') { continue }
        return $true
    }
    return $false
}

function Invoke-DoctorHostLoad {
    if (-not (Get-LocalModelOnCpu)) { return }
    try {
        $cpus = @(Get-CimInstance Win32_Processor -ErrorAction Stop)
    } catch { return }
    if ($cpus.Count -eq 0) { return }
    $pct = [int][math]::Round(($cpus | Measure-Object -Property LoadPercentage -Average).Average)
    $cores = ($cpus | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
    if (-not $cores) { $cores = [Environment]::ProcessorCount }
    if ($pct -ge 90) {
        Write-Warn2 (_T 'doctor.host_load_hot_pct' $pct $cores)
    } else {
        Write-Host ("  processor    : " + (_T 'doctor.host_load_ok_pct' $pct $cores))
    }
}

# wyrd report: a bundle for the people who make Wyrdsekai — the server log, the settings with every
# token, password and key blanked, versions, hardware, the doctor's and the brain's lines. Written to
# a file the steward reads and then decides to send; nothing is sent from here. Never in it: the data
# directory (souls, memories, the world) and the credential safe. (The Java-under-the-server check
# the Linux doctor runs has no Windows twin: the runtime ships inside Wyrdsekai.exe and changes
# only with the installer, which restarts the node.)
function Hide-ReportSecrets {
    param([string[]]$Lines)
    foreach ($l in $Lines) { $l -replace '^((?:Environment=)?[A-Za-z_]*(?:TOKEN|PASSWORD|PASSWD|SECRET|API_KEY|PRIVATE_KEY|NKEY|SEED)[A-Za-z_]*=).*', '$1<redacted>' }
}
function Invoke-Report {
    $days = 30
    if ($Rest -and $Rest.Count -gt 0 -and ($Rest[0] -match '^\d+$')) { $days = [int]$Rest[0] }
    $outDir = if ($env:WYRDSEKAI_REPORT_DIR) { $env:WYRDSEKAI_REPORT_DIR } else { $env:USERPROFILE }
    $name = "wyrdsekai-report-$($env:COMPUTERNAME)-$(Get-Date -Format 'yyyyMMdd-HHmm')"
    $T = Join-Path ([IO.Path]::GetTempPath()) $name
    New-Item -ItemType Directory -Path $T -Force | Out-Null
    Write-Host ("Collecting the last {0} days: the server log, settings (secrets blanked), versions, hardware, the doctor's and the brain's lines..." -f $days)
    @("collected: $((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))", "host: $env:COMPUTERNAME") | Set-Content (Join-Path $T 'README.txt')
    foreach ($verb in @('version', 'doctor', 'brain plan', 'inference status')) {
        $file = ($verb -replace ' ', '-') + '.txt'
        try { & $PSCommandPath ($verb -split ' ') *>&1 | Out-String | Set-Content (Join-Path $T $file) } catch { "not available: $_" | Set-Content (Join-Path $T $file) }
    }
    try { Invoke-RestMethod -Uri "http://127.0.0.1:$RestPort/api/version" -TimeoutSec 3 | ConvertTo-Json | Set-Content (Join-Path $T 'api-version.json') } catch { '{"note":"the node did not answer"}' | Set-Content (Join-Path $T 'api-version.json') }
    if (Test-Path $ConfFile) { Hide-ReportSecrets (Get-Content $ConfFile) | Set-Content (Join-Path $T 'wyrdsekai.conf') }
    try { Get-Service 'Wyrdsekai*' -ErrorAction SilentlyContinue | Format-Table Name, Status, StartType -AutoSize | Out-String | Set-Content (Join-Path $T 'services.txt') } catch { }
    $hw = @()
    try { $hw += '## os'; $hw += (Get-CimInstance Win32_OperatingSystem | Select-Object Caption, Version, OSArchitecture | Out-String) } catch { }
    try { $hw += '## cpu'; $hw += (Get-CimInstance Win32_Processor | Select-Object Name, NumberOfCores, NumberOfLogicalProcessors, LoadPercentage | Out-String) } catch { }
    try { $hw += '## memory'; $hw += ("total GB: {0}" -f [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)) } catch { }
    try { $hw += '## gpu'; $hw += (Get-CimInstance Win32_VideoController | Select-Object Name, AdapterRAM, DriverVersion | Out-String) } catch { }
    try { $hw += '## disk'; $hw += (Get-PSDrive -Name ($DataDir.Substring(0, 1)) | Select-Object Used, Free | Out-String) } catch { }
    $hw | Set-Content (Join-Path $T 'hardware.txt')
    if (Test-Path $LogFile) {
        $since = (Get-Date).AddDays(-$days)
        $lines = Get-Content $LogFile -Tail 200000
        $lines | Set-Content (Join-Path $T 'server.log')
        Add-Content (Join-Path $T 'README.txt') ("server.log lines: {0} (the last {1} days are what the file holds up to {2:yyyy-MM-dd})" -f $lines.Count, $days, $since)
    }
    Add-Content (Join-Path $T 'README.txt') @"

What is in this bundle: the server log, the settings with every token, password and key blanked,
versions, the hardware as Windows reports it, and the doctor's, the brain's and the inference lines
as they read when it was made.
What is not: the data directory (the companions' souls, memories and world), the credential safe,
and anything else that is theirs or yours.
Read it before you send it: the log holds short lines of what the companions said.
"@
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    $zip = Join-Path $outDir "$name.zip"
    if (Test-Path $zip) { Remove-Item $zip -Force }
    Compress-Archive -Path $T -DestinationPath $zip
    Remove-Item -Recurse -Force $T
    Write-Host ("Written: {0} ({1:N1} MB)" -f $zip, ((Get-Item $zip).Length / 1MB))
    Write-Host "Read it before you send it: the log holds short lines of what the companions said. The data directory is not in it."
}

# A room script a companion wrote that failed three times is set aside (BrokenRoomScripts): the
# room runs without it until she writes it again. The record is <data>\scripts\.broken\state.json.
function Invoke-DoctorRoomScripts {
    $state = Join-Path $DataDir "scripts\.broken\state.json"
    if (-not (Test-Path $state)) { return }
    $rows = @()
    try {
        $d = Get-Content $state -Raw | ConvertFrom-Json
        foreach ($p in ($d.PSObject.Properties | Sort-Object Name)) {
            $n = $p.Value
            if ($null -eq $n) { continue }
            $aside = Get-JProp $n 'setAside'
            if ($aside -eq $true) {
                $err = ([string](Get-JProp $n 'lastError')) -replace '\s+', ' '   # one line: a parse error quotes the script across lines
                if ($err.Length -gt 90) { $err = $err.Substring(0, 90) }
                $rows += ("{0} — {1}" -f $p.Name, $err)
            }
        }
    } catch { return }
    if ($rows.Count -eq 0) { return }
    Write-Host ""
    Write-Warn2 (_T 'doctor.room_scripts' ([string]$rows.Count))
    foreach ($r in $rows) { Write-Host ("    {0}" -f $r) }
}

function Invoke-DoctorHouseholdTls {
    param($ServerPid)
    Write-Host (_T 'doctor.tls_header')
    $conf = Get-Conf
    $tlsDir = Join-Path $DataDir "tls"
    $caPem = Join-Path $tlsDir "household-ca.pem"
    if (-not (Test-Path $caPem)) {
        Write-Warn2 ((_T 'doctor.tls_no_ca' $tlsDir).Trim())
    } else {
        $ca = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList $caPem
        $fp = ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($ca.RawData))).Replace('-', '').ToLower()
        Write-Host (_T 'doctor.tls_ca' $fp)
        $tlsPort = if ($conf['WYRDSEKAI_TLS_PORT']) { $conf['WYRDSEKAI_TLS_PORT'] } else { '7443' }
        $leafPem = Join-Path $tlsDir "household-leaf.pem"
        if ($conf['WYRDSEKAI_TLS_ENABLED'] -eq 'false') {
            Write-Warn2 ((_T 'doctor.tls_https_off').Trim())
        } elseif ($ServerPid -and (Test-Path $leafPem)) {
            $probe = Test-HubHttps -Fingerprint $fp -Port ([int]$tlsPort)
            if ($probe -like 'OK *') {
                $days = [int]$probe.Substring(3)
                if ($days -lt 30) { Write-Warn2 ((_T 'doctor.tls_https_expiring' $tlsPort $days).Trim()) }
                else { Write-Host (_T 'doctor.tls_https_ok' $tlsPort $days) }
            } elseif ($probe -like 'BADCERT *') {
                Write-Warn2 ((_T 'doctor.tls_https_badcert' $tlsPort $probe.Substring(8)).Trim())
            } else {
                Write-Warn2 ((_T 'doctor.tls_https_down' $tlsPort).Trim())
            }
        }
    }
    try {
        $v = Invoke-RestMethod -Uri "http://127.0.0.1:8222/varz" -TimeoutSec 3
        if ($v.auth_required) { Write-Host (_T 'doctor.tls_bus_auth_on') } else { Write-Err2 ((_T 'doctor.tls_bus_auth_off').Trim()) }
        if ($v.tls_required) { Write-Host (_T 'doctor.tls_bus_tls_on') } else { Write-Warn2 ((_T 'doctor.tls_bus_tls_off').Trim()) }
    } catch { }
    $plain = [ordered]@{
        'WYRDSEKAI_HTTP_LAN_PLAINTEXT' = 'doctor.tls_plain_http'
        'WYRDSEKAI_NATS_LAN_PLAINTEXT' = 'doctor.tls_plain_bus'
        'WYRDSEKAI_TUNNEL_ALLOW_PLAINTEXT' = 'doctor.tls_plain_tunnel'
        'WYRDSEKAI_RELAY_ALLOW_PLAINTEXT_REQUESTS' = 'doctor.tls_plain_requests'
    }
    foreach ($k in $plain.Keys) {
        if ($conf[$k] -eq 'true') { Write-Warn2 ((_T 'doctor.tls_plain_setting' $k (_T $plain[$k])).Trim()) }
    }
    $hb = $conf['WYRDSEKAI_HTTP_BIND']
    if ($hb -and $hb -notmatch '^(127\.|localhost$|::1$)') { Write-Warn2 ((_T 'doctor.tls_plain_setting' 'WYRDSEKAI_HTTP_BIND' (_T 'doctor.tls_plain_http')).Trim()) }
}

function Invoke-Doctor {
    Write-Host "wyrd doctor:"
    # jpackage ships a minimal jlink runtime (no standalone java.exe — the JVM is
    # embedded in Wyrdsekai.exe), so check the runtime dir, not java.exe.
    $runtime = Join-Path $InstallDir "runtime"
    Write-Host ("  bundled JRE  : {0}" -f $(if (Test-Path $runtime) { "ok ($runtime)" } else { "MISSING" }))
    Write-Host ("  launcher     : {0}" -f $(if (Test-Path $ServerExe) { "ok" } else { "MISSING ($ServerExe)" }))
    Write-Host ("  nats-server  : {0}" -f $(if (Test-Path (Join-Path $AppDir 'nats-server.exe')) { "bundled" } else { "absent (Between single-node only)" }))
    Write-Host ("  data dir     : {0}" -f $(if (Test-Path $DataDir) { "ok ($DataDir)" } else { "absent - run 'wyrd setup'" }))
    Write-Host ("  config       : {0}" -f $(if (Test-Path $ConfFile) { "ok" } else { "absent - run 'wyrd setup'" }))
    $model = Resolve-ModelPath
    Write-Host ("  llama.cpp    : {0}" -f $(if (Test-Path $LlamaServerExe) { "ok ($LlamaDir)" } else { "not installed - run 'wyrd inference install'" }))
    Write-Host ("  model        : {0}" -f $(if ($model) { "ok ($(Split-Path $model -Leaf))" } else { "none in $ModelsDir" }))
    Write-Host ("  goose        : {0}" -f $(if (Test-Path $GooseExe) { "ok ($GooseDir)" } else { "not installed - run 'wyrd coding install goose'" }))
    Write-Host ("  web search   : {0}" -f $(if (Test-Path $MetasearchExe) { "metasearch ($MetasearchDir)" } else { "DuckDuckGo fallback (run 'wyrd search install' for metasearch)" }))
    $serverPid = Get-ServerPid
    Write-Host ("  server       : {0}" -f $(if ($serverPid) { "running (pid $serverPid), /health=$(Test-Health)" } else { "stopped" }))
    # The inference queue in plain words (parity with bin/wyrd doctor): the companion's
    # in-fiction line for a backed-up queue is hers; the numbers are the steward's.
    if ($serverPid) {
        try {
            $h = Invoke-RestMethod -Uri "$(Get-ApiBase)/health" -TimeoutSec 3
            $inf = $h.inference
            if ($inf) {
                $p95 = [double]$inf.p95LatencyMs / 1000.0
                $line = ("{0} in flight, {1} waiting (max {2}); p95 {3:N1}s over {4} requests" -f $inf.inFlight, $inf.queued, $inf.maxConcurrency, $p95, $inf.latencySamples)
                if ($inf.paused) { $line += "; PAUSED until $($inf.pausedUntil) ($($inf.pauseReason))" }
                if ([int]$inf.queued -ge 5) {
                    Write-Warn2 "inference    : $line - companions answer slowly; raise WYRDSEKAI_INFERENCE_CONCURRENCY only if the server has slots"
                } else {
                    Write-Host ("  inference    : {0}" -f $line)
                }
            }
        } catch { }
    }
    Write-Host ("  port $RestPort   : {0}" -f $(if (Test-PortListening) { "listening" } else { "free" }))
    Invoke-DoctorHouseholdTls $serverPid
    Invoke-DoctorRoomScripts
    Invoke-DoctorOllamaWindow
    Invoke-DoctorHostLoad
    Invoke-DoctorHermod
    # Releases: this node, and the two programs it leans on
    if ((Get-UpdateMode) -ne 'off') {
        $inst = Get-InstalledRelease; $lat = Get-LatestRelease $ReleaseRepo
        if (-not $lat) { Write-Host ("  release      : {0}" -f (_T 'doctor.release_unknown' $inst)) }
        elseif (Test-VersionNewer $lat $inst) { Write-Host ("  release      : {0}" -f (_T 'doctor.release_newer' $inst $lat)) }
        else { Write-Host ("  release      : {0}" -f (_T 'doctor.release' $inst $lat)) }
        if (Test-Path $CodeZaikuBat) {
            $czv = $null; try { $czv = ((& $CodeZaikuBat --version 2>$null | Out-String) -replace '[^\d.]', ' ').Trim().Split(' ')[0] } catch { }
            $czl = Get-LatestRelease 'Wyrdsekai/codezaiku'
            if ($czl -and $czv -and (Test-VersionNewer $czl $czv)) { Write-Host ("  codezaiku    : {0}" -f (_T 'doctor.sibling_newer' 'codezaiku' $czv $czl 'wyrd coding update codezaiku')) }
            else { Write-Host ("  codezaiku    : {0}" -f (_T 'doctor.sibling' 'codezaiku' $(if ($czv) { $czv } else { '?' }) $(if ($czl) { $czl } else { '?' }))) }
        }
        $rz = Get-ResearchZoshoCmd
        if ($rz) {
            $rzv = $null; try { $rzv = ((& $rz version 2>$null | Out-String) -replace '[^\d.]', ' ').Trim().Split(' ')[0] } catch { }
            $rzl = Get-LatestRelease 'Wyrdsekai/researchzosho'
            if ($rzl -and $rzv -and (Test-VersionNewer $rzl $rzv)) { Write-Host ("  researchzosho: {0}" -f (_T 'doctor.sibling_newer' 'researchzosho' $rzv $rzl 'wyrd researcher update')) }
            else { Write-Host ("  researchzosho: {0}" -f (_T 'doctor.sibling' 'researchzosho' $(if ($rzv) { $rzv } else { '?' }) $(if ($rzl) { $rzl } else { '?' }))) }
        }
    }
    # The library's model: sharing the companions' brain is the default. Said as information, with the
    # command that gives it a model of its own; never a warning.
    $rzg = Get-ResearchZoshoCmd
    if ($rzg) {
        $sugg = @(Get-RzGpuSuggestion $rzg)
        for ($i = 0; $i -lt $sugg.Count; $i++) { Write-Host ("{0}{1}" -f $(if ($i -eq 0) { "  library      : " } else { "                 " }), $sugg[$i]) }
    }
}

function Invoke-Help {
    Write-Host @"
Wyrdsekai - Windows management CLI

Usage: wyrd <command> [args]

Lifecycle:
  setup                 create data dir + write config + show first encounter
  start                 launch the server
  stop                  stop the server
  restart               stop then start
  status                process + REST health + config summary
  log | logs            tail -f the server log
  report [days]         write a report bundle for the Wyrdsekai authors (log, settings without secrets, versions, hardware); nothing is sent
  version [--mesh]      installed build (from the jar); --mesh = peers too
  update [status]       this release, the latest, the mode (WYRDSEKAI_UPDATE = check|auto|off)
  update now [VER] [--yes]  download the latest (or VER) .msi from the GitHub release, verify, install
  update auto on|off    let the node download and verify a newer release at a quiet moment
  update <file.msi>     install a downloaded release

Config:
  config list           print wyrdsekai.conf
  config get <KEY>      read one key
  config set <KEY> <V>  set one key (restart to apply)

Data:
  backup                snapshot DBs/identity/souls/search into backups\ (keep 5)
  restore [<name>]      list backups, or restore one (server must be stopped)
  state dump            unified JSON snapshot of every household state store
  recover <key> <pass>  reset the steward password via the recovery key
  soul list | rename <old> <new> | archive <name> [why]
                        the souls this node keeps (rename/archive with the server stopped)
  seed generate [<companion>] [--out <file>] | verify <file> | restore <file>
                        the Recovery Seed: a sealed copy that brings a companion back (steward only)

Visitors (the MCP door):
  visitors [list]                      who is in, as what, through which door
  visitors dismiss|vouch|unvouch <user> walk a visitor out; let an account in at the Nexus; take that back

Mail:
  mail [log] [limit]                   who wrote to whom and when (steward; never subjects or bodies)

Rooms (steward):
  rooms [list]                         every room: who made it, doorways, who is in it, markup flag
  rooms demolish <room>                take a made room down (founding rooms, Homes, occupied rooms refused)
  rooms repair <room>                  mend a companion's failing room script now (a copy through the coding helper)
  rooms prune [--duplicates] [--yes]   list the junk (markup ids; later copies of a name with --duplicates), --yes demolishes

Inference:
  inference status                     show backend + local llama state
  inference install [cpu|vulkan|cuda]  GPU-detect, fetch llama.cpp + model, enable local
  inference start | stop | restart     manage the local llama-server(s)
  inference remote <url>               point companions at a remote llama-server or Ollama (probed first)
  inference pause [90s|30m|2h|1d] [why] borrow the GPU: companions are told once and hold still
  inference resume                     give it back early
  model [status|verify|update <id>|rollback <id>|check|history]
                                       release-index model lifecycle (models-index.json)
  brain status|plan|setup|enable|disable
                                       single-model serving profile: one large sparse model on the drive port (opt-in)
  hermod status|grants|models|proposals
                                       inspect Hermod 0.4.0 house pool, grants, models, and proposals

Coding:
  coding status                        show default backend + goose state
  coding install goose [--force]       fetch the goose binary (default coding backend)
Researcher (ResearchZosho, the research librarian):
  researcher setup [--yes]             install it if missing, run its setup, connect this node (the wizard)
  researcher link [url] [--token T]    connect to a librarian already running (default http://127.0.0.1:4649);
                 [--wait MIN]          without a token it asks the owner to be let in and waits for the answer
  researcher status                    what is installed, registered, and answering
  researcher gpu [<machine>|shared]    where the library's model runs; a model on another machine, or the brain again
  researcher update                    the librarian's own updater: latest release, verified, restarted
Items:
  items check [dir...]                 every item's world.* calls against the API this build serves

Search:
  search status                        show web-search backend (metasearch vs DuckDuckGo)
  search install [--force]             install metasearch (Searxng-quality, no Docker)
  search start | stop                  manage the local metasearch process

Oracle (forecasting sidecar, :7073):
  oracle status                        show oracle process + /health + venv
  oracle bootstrap [--force]           pip-install the bundled oracle-core wheel
  oracle start | stop | restart        manage the oracle-server process

Household / federation:
  whoami | contacts | zones            naming admin (DID identity + directory)
  block | unblock | blocks | safety    naming-admin safety surface
  zone [federate|accept|revoke|status] zone federation (thin REST)
  federate <propose|accept|revoke|status [--mesh]|list|join|code|household-key>
  invite | key | journal | recipes | library
  login | logout                       persist/clear a steward session token
  phone invite [--relay <url>] [--fingerprint <fp>]
                                       pair the mobile app: prints a QR and a wyrdphone:// link

Housekeeping:
  doctor                prereqs, ports, health
  uninstall             stop + optional data wipe + msiexec /x
  purge [-y]            stop + WIPE data dir (+ reinstall from WYRDSEKAI_MSI)

Not yet on Windows (use a Linux/macOS node or the REST API on :$RestPort):
  daemon  relay-server  rendezvous  web  reseed  embed-migrate  embedding-model
  verify-release  residency  connect  bond  issue  voice  reset  nuke

Data dir : $DataDir
Config   : $ConfFile
Locale   : $($script:WyrdLocale) (WYRDSEKAI_LOCALE / WYRDSEKAI_LANG; catalogs: scripts\i18n\wyrd_<locale>.json)
"@
}

# ── Household join ( — parity with bin/wyrd `do_join`) ───
# `wyrd join <host[:port]> --household-key <key>` auto-adds THIS node to a hub's
# home zone via the hub's pre-shared household key. Forwarded verbatim to
# RelayNkeyAdminMain so the crypto / HTTP / JDBC enrollment path is shared.
function Invoke-Join {
    Write-Info "Joining household..."
    $rc = Invoke-WyrdJavaClass -Class "org.wyrdsekai.server.RelayNkeyAdminMain" `
        -JavaArgs (@("household-join") + $Rest)
    if ($rc -ne 0) { Write-Err2 "household join failed (exit $rc)." }
}

# `wyrd household key` prints the hub's active household key (generating one if
# none), via the local REST surface — the key a peer hands to `wyrd join`.
function Invoke-Household {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "help" }
    switch ($sub) {
        "key" {
            $base = "http://127.0.0.1:$RestPort"
            $resp = $null
            try {
                $resp = Invoke-RestMethod -Uri "$base/api/pair/household-key" -TimeoutSec 5
            } catch {
                try {
                    $resp = Invoke-RestMethod -Method Post `
                        -Uri "$base/api/pair/household-key/generate" -TimeoutSec 5
                } catch {
                    Write-Err2 "Could not reach the local server on $base — is the zone running?"
                    return
                }
            }
            # The join key is <key>.<home_ca_fp>: the joining machine checks it reached this home
            # (its certificate) before it sends the key ( W2).
            if ($resp -and $resp.join_key) { Write-Host $resp.join_key }
            elseif ($resp -and $resp.key) { Write-Host $resp.key }
            else { Write-Err2 "No household key in server response." }
        }
        "join" { $script:Rest = $Rest[1..($Rest.Count-1)]; Invoke-Join }
        "quiet" {
            # Quiet hours kept in the record: show, set HH:MM-HH:MM, or off (steward).
            $token = Get-SessionToken
            if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
            $hdr = @{ Authorization = "Bearer $token" }
            try {
                if ($Rest.Count -ge 2) {
                    $d = Invoke-RestMethod -Method Post -Uri "$(Get-ApiBase)/api/household/quiet" -Headers $hdr -ContentType 'application/json' -Body (@{ window = $Rest[1] } | ConvertTo-Json) -TimeoutSec 15
                } else {
                    $d = Invoke-RestMethod -Uri "$(Get-ApiBase)/api/household/quiet" -Headers $hdr -TimeoutSec 15
                }
            } catch {
                $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
                if ($code -eq 403) { Write-Err2 "Only the steward sets quiet hours."; exit 1 }
                Write-Err2 "The server did not answer at $(Get-ApiBase) - is it running?"; exit 1
            }
            $w = if ($d.window) { $d.window } else { "none" }
            $now = if ($d.quietNow) { "  (quiet now)" } else { "" }
            Write-Host "Quiet hours: $w$now  [$($d.source)]"
        }
        default {
            Write-Host "Usage:"
            Write-Host "  wyrd household key"
            Write-Host "       Print this hub's active household key (generates one if none)."
            Write-Host "  wyrd household quiet [HH:MM-HH:MM | off]"
            Write-Host "       Show or set the household quiet hours, kept in the record (steward)."
            Write-Host "  wyrd join <host[:port]> --household-key <key>"
            Write-Host "       Auto-add this node to the hub's home zone (run on the joining node)."
        }
    }
}

# ── W9 parity commands (ported from bin/wyrd — see each do_* there) ──────────

function Invoke-Log {
    if (Test-Path $LogFile) { Get-Content $LogFile -Tail 50 -Wait }
    else { Write-Err2 (_T 'log.no_log_at' $LogFile) }
}

function Invoke-Backup {
    # Consistency note: copying live libSQL files while the server writes can
    # capture a mid-transaction state. Warn (don't block) — a slightly-stale
    # backup beats no backup. (Parity with bin/wyrd do_backup.)
    if (Get-ServerPid) { Write-Warn2 (_T 'backup.live_warning') }
    $backupDir = Join-Path $DataDir "backups"
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $ts = Get-Date -Format "yyyyMMdd-HHmmss"
    $backupPath = Join-Path $backupDir "wyrdsekai-$ts"
    New-Item -ItemType Directory -Force -Path $backupPath | Out-Null
    Write-Host (_T 'backup.creating' $backupPath)

    Get-ChildItem -Path $DataDir -Filter *.db -File -ErrorAction SilentlyContinue | ForEach-Object {
        Copy-Item $_.FullName -Destination $backupPath -Force
        Write-Host "  $($_.Name)"
    }
    if (Test-Path (Join-Path $DataDir "jetstream")) {
        Copy-Item (Join-Path $DataDir "jetstream") -Destination (Join-Path $backupPath "jetstream") -Recurse -Force
        Write-Host "  jetstream/"
    }
    foreach ($f in @("node-identity.json", "nats.conf")) {
        $p = Join-Path $DataDir $f
        if (Test-Path $p) { Copy-Item $p -Destination $backupPath -Force }
    }
    foreach ($d in @("search", "lucene", "souls", "tls", "nats")) {
        $p = Join-Path $DataDir $d
        if (Test-Path $p) {
            Copy-Item $p -Destination (Join-Path $backupPath $d) -Recurse -Force
            Write-Host "  $d/"
        }
    }
    foreach ($f in @("contacts", "my-zones", "blocks")) {
        $p = Join-Path $DataDir $f
        if (Test-Path $p) { Copy-Item $p -Destination $backupPath -Force; Write-Host "  $f" }
    }
    if (Test-Path $ConfFile) {
        Copy-Item $ConfFile -Destination (Join-Path $backupPath "wyrdsekai.conf") -Force
        Write-Host "  wyrdsekai.conf"
    }

    $sumObj = Get-ChildItem $backupPath -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum
    $sum = if ($sumObj -and $sumObj.Sum) { $sumObj.Sum } else { 0 }
    $size = "{0:N1} MB" -f ($sum / 1MB)
    Write-Host ""
    Write-Host (_T 'backup.complete' $backupPath $size)

    # Prune old backups (keep 5 — parity with bin/wyrd)
    Get-ChildItem $backupDir -Directory -Filter "wyrdsekai-*" -ErrorAction SilentlyContinue |
        Sort-Object CreationTime -Descending | Select-Object -Skip 5 | ForEach-Object {
            Remove-Item $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host (_T 'backup.pruned' $_.Name)
        }
}

function Invoke-Restore {
    $name = if ($Rest.Count -ge 1) { $Rest[0] } else { $null }
    $backupsRoot = Join-Path $DataDir "backups"
    if (-not $name) {
        Write-Host (_T 'restore.available_header')
        Get-ChildItem $backupsRoot -Directory -Filter "wyrdsekai-*" -ErrorAction SilentlyContinue |
            Sort-Object CreationTime -Descending | ForEach-Object {
                $sumObj = Get-ChildItem $_.FullName -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum
                $sum = if ($sumObj -and $sumObj.Sum) { $sumObj.Sum } else { 0 }
                Write-Host ("  {0}  ({1:N1} MB)" -f $_.Name, ($sum / 1MB))
            }
        Write-Host ""
        Write-Host (_T 'restore.usage')
        Write-Host (_T 'restore.example')
        exit 1
    }
    $backupPath = $name
    if (-not (Test-Path $backupPath)) { $backupPath = Join-Path $backupsRoot $name }
    if (-not (Test-Path $backupPath)) { Write-Err2 (_T 'restore.not_found' $backupPath); exit 1 }

    Write-Host (_T 'restore.from' $backupPath)
    Write-Host (_T 'restore.warning')
    Write-Host ""
    $confirm = Read-Host (_T 'restore.prompt_continue')
    if ($confirm -ne 'y') { Write-Host (_T 'restore.cancelled'); exit 1 }

    Get-ChildItem -Path $backupPath -Filter *.db -File -ErrorAction SilentlyContinue | ForEach-Object {
        Copy-Item $_.FullName -Destination $DataDir -Force
        Write-Host "  $($_.Name)"
    }
    foreach ($f in @("node-identity.json", "contacts", "my-zones", "blocks")) {
        $p = Join-Path $backupPath $f
        if (Test-Path $p) { Copy-Item $p -Destination $DataDir -Force }
    }
    foreach ($d in @("jetstream", "search", "lucene", "souls")) {
        $src = Join-Path $backupPath $d
        if (Test-Path $src) {
            $dst = Join-Path $DataDir $d
            if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
            Copy-Item $src -Destination $dst -Recurse -Force
        }
    }
    $bc = Join-Path $backupPath "wyrdsekai.conf"
    if (Test-Path $bc) {
        Copy-Item $bc -Destination $ConfFile -Force
        Write-Host (_T 'restore.config_path' $ConfFile)
    }
    Write-Host ""
    Write-Host (_T 'restore.complete')
}

function Invoke-Recover {
    $rkey = if ($Rest.Count -ge 1) { $Rest[0] } else { $null }
    $newPass = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
    if (-not $rkey -or -not $newPass) {
        Write-Host (_T 'recover.usage')
        Write-Host ""
        Write-Host (_T 'recover.help_1')
        Write-Host (_T 'recover.help_2')
        exit 1
    }
    Write-Host (_T 'recover.resetting')
    try {
        $body = @{ recoveryKey = $rkey; newPassword = $newPass } | ConvertTo-Json -Compress
        $resp = Invoke-RestMethod -Method Post -Uri "$(Get-ApiBase)/api/auth/recover" -ContentType 'application/json' -Body $body -TimeoutSec 15
        Write-Host (Get-JProp $resp 'message' (Get-JProp $resp 'error' "$resp"))
    } catch {
        Write-Err2 "recover failed: $_"
        exit 1
    }
}

function Invoke-ResetZone {
    $rkey = if ($Rest.Count -ge 1) { $Rest[0] } else { $null }
    if (-not $rkey) {
        Write-Host (_T 'reset_zone.usage')
        Write-Host ""
        Write-Host (_T 'reset_zone.help_1')
        Write-Host (_T 'reset_zone.help_2')
        Write-Host (_T 'reset_zone.help_3')
        exit 1
    }
    Write-Host (_T 'reset_zone.warning')
    Write-Host (_T 'reset_zone.restart_needed')
    $confirm = Read-Host "Continue? (y/N)"
    if ($confirm -ne 'y') { Write-Host "Cancelled."; exit 1 }
    try {
        $body = @{ recoveryKey = $rkey } | ConvertTo-Json -Compress
        $resp = Invoke-RestMethod -Method Post -Uri "$(Get-ApiBase)/api/auth/reset-zone" -ContentType 'application/json' -Body $body -TimeoutSec 15
        Write-Host (Get-JProp $resp 'message' (Get-JProp $resp 'error' "$resp"))
    } catch { Write-Err2 "reset-zone failed: $_"; exit 1 }
}

# ── Releases: what runs, what is out, and installing it ────────────────────
# The node's version is the VERSION file the installer ships beside the program; the
# latest release comes from GitHub and is remembered for a day under the data dir. The
# install is msiexec's own upgrade (database snapshot, MajorUpgrade), elevated by UAC.
$ReleaseRepo = "Wyrdsekai/wyrdsekai"

function Get-InstalledRelease {
    foreach ($f in @((Join-Path $AppDir "VERSION"), (Join-Path $InstallDir "VERSION"))) {
        if (Test-Path $f) { $v = (Get-Content $f -Raw).Trim(); if ($v) { return $v } }
    }
    $repoRoot = Join-Path $AppDir "..\.."
    if (Test-Path (Join-Path $repoRoot ".git")) { return "dev" }
    return "unknown"
}

function Test-ReleaseVersion([string]$v) { return ($v -match '^\d+\.\d+\.\d+$') }

function Test-VersionNewer([string]$a, [string]$b) {
    # true when $a > $b on the numeric base (suffixes ignored)
    $pa = ($a -split '[~-]')[0]; $pb = ($b -split '[~-]')[0]
    try { return ([version]$pa) -gt ([version]$pb) } catch { return $false }
}

function Get-LatestRelease([string]$Repo, [switch]$Fresh) {
    $slug = $Repo.Split('/')[1]
    $cache = Join-Path $DataDir "latest-$slug.txt"
    if (-not $Fresh -and (Test-Path $cache) -and ((Get-Date) - (Get-Item $cache).LastWriteTime).TotalHours -lt 24) {
        $v = (Get-Content $cache -Raw).Trim(); if (Test-ReleaseVersion $v) { return $v }
    }
    try {
        $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers @{ 'User-Agent' = 'wyrdsekai-cli'; 'Accept' = 'application/vnd.github+json' } -TimeoutSec 10
        $v = "$($rel.tag_name)"; if ($v.StartsWith('v')) { $v = $v.Substring(1) }
        if (Test-ReleaseVersion $v) { New-Item -ItemType Directory -Force -Path $DataDir | Out-Null; Set-Content -Path $cache -Value $v -Encoding ASCII; return $v }
    } catch { }
    if (Test-Path $cache) { $v = (Get-Content $cache -Raw).Trim(); if (Test-ReleaseVersion $v) { return $v } }
    return $null
}

function Get-UpdateMode {
    $conf = Get-Conf
    $m = if ($env:WYRDSEKAI_UPDATE) { $env:WYRDSEKAI_UPDATE } elseif ($conf.Contains('WYRDSEKAI_UPDATE')) { $conf['WYRDSEKAI_UPDATE'] } else { 'check' }
    $m = "$m".Trim().ToLowerInvariant()
    if ($m -eq 'auto' -or $m -eq 'off') { return $m }
    return 'check'
}

function Get-UpdateWindow {
    $conf = Get-Conf
    if ($env:WYRDSEKAI_UPDATE_WINDOW) { return $env:WYRDSEKAI_UPDATE_WINDOW }
    if ($conf.Contains('WYRDSEKAI_UPDATE_WINDOW')) { return $conf['WYRDSEKAI_UPDATE_WINDOW'] }
    return '03:00-05:00'
}

function Show-UpdateStatus {
    $installed = Get-InstalledRelease; $mode = Get-UpdateMode
    Write-Host (_T 'update.status.installed' $installed)
    if ($mode -eq 'off') { Write-Host (_T 'update.status.mode' $mode); return }
    $latest = Get-LatestRelease $ReleaseRepo
    if ($latest) { Write-Host (_T 'update.status.latest' $latest) } else { Write-Host (_T 'update.status.latest_unknown') }
    Write-Host (_T 'update.status.mode' $mode)
    if ($latest -and (Test-VersionNewer $latest $installed)) {
        Write-Host (_T 'update.status.newer' $latest)
        Write-Host "  (on Windows the node downloads and verifies it; the install itself asks for elevation, so it is a person's step)"
        if (-not (Test-ReleaseVersion $installed)) { Write-Host (_T 'update.status.dev') }
    } elseif ($latest) { if (Test-ReleaseVersion $installed) { Write-Host (_T 'update.status.current') } else { Write-Host (_T 'update.status.dev') } }
}

# With -From, a household node's http url (nodes update each other): the installer's bytes are taken
# from that node first, over the house network; the SHA256SUMS always come from the release itself.
function Get-ReleaseArtifact([string]$Version, [string]$From = '') {
    $dir = Join-Path $DataDir "updates"; New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $art = "Wyrdsekai-$Version.msi"; $base = "https://github.com/$ReleaseRepo/releases/download/v$Version"
    $msi = Join-Path $dir $art; $sums = Join-Path $dir "SHA256SUMS.$Version"
    $prev = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try {
        if (-not (Test-Path $msi) -and $From) {
            # The household door is HTTPS with the household certificate: curl.exe with the household
            # CA this node holds. Without curl.exe or the CA, the peer is passed over for the release.
            $ca = Join-Path $DataDir "tls\household-ca.pem"
            $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
            if ($From -like 'https://*' -and -not ($curl -and (Test-Path $ca))) { $From = '' }
        }
        if (-not (Test-Path $msi) -and $From) {
            Write-Info (_T 'update.now.from_peer' $art ($From -replace '^https?://', ''))
            try {
                $uri = "{0}/api/update/artifact/{1}" -f $From.TrimEnd('/'), $art
                if ($From -like 'https://*') {
                    & $curl.Source -fsSL --cacert $ca -o "$msi.partial" $uri
                    if ($LASTEXITCODE -ne 0) { throw "curl exit $LASTEXITCODE" }
                } else {
                    Invoke-WebRequest -Uri $uri -OutFile "$msi.partial" -UseBasicParsing
                }
                Move-Item -Force "$msi.partial" $msi
            } catch {
                Remove-Item -Force "$msi.partial" -ErrorAction SilentlyContinue
                Write-Info (_T 'update.now.peer_missed')
            }
        }
        if (-not (Test-Path $msi)) {
            Write-Info (_T 'update.now.downloading' $art)
            Invoke-WebRequest -Uri "$base/$art" -OutFile "$msi.partial" -UseBasicParsing
            Move-Item -Force "$msi.partial" $msi
        }
        # The checksums: from the release itself; when the release cannot be reached, the copy
        # another household machine fetched from it and passed on over the signed Between.
        try { Invoke-WebRequest -Uri "$base/SHA256SUMS" -OutFile "$sums.fetch" -UseBasicParsing; Move-Item -Force "$sums.fetch" $sums }
        catch {
            Remove-Item -Force "$sums.fetch" -ErrorAction SilentlyContinue
            if (Test-Path "$sums.household") { $sums = "$sums.household"; Write-Info (_T 'update.now.sums_from_household') }
            else { Write-Err2 "the release has no SHA256SUMS - refusing an unverified install"; return $null }
        }
    } finally { $ProgressPreference = $prev }
    Write-Info (_T 'update.now.verifying')
    $line = Select-String -Path $sums -Pattern ("\s\*?" + [regex]::Escape($art) + "$") | Select-Object -First 1
    if (-not $line) { Write-Err2 "$art is not listed in the release's SHA256SUMS"; return $null }
    $expected = ($line.Line -split '\s+')[0]
    $actual = (Get-FileHash -Path $msi -Algorithm SHA256).Hash
    if ($actual -ine $expected) { Write-Err2 (_T 'update.now.mismatch'); Remove-Item -Force $msi -ErrorAction SilentlyContinue; return $null }
    return $msi
}

function Install-ReleaseArtifact([string]$Path) {
    Write-Info (_T 'update.installing' $Path)
    # The installer cannot replace a jar the running node holds open. It schedules the
    # replacement for the next reboot and returns 3010, and the node kept running the OLD
    # code while this launcher said it had updated (found in the 0.4.1 install test). So the
    # node and the tray are stopped first and started again afterwards.
    $wasRunning = [bool](Get-ServerPid)
    if ($wasRunning) { Invoke-Stop }
    $tray = Get-Process Wyrdsekai.Tray -ErrorAction SilentlyContinue
    $trayPath = if ($tray) { ($tray | Select-Object -First 1).Path } else { $null }
    if ($tray) { $tray | Stop-Process -Force -ErrorAction SilentlyContinue; Start-Sleep -Seconds 2 }
    $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', "`"$Path`"", '/passive', '/norestart') -Verb RunAs -Wait -PassThru
    if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { Write-Err2 "msiexec exited with $($p.ExitCode)"; return $false }
    if ($p.ExitCode -eq 3010) {
        Write-Warn2 "The installer asks for a restart of Windows: some files were in use and are replaced at the next boot. Until then this node may run the previous version."
    }
    if ($trayPath -and (Test-Path $trayPath)) { Start-Process $trayPath }
    elseif ($wasRunning) { Invoke-Start }
    Write-Info (_T 'update.done'); return $true
}

# One sibling, by its own update contract (2026-09-28). Wyrdsekai asks; it never downloads a release,
# never unpacks, moves or deletes anything in the sibling's folder, and holds none of its locks.
#   update --json       status, changes nothing; ask only when newer and canUpdate, and not updating
#   update now --json   one JSON document on stdout (progress on stderr); exit 0 updated or current,
#                       75 another update is running, 3 cannot update here, 1 failed, 2 usage
# A release from before the contract has no --json: its installed version against the latest release,
# then a plain `update now` (exit 0 updated, 1 anything else).
function Invoke-SiblingUpdate([string]$Name, [string]$Bin, [string]$Repo, [string]$VersionArg) {
    $st = $null
    try {
        $raw = & $Bin update --json 2>$null
        if ($LASTEXITCODE -eq 0) { $st = ($raw | Out-String) | ConvertFrom-Json }
    } catch { $st = $null }
    if ($st -and ($st.PSObject.Properties.Name -contains 'installed')) {
        if ($st.updating -eq $true) { Write-Info (_T 'update.sibling.busy' $Name); return }
        if ($st.newer -ne $true) { Write-Info (_T 'update.sibling.current' $Name $st.installed); return }
        if ($st.canUpdate -ne $true) { Write-Warn2 (_T 'update.sibling.cannot' $Name $st.mode $st.root); return }
        Write-Info (_T 'update.sibling.updating' $Name $st.installed $st.latest)
        # Its progress goes to stderr: under "Stop", Windows PowerShell 5.1 can make that a
        # terminating error once output is redirected, and the exit code would never be read.
        $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { $out = & $Bin update now --json; $rc = $LASTEXITCODE } finally { $ErrorActionPreference = $prevEAP }
        $res = $null; try { $res = ($out | Out-String) | ConvertFrom-Json } catch { }
        $note = if ($res -and $res.note) { $res.note } else { "exit $rc" }
        switch ($rc) {
            0 {
                if ($res -and $res.to -and ($res.to -ne $res.from)) {
                    if ($res.finishesAfterExit -eq $true) { Write-Info (_T 'update.sibling.finishing' $Name $res.from $res.to) }
                    else { Write-Ok (_T 'update.sibling.updated' $Name $res.from $res.to) }
                } else { Write-Info (_T 'update.sibling.current' $Name $st.installed) }
            }
            75 { Write-Info (_T 'update.sibling.busy' $Name) }
            3 { Write-Warn2 (_T 'update.sibling.cannot' $Name $st.mode $note) }
            default { Write-Warn2 (_T 'update.sibling.failed' $Name $st.installed $note) }
        }
        return
    }
    # Before the contract.
    $v = $null; try { $v = ((& $Bin $VersionArg 2>$null | Out-String) -replace '[^\d.]', ' ').Trim().Split(' ')[0] } catch { }
    $l = Get-LatestRelease $Repo -Fresh
    if (-not $v -or -not $l) { Write-Warn2 (_T 'update.sibling.unknown' $Name); return }
    if (-not (Test-VersionNewer $l $v)) { Write-Info (_T 'update.sibling.current' $Name $v); return }
    Write-Info (_T 'update.sibling.updating' $Name $v $l)
    $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & $Bin update now | Out-Host; $rc = $LASTEXITCODE } finally { $ErrorActionPreference = $prevEAP }
    if ($rc -eq 0) { Write-Ok (_T 'update.sibling.updated' $Name $v $l) }
    else { Write-Warn2 (_T 'update.sibling.failed' $Name $v '') }
}

# `wyrd update now` asks the siblings a household runs beside the node — CodeZaiku (the coding
# backend) and ResearchZosho (the librarian) — whether they are behind, and asks each one's own
# updater to update it. A person running it is the person asking; the node's automatic update on
# Windows only stages Wyrdsekai. WYRDSEKAI_UPDATE_SIBLINGS=0 or --no-siblings leaves them alone.
function Update-Siblings {
    if ($env:WYRDSEKAI_UPDATE_SIBLINGS -eq '0') { Write-Info (_T 'update.sibling.skipped'); return }
    if (Test-Path $CodeZaikuBat) { Invoke-SiblingUpdate 'CodeZaiku' $CodeZaikuBat 'Wyrdsekai/codezaiku' '--version' }
    $rz = Get-ResearchZoshoCmd
    if ($rz) { Invoke-SiblingUpdate 'ResearchZosho' $rz 'Wyrdsekai/researchzosho' 'version' }
}

function Show-UpdateUsage {
    foreach ($k in @('status', 'now', 'auto', 'siblings', 'stage', 'file')) { Write-Host (_T "update.usage.$k") }
}

function Invoke-Update {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }
    $repoRoot = Join-Path $AppDir "..\.."
    $sourceMode = (Test-Path (Join-Path $repoRoot ".git")) -and (Get-Command git -ErrorAction SilentlyContinue)
    if ($sub -eq 'now' -and ($Rest | Where-Object { $_ -in @('help', '-h', '--help') })) { Show-UpdateUsage; return }
    switch ($sub) {
        { $_ -in @('help', '-h', '--help') } { Show-UpdateUsage; return }
        "status" { Show-UpdateStatus; return }
        "siblings" { Update-Siblings; return }
        "auto" {
            $on = if ($Rest.Count -ge 2) { $Rest[1] } else { "" }
            if ($on -eq 'on') { New-Item -ItemType Directory -Force -Path $DataDir | Out-Null; Set-ConfKey -Key 'WYRDSEKAI_UPDATE' -Value 'auto'; Write-Ok (_T 'update.auto.on' (Get-UpdateWindow)) }
            elseif ($on -eq 'off') { Set-ConfKey -Key 'WYRDSEKAI_UPDATE' -Value 'check'; Write-Ok (_T 'update.auto.off') }
            else { Write-Err2 (_T 'update.auto.usage'); exit 2 }
            return
        }
        "stage" {
            # --from <url>: a household node that already runs the release (the self-updater passes it).
            $from = ''
            if ($Rest.Count -ge 2) { for ($i = 1; $i -lt $Rest.Count; $i++) { if ($Rest[$i] -eq '--from' -and $i + 1 -lt $Rest.Count) { $from = $Rest[$i + 1] } elseif ($Rest[$i] -like '--from=*') { $from = $Rest[$i].Substring(7) } } }
            $v = Get-LatestRelease $ReleaseRepo -Fresh
            if (-not $v) { Write-Err2 (_T 'update.now.no_latest'); exit 1 }
            if (-not (Test-VersionNewer $v (Get-InstalledRelease))) { Write-Info (_T 'update.now.already' $v); return }
            $f = Get-ReleaseArtifact $v $from; if (-not $f) { exit 1 }
            Write-Ok (_T 'update.now.staged' $f); return
        }
        "now" {
            if ($sourceMode) {
                Write-Info (_T 'update.pulling')
                Push-Location $repoRoot
                try {
                    & git pull --rebase
                    if ($LASTEXITCODE -ne 0) { Write-Warn2 (_T 'update.git_failed'); exit 1 }
                    Write-Info (_T 'update.rebuilding')
                    & .\gradlew.bat :server:installDist
                    if ($LASTEXITCODE -ne 0) { Write-Err2 "Build failed"; exit 1 }
                    Write-Info (_T 'update.done')
                } finally { Pop-Location }
                return
            }
            $want = $null; $yes = $false
            foreach ($a in $Rest[1..($Rest.Count)]) { if ($a -eq '--yes' -or $a -eq '-y' -or $a -eq '-Yes') { $yes = $true } elseif ($a -eq '--no-siblings') { $env:WYRDSEKAI_UPDATE_SIBLINGS = '0' } elseif ("$a" -match '^\d') { $want = "$a" } }
            $installed = Get-InstalledRelease
            if (-not $want) {
                Write-Info (_T 'update.now.resolving')
                $want = Get-LatestRelease $ReleaseRepo -Fresh
                if (-not $want) { Write-Err2 (_T 'update.now.no_latest'); exit 1 }
            }
            if (-not (Test-ReleaseVersion $want)) { Write-Err2 "not a release version: $want"; exit 1 }
            if ((Test-ReleaseVersion $installed) -and $want -eq $installed) { Write-Info (_T 'update.now.already' $want); Update-Siblings; return }
            if (-not $yes) {
                $ans = Read-Host ((_T 'update.now.confirm' $want $installed) + " [y/N]")
                if ($ans -notmatch '^[Yy]') { Write-Info (_T 'update.now.cancelled'); return }
            }
            $f = Get-ReleaseArtifact $want; if (-not $f) { exit 1 }
            if (-not (Install-ReleaseArtifact $f)) { exit 1 }
            # The siblings through the launcher just installed: its sibling step is the current one.
            & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $AppDir 'wyrd.ps1') update siblings
            return
        }
        default {
            if (Test-Path $sub) {
                if ($sub -match '\.msi$') { if (-not (Install-ReleaseArtifact (Resolve-Path $sub).Path)) { exit 1 }; return }
                Write-Err2 (_T 'update.unknown_artifact' $sub); exit 1
            }
            if ($sourceMode) { $script:Rest = @('now'); Invoke-Update; return }
            Write-Err2 "usage: wyrd update [status | now [VERSION] [--yes] [--no-siblings] | siblings | auto on|off | stage | <file.msi>]"; exit 2
        }
    }
}

function Invoke-Version {
    # F14: --mesh fans out version queries to every federated peer.
    if ($Rest.Count -ge 1 -and $Rest[0] -eq '--mesh') {
        try { $d = Invoke-RestMethod -Uri "$(Get-ApiBase)/api/version/mesh" -TimeoutSec 15 }
        catch { Write-Err2 (_T 'version.mesh_failed'); exit 1 }
        $local = Get-JProp $d 'local'
        Write-Host ("Local zone:  {0} build={1} ({2}, schema={3})" -f `
            (Get-JProp $local 'zoneId' '?'), (Get-JProp $local 'buildHash' '?'), `
            (Get-JProp $local 'appVersion' '?'), (Get-JProp $local 'federationSchema' '?'))
        Write-Host ""
        $peers = @(Get-JProp $d 'peers' @())
        if ($peers.Count -eq 0) { Write-Host "  No federation peers known."; return }
        Write-Host ("  {0,-24} {1,-14} {2,-12} {3,-8} status" -f 'partner','version','buildHash','schema')
        Write-Host ("  " + ("-" * 68))
        $localSchema = "$(Get-JProp $local 'federationSchema' '')"
        $localHash = "$(Get-JProp $local 'buildHash' '')"
        $drift = 0
        foreach ($p in $peers) {
            $bv = Get-JProp $p 'buildVersion'
            $schema = "$(Get-JProp $bv 'federationSchema' '?')"
            $hash   = "$(Get-JProp $bv 'buildHash' '?')"
            $appv   = "$(Get-JProp $bv 'appVersion' '?')"
            $status = if ($schema -eq '?' -or $hash -eq '?') { "? unknown (pre-F14 peer)" }
                      elseif ($schema -ne $localSchema) { $drift++; "x schema mismatch (peer=$schema)" }
                      elseif ($hash -ne $localHash) { $drift++; "! build drift" }
                      else { "+ in sync" }
            Write-Host ("  {0,-24} {1,-14} {2,-12} {3,-8} {4}" -f (Get-JProp $p 'zoneId' '?'), $appv, $hash, $schema, $status)
        }
        Write-Host ""
        if ($drift -gt 0) {
            Write-Host "  $drift peer(s) drifting from local build $localHash."
            Write-Host "  ! Rebuild & redeploy out-of-sync nodes from the same git ref before live testing."
        } else {
            Write-Host "  All peers in sync with local build."
        }
        return
    }
    # Local-only version — read wyrdsekai-version.properties baked into
    # common-*.jar at build time (F14: reflect the INSTALLED build, not a
    # script literal), falling back to the staged VERSION file.
    $verText = $null
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
        $jar = Get-ChildItem (Join-Path $AppDir "common-*.jar") -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($jar) {
            $zip = [System.IO.Compression.ZipFile]::OpenRead($jar.FullName)
            try {
                $entry = $zip.GetEntry("wyrdsekai-version.properties")
                if ($entry) {
                    $sr = New-Object System.IO.StreamReader($entry.Open())
                    try { $verText = $sr.ReadToEnd().Trim() } finally { $sr.Dispose() }
                }
            } finally { $zip.Dispose() }
        }
    } catch { $verText = $null }
    if ($verText) {
        Write-Host ("wyrd " + (($verText -split "`r?`n") -join " | "))
    } else {
        $vf = Join-Path $AppDir "VERSION"
        if (Test-Path $vf) { Write-Host ("wyrd v" + (Get-Content $vf -Raw).Trim()) }
        else { Write-Host (_T 'version.fallback') }
    }
    $mode = if (Test-Path (Join-Path $AppDir "..\..\.git")) { "source" } else { "package (msi)" }
    Write-Host (_T 'version.mode' $mode)
    Write-Host (_T 'version.install' $InstallDir)
    Write-Host (_T 'version.data' $DataDir)
    $java = Resolve-WyrdJava
    if ($java) {
        $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $jv = (& $java -version 2>&1 | Select-Object -First 1)
        $ErrorActionPreference = $prevEAP
        Write-Host (_T 'version.java' "$jv")
    } else { Write-Host (_T 'version.java_missing') }
}

# ── wyrd model — model-material lifecycle (parity with bin/wyrd do_model) ─────
function Invoke-Model {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }
    $arg = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
    $idxPath = Get-ModelsIndexPath
    if (-not $idxPath) { Write-Err2 "models-index.json not found (app dir, install dir, or repo root)"; exit 1 }
    $idx = Get-ModelsIndex
    if (-not $idx) { Write-Err2 "models-index.json unreadable: $idxPath"; exit 1 }
    $manifestFile = Join-Path $ModelsDir "models-manifest.jsonl"

    switch ($sub) {
        "status" {
            Write-Host "Model status (index: $idxPath)"
            $manifest = Get-ManifestEntries
            foreach ($m in @($idx.models)) {
                $mid = [string](Get-JProp $m 'id' '?')
                $lf  = [string](Get-JProp $m 'local_file')
                $url = [string](Get-JProp $m 'url')
                $ver = [string](Get-JProp $m 'version' '?')
                if (-not $url) {
                    Write-Host ("  {0,-24} {1,-28} (bundled/informational)" -f $mid, $ver)
                    continue
                }
                $path = Get-ModelLocalPath $m
                if (-not $path -or -not (Test-Path $path)) {
                    Write-Host ("  {0,-24} {1,-28} NOT INSTALLED" -f $mid, $ver)
                    continue
                }
                $rec = $manifest[(Split-Path $lf -Leaf)]
                if ($null -eq $rec) {
                    Write-Host ("  {0,-24} {1,-28} present, UNVERIFIED (run: wyrd model verify)" -f $mid, $ver)
                    continue
                }
                $recVer = [string](Get-JProp $rec 'version' '?')
                $idxSha = [string](Get-JProp $m 'sha256')
                $recSha = [string](Get-JProp $rec 'sha256')
                if (($recVer -eq $ver) -and ((-not $idxSha) -or ($recSha -eq $idxSha))) {
                    Write-Host ("  {0,-24} {1,-28} up to date" -f $mid, $recVer)
                } else {
                    Write-Host ("  {0,-24} local={1} index={2}  UPDATE AVAILABLE (wyrd model update {0})" -f $mid, $recVer, $ver)
                }
            }
        }
        "verify" {
            Write-Host "Verifying local model files against the index (hashing - may take a minute)..."
            foreach ($m in @($idx.models)) {
                $mid = [string](Get-JProp $m 'id' '?')
                $lf  = [string](Get-JProp $m 'local_file')
                $url = [string](Get-JProp $m 'url')
                if (-not $url -or -not $lf) { continue }
                $path = Get-ModelLocalPath $m
                if (-not (Test-Path $path)) { continue }
                $digest = (Get-FileHash $path -Algorithm SHA256).Hash.ToLower()
                $known = [string](Get-JProp $m 'sha256')
                $ver = if ((-not $known) -or ($digest -eq $known.ToLower())) { [string](Get-JProp $m 'version' '') } else { "unknown" }
                $status = if ($known -and $digest -eq $known.ToLower()) { "matches index" }
                          elseif (-not $known) { "recorded (index sha unknown)" }
                          else { "DOES NOT MATCH index sha - version unknown" }
                Write-Host ("  {0,-24} {1}" -f $mid, $status)
                # Append the honest verification record (source_url=verify — parity with bin/wyrd).
                try {
                    $ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                    $rec = '{"v":1,"file":"' + (Split-Path $lf -Leaf) + '","id":"' + $mid + '","version":"' + $ver +
                           '","sha256":"' + $digest + '","source_url":"verify","recorded_at":"' + $ts + '"}'
                    Add-Content -Path $manifestFile -Value $rec
                } catch { }
            }
            Write-Host "Manifest updated: $manifestFile"
        }
        "update" {
            if (-not $arg) { Write-Err2 "usage: wyrd model update <id>   (see: wyrd model status)"; exit 2 }
            $m = Get-IndexModel -Id $arg
            $url = [string](Get-JProp $m 'url')
            if (-not $url) { Write-Err2 "model '$arg' not in index or has no download url"; exit 1 }
            $ver = [string](Get-JProp $m 'version' '?')
            $lf  = [string](Get-JProp $m 'local_file')
            $sha = [string](Get-JProp $m 'sha256')
            $dest = Get-ModelLocalPath $m
            if (-not $dest) { Write-Err2 "model '$arg' has no local file name in the index"; exit 1 }
            New-Item -ItemType Directory -Force -Path (Split-Path $dest -Parent) | Out-Null
            Write-Info "Updating $arg -> $ver"
            $src = Invoke-IndexDownload -Model $m -Part "$dest.part"
            if (-not $src) { Write-Err2 "download failed (all mirrors)"; exit 1 }
            if ($sha) { Write-Info "sha256 verified" }
            if (Test-Path $dest) {
                Move-Item -Force $dest "$dest.prev"
                Write-Info "previous kept at $(Split-Path $dest -Leaf).prev (wyrd model rollback $arg)"
            }
            Move-Item -Force "$dest.part" $dest
            Sync-WorkAdapter -New $dest -Old "$dest.prev"
            Add-ModelManifestRecord -File $dest -Id $arg -Version $ver -SourceUrl $src
            Add-ModelHistory -Id $arg -Action "update" -Detail "-> $ver"
            Write-Info "$arg updated to $ver. Restart inference to load it: wyrd restart"
        }
        "rollback" {
            if (-not $arg) { Write-Err2 "usage: wyrd model rollback <id>"; exit 2 }
            $m = Get-IndexModel -Id $arg
            $lf = [string](Get-JProp $m 'local_file')
            if (-not $lf) { Write-Err2 "model '$arg' not in index"; exit 1 }
            $dest = Get-ModelLocalPath $m
            if (-not (Test-Path "$dest.prev")) { Write-Err2 "no previous version kept for $arg"; exit 1 }
            if (Test-Path $dest) { Move-Item -Force $dest "$dest.rolledback" }
            Move-Item -Force "$dest.prev" $dest
            if (Test-Path "$dest.rolledback") { Move-Item -Force "$dest.rolledback" "$dest.prev" }
            Sync-WorkAdapter -New $dest -Old "$dest.prev"
            # Re-identify the restored file honestly: index version if the hash matches, else unknown.
            $rbsha = (Get-FileHash $dest -Algorithm SHA256).Hash.ToLower()
            $idxSha = [string](Get-JProp $m 'sha256')
            $rbver = if ($idxSha -and $rbsha -eq $idxSha.ToLower()) { [string](Get-JProp $m 'version' 'unknown') } else { "unknown" }
            Add-ModelManifestRecord -File $dest -Id $arg -Version $rbver -SourceUrl "rollback"
            Add-ModelHistory -Id $arg -Action "rollback" -Detail "swapped .prev back"
            Write-Info "$arg rolled back. Restart inference: wyrd restart"
        }
        "check" {
            Write-Host "Inference health:"
            Write-Host ("  :{0} (drive) {1}" -f $DrivePort, $(if (Test-LlamaHealth -Port $DrivePort) { "OK" } else { "DOWN" }))
            Write-Host ("  :{0} (voice) {1}" -f $VoicePort, $(if (Test-LlamaHealth -Port $VoicePort) { "OK" } else { "DOWN" }))
            try {
                $body = '{"messages":[{"role":"user","content":"Reply with exactly: OK"}],"max_tokens":8,"temperature":0}'
                $r = Invoke-RestMethod -Method Post -Uri "http://localhost:$DrivePort/v1/chat/completions" -ContentType 'application/json' -Body $body -TimeoutSec 30
                $reply = ([string]$r.choices[0].message.content).Trim()
                Write-Host "  completion probe: '$reply'"
            } catch { Write-Host "  completion probe: FAILED" }
            if (Test-Path $manifestFile) {
                Write-Host "Recent manifest entries:"
                Get-Content $manifestFile -Tail 3 | ForEach-Object { Write-Host "  $_" }
            }
        }
        "history" {
            $hf = Join-Path $DataDir "model-history.jsonl"
            if (Test-Path $hf) { Get-Content $hf | ForEach-Object { Write-Host "  $_" } }
            else { Write-Host "  (no model changes recorded)" }
        }
        default {
            Write-Host "usage: wyrd model [status|verify|update <id>|rollback <id>|check|history]"
        }
    }
}

# ── wyrd brain — the single-model serving profile (parity with bin/wyrd do_brain) ──
# Opt-in. `enable` and `disable` only flip WYRDSEKAI_SERVING_PROFILE: both model sets, their
# adapters and their settings stay on disk, so a household can move to the single model and
# back. Windows serves the model; the nightly trainer (`setup --trainer`) is not ported.

# Fetch one models-index.json entry to $Dest, verified against the index sha256 when it
# has one (same steps as `wyrd model update`). Returns the source URL, or $null on failure.
function Get-BrainIndexFile {
    param([string]$Id, [string]$Dest)
    $m = Get-IndexModel -Id $Id
    if (-not [string](Get-JProp $m 'url')) { return $null }
    New-Item -ItemType Directory -Force -Path (Split-Path $Dest -Parent) | Out-Null
    $part = "$Dest.part"
    $oldPP = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try { $src = Invoke-IndexDownload -Model $m -Part $part }
    catch { Remove-Item $part -ErrorAction SilentlyContinue; return $null }
    finally { $ProgressPreference = $oldPP }
    if (-not $src) { return $null }
    if ([string](Get-JProp $m 'sha256')) { Write-Ok "sha256 verified against models-index.json" }
    Move-Item -Force $part $Dest
    return $src
}

function Get-BrainPlanText {
    param([string]$Plan)
    switch ($Plan) {
        'gpu-full'   { return (_T 'brain.status.plan_gpu_full') }
        'all'        { return (_T 'brain.status.plan_all') }
        'not-viable' { return (_T 'brain.status.plan_not_viable') }
        default      { return (_T 'brain.status.plan_n' $Plan "$BrainLayers") }
    }
}

# A companion lives here when the trail holds her own words (lines not authored by a tool or the product).
function Get-LivingCompanion {
    $trail = Join-Path $DataDir "data\agent-activity.jsonl"
    if (-not (Test-Path $trail)) { return $null }
    $counts = @{}
    foreach ($line in Get-Content $trail -ErrorAction SilentlyContinue) {
        if ($line -notmatch '"type"\s*:\s*"speak"') { continue }
        if ($line -match '"authored"\s*:\s*"') { continue }
        if ($line -match '"agent"\s*:\s*"([^"]+)"') { $n = $Matches[1]; $counts[$n] = 1 + [int]$counts[$n] }
    }
    if ($counts.Count -eq 0) { return $null }
    return ($counts.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1).Key
}

function Invoke-Brain {
    $sub = if ($Rest.Count -ge 1) { $Rest[0].ToLower() } else { "status" }
    Import-ConfEnv   # LLAMA_BRAIN_MODEL may live in the conf
    $modelPath = Get-BrainModelPath
    $modelName = Split-Path $modelPath -Leaf
    $generic = Join-Path $AdaptersDir "brain\honesty.gguf"
    $night   = Join-Path $AdaptersDir "brainwrite\current.gguf"
    $vram = Get-BrainVramAvailableMb; $ram = Get-BrainRamMb
    $plan = Get-BrainResidencyPlan -VramMb $vram -RamMb $ram

    switch ($sub) {
        { $_ -in @('status','plan') } {
            Write-Host (_T 'brain.status.profile' (Get-ServingProfile))
            Write-Host (_T 'brain.status.hardware' "$vram" "$ram")
            Write-Host (_T 'brain.status.plan' (Get-BrainPlanText $plan))
            if ($sub -eq 'plan') { return }
            if (Test-Path $modelPath) { Write-Host (_T 'brain.status.model_present' $modelName) }
            else { Write-Host (_T 'brain.status.model_missing' $modelName) }
            if (Test-Path $generic) { Write-Host (_T 'brain.status.generic_present') }
            else { Write-Host (_T 'brain.status.generic_missing') }
            if (Test-Path $night) {
                $nightAt = (Get-Item $night).LastWriteTime.ToString('yyyy-MM-dd HH:mm')
                Write-Host (_T 'brain.status.night_present' $nightAt)
            } else { Write-Host (_T 'brain.status.night_missing') }
            # Windows has no container; report the native server on the drive port.
            $srv = if (Get-LlamaPid -File $LlamaPidFile) { "running (/health=$(Test-LlamaHealth -Port $DrivePort))" }
                   elseif (Test-PortListening -Port $DrivePort) { "port in use by a process this CLI did not start" }
                   else { "stopped" }
            Write-Host "Server on :${DrivePort}: $srv"
        }
        "setup" {
            if ($plan -eq 'not-viable') {
                Write-Host (_T 'brain.status.hardware' "$vram" "$ram")
                Write-Err2 (_T 'brain.setup.not_viable'); exit 1
            }
            Write-Host (_T 'brain.status.plan' (Get-BrainPlanText $plan))
            New-Item -ItemType Directory -Force -Path $ModelsDir | Out-Null
            if (-not (Test-Path $modelPath)) {
                $ans = Read-Host (_T 'brain.setup.confirm' $ModelsDir)
                if (([string]$ans).Trim() -notin @('y','yes','s','si','sí')) { Write-Host (_T 'brain.setup.cancelled'); return }
                Write-Info (_T 'brain.setup.downloading' $modelName)
                $src = Get-BrainIndexFile -Id "base-3.6-35b-a3b" -Dest $modelPath
                if (-not $src) { Write-Err2 (_T 'brain.setup.download_failed' $modelName); exit 1 }
                $bm = Get-IndexModel -Id "base-3.6-35b-a3b"
                Add-ModelManifestRecord -File $modelPath -Id "base-3.6-35b-a3b" -Version ([string](Get-JProp $bm 'version' '?')) -SourceUrl $src
            }
            # The adapters, each fetched by its index id when the index knows it: the honesty adapter
            # (the floor on a node without the species floor; the working-turn adapter beside it), the
            # species floor and the styled adapter (the register dial). A node that has a file keeps it.
            $species = Join-Path $AdaptersDir "brain\species.gguf"
            $styled  = Join-Path $AdaptersDir "brain\styled.gguf"
            $work    = Join-Path $AdaptersDir "brain\work.gguf"
            foreach ($pair in @(@("honesty-lora-35b-a3b", $generic), @("species-floor-35b-a3b", $species), @("styled-35b-a3b", $styled))) {
                $aid = $pair[0]; $adst = $pair[1]
                if (Test-Path $adst) { continue }
                $am = Get-IndexModel -Id $aid
                if ([string](Get-JProp $am 'url')) {
                    Write-Info (_T 'brain.setup.downloading' ("brain\" + (Split-Path $adst -Leaf)))
                    $asrc = Get-BrainIndexFile -Id $aid -Dest $adst
                    if ($asrc) { Add-ModelManifestRecord -File $adst -Id $aid -Version ([string](Get-JProp $am 'version' '?')) -SourceUrl $asrc }
                    else { Write-Warn2 (_T 'brain.setup.download_failed' ("brain\" + (Split-Path $adst -Leaf))) }
                } else {
                    Write-Warn2 (_T 'brain.setup.adapter_unpublished' $adst)
                }
            }
            # With the species floor in slot 0 the honesty adapter serves the working turns as brain\work.gguf.
            if ((Test-Path $species) -and (Test-Path $generic) -and -not (Test-Path $work)) {
                Copy-Item -Force $generic $work
                Write-Info (_T 'brain.setup.linked_work')
            }
            Write-Info "The nightly trainer is not supported on Windows in this release: this node serves the model only."
            Write-Host (_T 'brain.setup.done')
        }
        "enable" {
            if (-not (Test-Path $modelPath)) { Write-Err2 (_T 'brain.enable.needs_setup'); exit 1 }
            if ($plan -eq 'not-viable') { Write-Err2 (_T 'brain.setup.not_viable'); exit 1 }
            # A living companion is moved through the gate, not switched under. The gate's tools
            # (the trainer scripts) are not in the Windows package in this release, so Windows says so
            # and `--force` remains, with its words.
            $who = Get-LivingCompanion
            if ($who -and ($Rest -notcontains '--force')) { Write-Err2 (_T 'brain.move.redirect' $who); Write-Err2 (_T 'brain.move.windows'); exit 1 }
            New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
            Set-ConfKey -Key "WYRDSEKAI_SERVING_PROFILE" -Value "single-sparse"
            Write-Ok (_T 'brain.enable.done')
        }
        "move" { Write-Err2 (_T 'brain.move.windows'); exit 1 }
        "identity" { Write-Err2 (_T 'brain.move.windows'); exit 1 }
        "disable" {
            New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
            Set-ConfKey -Key "WYRDSEKAI_SERVING_PROFILE" -Value "two-model"
            Write-Ok (_T 'brain.disable.done')
        }
        default { Write-Err2 (_T 'brain.usage'); exit 2 }
    }
}

# ── Naming admin (whoami/contacts/zones/block/unblock/blocks/safety) ──────────
# Shells into NamingAdminMain on the server classpath — DID derivation needs
# base58 + multicodec encoding we don't duplicate in PowerShell. Output flows
# straight through; exit code preserved. (Parity with bin/wyrd do_naming_admin.)
function Invoke-NamingAdmin {
    param([string]$Sub)
    $javaArgs = @($Sub) + @($Rest)
    $rc = Invoke-WyrdJavaClassStream -Class "org.wyrdsekai.server.NamingAdminMain" -JavaArgs $javaArgs
    if ($rc -ne 0) { exit $rc }
}

function Invoke-State {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "help" }
    if ($sub -eq "dump") {
        $dumpArgs = if ($Rest.Count -gt 1) { @($Rest[1..($Rest.Count-1)]) } else { @() }
        $rc = Invoke-WyrdJavaClassStream -Class "org.wyrdsekai.core.state.StateDumpMain" -JavaArgs $dumpArgs
        if ($rc -ne 0) { exit $rc }
    } else {
        Write-Host (_T 'state.help.title')
        Write-Host ""
        Write-Host (_T 'state.help.subcommands_header')
        Write-Host (_T 'state.help.cmd_dump')
        Write-Host (_T 'state.help.cmd_dump_default')
        Write-Host (_T 'state.help.cmd_dump_summary')
        Write-Host (_T 'state.help.cmd_dump_out')
        Write-Host ""
        Write-Host (_T 'state.help.walks_1')
        Write-Host (_T 'state.help.walks_2')
        Write-Host (_T 'state.help.walks_3')
    }
}

# `wyrd soul list | rename <old-name> <new-name> | archive <name> [reason]` - the souls
# this node keeps. Renaming changes the name on the manifest; the server resolves a
# configured name to the soul that answers to it, so a renamed companion is spawned,
# not reborn. Parity with bin/wyrd do_soul.
# `wyrd soul language <companion> [heal]` — what the language healer sees in her soul, and the
# steward's word to mend the notes now. Parity with bin/wyrd _soul_language. Returns the exit code.
function Invoke-SoulLanguage($who, $verb) {
    if (-not $who) { Write-Err2 (_T 'soul.language.usage'); return 64 }
    if ($verb -and $verb -ne 'heal') { Write-Err2 (_T 'soul.language.usage'); return 64 }
    $token = Get-ApiToken
    if (-not $token) { Write-Err2 (_T 'soul.language.login'); return 1 }
    $api = Get-ApiBase
    $path = [uri]::EscapeDataString($who).Replace('%3A', ':')
    $r = if ($verb -eq 'heal') { Read-WyrdApi 'Post' "$api/api/soul/$path/language/heal" $token }
         else { Read-WyrdApi 'Get' "$api/api/soul/$path/language" $token }
    $code = [int]$r.Code
    if ($code -eq 0) { Write-Err2 (_T 'api.no_answer' $api); return 1 }
    switch ($code) {
        200 { }
        202 { Write-Host (_T 'soul.language.healing'); Write-Host (_T 'soul.language.follow' $who) }
        409 { Write-Err2 (_T 'soul.language.not_running' $who); return 1 }
        { $_ -in 401, 403 } { Write-Err2 (_T 'soul.language.only_steward'); return 1 }
        404 { Write-Err2 (_T 'soul.language.not_found' $who); return 1 }
        default { Write-Err2 (_T 'api.answered' $code $r.Content); return 1 }
    }
    try { $d = $r.Content | ConvertFrom-Json } catch { Write-Host $r.Content; return 0 }
    $note = if (Get-JProp $d 'verifiable' $false) { '' } else { (_T 'soul.language.unverifiable') }
    Write-Host (_T 'soul.language.household' (Get-JProp $d 'household' '?') $note)
    Write-Host (_T 'soul.language.counts' (Get-JProp $d 'fragments' 0) (Get-JProp $d 'memoryNodes' 0))
    foreach ($it in @(Get-JProp $d 'items' @())) {
        $strikes = [int](Get-JProp $it 'strikes' 0)
        $tag = if (Get-JProp $it 'mercied' $false) { (_T 'soul.language.mercied') } elseif ($strikes -gt 0) { (_T 'soul.language.strikes' $strikes) } else { (_T 'soul.language.untried') }
        Write-Host (_T 'soul.language.item' (Get-JProp $it 'kind' '') (Get-JProp $it 'id' '') (Get-JProp $it 'detected' '') $tag)
        Write-Host ("      " + (Get-JProp $it 'text' ''))
    }
    return 0
}

function Invoke-Soul {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "list" }
    if ($sub -eq 'language') {
        $rc = Invoke-SoulLanguage $(if ($Rest.Count -ge 2) { $Rest[1] } else { $null }) $(if ($Rest.Count -ge 3) { $Rest[2] } else { $null })
        exit $rc
    }
    if ($sub -notin @('list', 'rename', 'archive')) {
        Write-Host "Usage: wyrd soul list | rename <old-name> <new-name> | archive <name> [reason] | language <name> [heal]"
        exit 64
    }
    if ($sub -ne 'list' -and (Get-ServerPid)) {
        Write-Err2 "Stop the server first (wyrd stop): a running companion holds her name."
        exit 1
    }
    $soulArgs = if ($Rest.Count -ge 1) { @($Rest) } else { @('list') }
    $rc = Invoke-WyrdJavaClassStream -Class "org.wyrdsekai.server.SoulCliMain" -JavaArgs $soulArgs
    if ($rc -ne 0) { exit $rc }
}

# `wyrd visitors [list] | dismiss <username> | vouch <username> | unvouch <username>` -
# who is in through the MCP door, and the steward's say over it. A vouched account
# enters at the Nexus; anyone else lands at the Docks. Dismissing walks a visitor out
# mid-visit and its token stops working. Parity with bin/wyrd do_visitors.
function Invoke-Visitors {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "list" }
    $who = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
    $base = Get-ApiBase
    switch ($sub) {
        "list" {
            try { $d = Invoke-RestMethod -Uri "$base/api/mcp/sessions" -TimeoutSec 5 }
            catch { Write-Err2 "The server did not answer at $base - is it running?"; exit 1 }
            $sessions = @($d.sessions)
            if ($sessions.Count -eq 0) { Write-Host "Nobody is in through the MCP door."; return }
            Write-Host ("{0,-18} {1,-28} {2,-8} {3,-18} {4}" -f 'USER', 'AS', 'KIND', 'DOOR', 'ROOM')
            foreach ($x in $sessions) {
                Write-Host ("{0,-18} {1,-28} {2,-8} {3,-18} {4}" -f $x.username, $x.displayName, $x.kind, $x.door, $x.room)
            }
        }
        { $_ -in @('dismiss', 'vouch', 'unvouch') } {
            if (-not $who) { Write-Err2 "Usage: wyrd visitors $sub <username>"; exit 2 }
            $body = @{ username = $who } | ConvertTo-Json -Compress
            try {
                $resp = Invoke-RestMethod -Method Post -Uri "$base/api/mcp/$sub" -ContentType 'application/json' -Body $body -TimeoutSec 10
            } catch { Write-Err2 "The server refused or did not answer (is it running? does the account exist?)"; exit 1 }
            $msg = if ($resp.message) { $resp.message } elseif ($resp.error) { $resp.error } else { ($resp | ConvertTo-Json -Compress) }
            Write-Host $msg
        }
        default { Write-Host "Usage: wyrd visitors [list] | dismiss <username> | vouch <username> | unvouch <username>"; exit 64 }
    }
}

# `wyrd rooms [list] | demolish <room> | prune [--duplicates] [--yes]` - the steward's view of
# the rooms and the way to take a made room down. Parity with bin/wyrd do_rooms.
# `wyrd mail` - the steward's view of household mail: who wrote to whom and when. Never a
# subject and never a body. Parity with bin/wyrd do_mail.
function Invoke-Mail {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "log" }
    if ($sub -notin @('log', 'list')) { Write-Host "Usage: wyrd mail [log] [limit]"; exit 64 }
    $limit = if ($Rest.Count -ge 2) { $Rest[1] } else { 50 }
    $token = Get-SessionToken
    if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
    try {
        $d = Invoke-RestMethod -Uri "$(Get-ApiBase)/api/mail/headers?limit=$limit" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 15
    } catch {
        $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
        if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
        if ($code -eq 403) { Write-Err2 "Only the steward sees the household's mail log."; exit 1 }
        Write-Err2 "The server did not answer at $(Get-ApiBase) - is it running?"; exit 1
    }
    $rows = @($d.headers)
    if ($rows.Count -eq 0) { Write-Host "No mail yet."; return }
    Write-Host ("{0,-17} {1,-24} {2,-24} {3,6} {4}" -f 'WHEN', 'FROM', 'TO', 'BYTES', 'READ')
    foreach ($r in $rows) {
        $when = [DateTimeOffset]::FromUnixTimeMilliseconds([int64]$r.ts).LocalDateTime.ToString('yyyy-MM-dd HH:mm')
        $state = if ($r.read) { 'read' } elseif ($r.archived) { 'archived' } else { 'unread' }
        Write-Host ("{0,-17} {1,-24} {2,-24} {3,6} {4}" -f $when, "$($r.from)", "$($r.to)", [int]$r.bytes, $state)
    }
    Write-Host "$($rows.Count) message(s). Subjects and bodies belong to the two people in them."
}

function Invoke-Body {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "show" }
    $token = Get-SessionToken
    if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
    if ($sub -eq 'gone') {
        if ($Rest.Count -lt 2) { Write-Err2 "Which part? wyrd body gone <part-id>"; exit 64 }
        try {
            $r = Invoke-RestMethod -Method Post -Uri "$(Get-ApiBase)/api/body/gone" -Headers @{ Authorization = "Bearer $token" } -ContentType 'application/json' -Body (@{ part = $Rest[1] } | ConvertTo-Json) -TimeoutSec 15
            Write-Host "Declared gone: $($r.id)"
        } catch { Write-Err2 "The server did not accept that: $($_.Exception.Message)"; exit 1 }
        return
    }
    if ($sub -eq 'vouch') {
        # A part held at the door (attached by someone the household did not put there) is not
        # used until a person says it belongs. This is that word.
        if ($Rest.Count -lt 2) { Write-Err2 "Which part? wyrd body vouch <part-id>   (held parts are in: wyrd body immune)"; exit 64 }
        try {
            $r = Invoke-RestMethod -Method Post -Uri "$(Get-ApiBase)/api/body/vouch" -Headers @{ Authorization = "Bearer $token" } -ContentType 'application/json' -Body (@{ part = $Rest[1] } | ConvertTo-Json) -TimeoutSec 15
            Write-Host "Vouched for $($r.name) ($($r.id)): now $($r.state)"
        } catch {
            $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
            if ($code -eq 403) { Write-Err2 "Only the steward vouches for a part."; exit 1 }
            Write-Err2 "The server did not accept that: $($_.Exception.Message)"; exit 1
        }
        return
    }
    if ($sub -eq 'forget') {
        if ($Rest.Count -lt 2) { Write-Err2 "Which entry? wyrd body forget <id>   (ids are in: wyrd body immune)"; exit 64 }
        try {
            $r = Invoke-RestMethod -Method Post -Uri "$(Get-ApiBase)/api/body/forget" -Headers @{ Authorization = "Bearer $token" } -ContentType 'application/json' -Body (@{ id = $Rest[1] } | ConvertTo-Json) -TimeoutSec 15
            if ($r.forgotten) { Write-Host "forgotten" } else { Write-Host "no such entry" }
        } catch { Write-Err2 "The server did not accept that: $($_.Exception.Message)"; exit 1 }
        return
    }
    if ($sub -eq 'immune') {
        # What the body remembers acting against, and what waits at the door.
        try {
            $d = Invoke-RestMethod -Uri "$(Get-ApiBase)/api/body/immune" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 15
        } catch {
            $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
            if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
            if ($code -eq 403) { Write-Err2 "Only the steward reads the immune memory."; exit 1 }
            Write-Err2 "The server did not answer at $(Get-ApiBase) - is it running?"; exit 1
        }
        $held = @($d.held)
        if ($held.Count -gt 0) { Write-Host "Held at the door (wyrd body vouch <id> to let one in):" } else { Write-Host "Nothing is held at the door." }
        foreach ($p in $held) { Write-Host ("  {0,-30} {1,-10} from {2}  ({3})" -f "$($p.id)", "$($p.kind)", "$($p.attachedBy)", "$($p.detail)") }
        $rem = @($d.remembered)
        Write-Host ""
        if ($rem.Count -gt 0) { Write-Host "Remembered (wyrd body forget <id> to forget one):" } else { Write-Host "Nothing remembered." }
        foreach ($e in $rem) {
            $subj = "$($e.subject)"; if ($subj.Length -gt 40) { $subj = $subj.Substring(0, 40) }
            $last = "$($e.lastSeen)"; if ($last.Length -gt 16) { $last = $last.Substring(0, 16) }
            Write-Host ("  {0,-12} {1,-40} x{2,-4} last {3}  {4}" -f "$($e.kind)", $subj, "$($e.count)", $last, "$($e.reason)")
            Write-Host "      id $($e.id)"
        }
        return
    }
    if ($sub -notin @('show', 'map', 'list')) { Write-Host "Usage: wyrd body [show] | gone <part-id> | vouch <part-id> | immune | forget <id>"; exit 64 }
    try {
        $d = Invoke-RestMethod -Uri "$(Get-ApiBase)/api/body" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 15
    } catch {
        $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
        if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
        if ($code -eq 403) { Write-Err2 "Only the steward reads the body map."; exit 1 }
        Write-Err2 "The server did not answer at $(Get-ApiBase) - is it running?"; exit 1
    }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    function Ago($ms) {
        if (-not $ms) { return 'never' }
        $s = [int](($now - [int64]$ms) / 1000)
        if ($s -lt 60) { return "$($s)s ago" }
        if ($s -lt 3600) { return "$([int]($s / 60))m ago" }
        if ($s -lt 172800) { return "$([int]($s / 3600))h ago" }
        return "$([int]($s / 86400))d ago"
    }
    if ($d.host) { Write-Host "host: $($d.host)"; Write-Host "" }
    $parts = @($d.parts)
    if ($parts.Count -eq 0) { Write-Host "No parts attached yet." }
    else {
        Write-Host ("{0,-8} {1,-28} {2,-16} {3,-7} {4,-12} {5,-14} {6}" -f 'KIND', 'PART', 'STATE', 'WEIGHT', 'HEARD', 'LAST WORKED', 'DETAIL')
        foreach ($p in $parts) {
            $state = if ($p.quietFor) { "$($p.state) $($p.quietFor)" } else { "$($p.state)" }
            Write-Host ("{0,-8} {1,-28} {2,-16} {3,-7} {4,-12} {5,-14} {6}" -f $p.kind, "$($p.name)", $state, $p.weight, (Ago $p.lastHeartbeat), (Ago $p.lastUsed), "$($p.detail)")
        }
    }
    $marks = @($d.marks)
    if ($marks.Count -gt 0) {
        Write-Host ""; Write-Host "Marks (what the body did, told to her afterwards):"
        foreach ($m in ($marks | Select-Object -First 12)) {
            $when = [DateTimeOffset]::FromUnixTimeMilliseconds([int64]$m.at).LocalDateTime.ToString('yyyy-MM-dd HH:mm')
            $flag = if ($m.read) { '' } else { '  (unread)' }
            Write-Host "  $when  $($m.text)$flag"
        }
    }
}

function Invoke-Vault {
    # The vault through the running server: status, a copy now, a drill, a prune. Restore and
    # stage rebuild files with the server down; on Windows run them through the Java tool:
    #   java -cp "<install>\lib\*" org.wyrdsekai.cli.VaultMain restore --vault <dir> --to <dir> --key <data>\vault.key latest
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }
    $token = Get-SessionToken
    if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
    $hdr = @{ Authorization = "Bearer $token" }
    $base = Get-ApiBase
    try {
        switch ($sub) {
            "status" {
                $d = Invoke-RestMethod -Uri "$base/api/vault" -Headers $hdr -TimeoutSec 15
                Write-Host "Vault: $($d.dir)"
                Write-Host ("Copies: {0} ({1} kept), store {2:N2} GB" -f $d.copies, $d.kept, ([double]$d.chunkStoreBytes / 1e9))
                Write-Host ("Latest: {0}" -f $(if ($d.latest) { $d.latest } else { "none" }))
                if ($d.lastDrill) { Write-Host ("Last drill: {0} {1} - {2}" -f $d.lastDrill, $(if ($d.lastDrillOk) { "passed" } else { "FAILED" }), $d.lastDrillDetail) } else { Write-Host "Last drill: never" }
                if ($d.lastError) { Write-Host "Last error: $($d.lastError)" }
                if ($d.keyId) { Write-Host ("Sealed with key {0} ({1}); keep a copy of that file off this disk" -f $d.keyId, $d.keyFile) }
                if ($d.keyMismatch) { Write-Host "KEY MISMATCH: $($d.keyMismatch)" }
                if ($d.unclassified -and @($d.unclassified).Count -gt 0) { Write-Host ("Unclassified in the data dir (not vaulted): " + (@($d.unclassified) -join ", ")) }
            }
            "key" {
                $d = Invoke-RestMethod -Uri "$base/api/vault" -Headers $hdr -TimeoutSec 15
                Write-Host "key file: $($d.keyFile)"
                Write-Host "key id:   $($d.keyId)"
                Write-Host "Every chunk and manifest in $($d.dir) is sealed with this key. Keep a copy of the key file somewhere that is not this disk."
            }
            "snapshot" {
                $reason = if ($Rest.Count -ge 2) { $Rest[1] } else { "the steward asked" }
                $d = Invoke-RestMethod -Method Post -Uri "$base/api/vault/snapshot" -Headers $hdr -ContentType 'application/json' -Body (@{ reason = $reason } | ConvertTo-Json) -TimeoutSec 600
                Write-Host ("Copy {0}: {1} files, {2:N1} MB" -f $d.id, $d.files, ([double]$d.bytes / 1e6))
            }
            "drill" {
                $d = Invoke-RestMethod -Method Post -Uri "$base/api/vault/drill" -Headers $hdr -TimeoutSec 600
                Write-Host ($(if ($d.ok) { "Drill passed: " } else { "Drill FAILED: " }) + $d.detail)
            }
            "prune" {
                $d = Invoke-RestMethod -Method Post -Uri "$base/api/vault/prune" -Headers $hdr -TimeoutSec 120
                Write-Host ("Pruned {0}; {1} copies remain" -f $d.removed, $d.copies)
            }
            default { Write-Host "Usage: wyrd vault [status] | snapshot [reason] | drill | prune | key   (restore/stage: see the comment in wyrd.ps1)"; exit 64 }
        }
    } catch {
        $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
        if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
        if ($code -eq 403) { Write-Err2 "Only the steward opens the vault."; exit 1 }
        if ($code -eq 404) { Write-Err2 "No vault on this node (WYRDSEKAI_VAULT_MINUTES=0)."; exit 1 }
        Write-Err2 "The server did not answer at $base - is it running?"; exit 1
    }
}

# wyrd rooms find / wyrd items find: search the archive (closed-up rooms, put-away items) by what a
# thing was. No words lists the whole tier; --cold looks in cold storage instead.
function Show-ArchiveFind([string]$Kind, [string]$Base, [string[]]$Words) {
    $cold = $false; $q = @()
    foreach ($w in @($Words)) { if ($w -eq '--cold') { $cold = $true } elseif ($w) { $q += $w } }
    $token = Get-SessionToken
    if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
    $uri = "$Base/api/rooms/archive?q=" + [uri]::EscapeDataString(($q -join ' ')) + "&cold=" + $cold.ToString().ToLower()
    try { $d = Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 20 }
    catch {
        $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
        if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
        if ($code -eq 403) { Write-Err2 "Only the steward searches the archive from here. In the house, anyone can type: archive"; exit 1 }
        Write-Err2 "The server did not answer at $Base - is it running? ($($_.Exception.Message))"; exit 1
    }
    $other = if ($Kind -eq 'rooms') { 'items' } else { 'rooms' }
    $rows = @($d.$Kind)
    $where = if ($d.cold) { 'cold storage' } else { 'the archive' }
    if ($rows.Count -eq 0) {
        if ($d.query) { Write-Host "No $($Kind.TrimEnd('s')) in $where fit `"$($d.query)`"." } else { Write-Host "No $Kind in $where." }
    } else {
        Write-Host ("{0,-34} {1,-12} {2,6}  {3}" -f $(if ($Kind -eq 'rooms') { 'ROOM' } else { 'ITEM' }), 'MADE BY', 'AWAY', 'WHAT IT WAS')
        foreach ($r in $rows) {
            $name = "$($r.name)"; if (-not $name) { $name = "$($r.id)" }
            if ($name.Length -gt 34) { $name = $name.Substring(0, 31) + '...' }
            $by = "$($r.madeBy)"; if ($by.Length -gt 12) { $by = $by.Substring(0, 12) }
            $what = (("$($r.what)") -split '\s+' -join ' ').Trim(); if ($what.Length -gt 100) { $what = $what.Substring(0, 99) + '...' }
            Write-Host ("{0,-34} {1,-12} {2,5}d  {3}" -f $name, $by, [int]$r.days, $what)
        }
        if ($Kind -eq 'rooms') { Write-Host "Bring one back with: wyrd rooms open <name>" } else { Write-Host "Bring one back with: wyrd items out <name>" }
    }
    $others = @($d.$other)
    if ($others.Count -gt 0) { Write-Host "$($others.Count) $($other.TrimEnd('s'))(s) $(if ($d.query) { 'fit too' } else { "in $where too" }): wyrd $other find $($q -join ' ')$(if ($d.cold) { ' --cold' })" }
    $n = if ($Kind -eq 'rooms') { [int]$d.coldRooms } else { [int]$d.coldItems }
    if (-not $d.cold -and $n -gt 0) { Write-Host "$n more in cold storage (where a thing goes after $($d.coldDays) days in the archive): add --cold" }
}

function Invoke-Rooms {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "list" }
    $base = Get-ApiBase
    switch ($sub) {
        "list" {
            try { $rows = Invoke-RestMethod -Uri "$base/api/rooms" -TimeoutSec 10 }
            catch { Write-Err2 "The server did not answer at $base - is it running?"; exit 1 }
            Write-Host ("{0,-44} {1,-32} {2,-10} {3,5}  {4,-6} {5}" -f 'ROOM', 'NAME', 'MADE BY', 'DOORS', 'FLAG', 'WHO')
            foreach ($r in @($rows)) {
                $flag = if ($r.markupId) { 'markup' } elseif ($r.protectedRoom) { 'kept' } else { '' }
                $rid = "$($r.roomId)"; if ($rid.Length -gt 44) { $rid = $rid.Substring(0, 41) + '...' }
                $name = "$($r.name)"; if ($name.Length -gt 32) { $name = $name.Substring(0, 29) + '...' }
                Write-Host ("{0,-44} {1,-32} {2,-10} {3,5}  {4,-6} {5}" -f $rid, $name, "$($r.madeBy)", [int]$r.doorways, $flag, (@($r.occupants) -join ', '))
            }
            Write-Host "$(@($rows).Count) room(s)"
        }
        "demolish" {
            $room = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            if (-not $room) { Write-Err2 "Usage: wyrd rooms demolish <room-id-or-name>"; exit 2 }
            $token = Get-SessionToken
            if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
            try {
                $d = Invoke-RestMethod -Method Delete -Uri "$base/api/rooms/$room" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 40
                Write-Host $d.message
            } catch {
                $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
                if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
                $body = $null; try { $body = $_.ErrorDetails.Message | ConvertFrom-Json } catch { }
                Write-Err2 $(if ($body -and $body.message) { $body.message } elseif ($body -and $body.error) { $body.error } else { $_.Exception.Message })
                exit 1
            }
        }
        "repair" {
            # A room script a companion wrote that fails: mended on a copy through the coding
            # helper, replaced only when whole (the same bench as `wyrd items repair`).
            $room = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            if (-not $room) { Write-Err2 "Usage: wyrd rooms repair <room-id>"; exit 2 }
            $token = Get-SessionToken
            if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
            Write-Host "Repairing the script in $room (a copy goes through the coding backend; this can take a few minutes)..."
            try {
                $d = Invoke-RestMethod -Method Post -Uri "$base/api/rooms/script/repair" -Headers @{ Authorization = "Bearer $token" } -ContentType 'application/json' -Body (@{ room = $room } | ConvertTo-Json -Compress) -TimeoutSec 1800
                Write-Host ("    {0}: {1}" -f $(if ($d.fixed) { 'FIXED' } else { 'not fixed' }), $d.note)
                foreach ($p in @($d.after)) { Write-Host "    still: $p" }
                if (-not $d.fixed) { exit 1 }
            } catch {
                $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
                if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
                $body = $null; try { $body = $_.ErrorDetails.Message | ConvertFrom-Json } catch { }
                Write-Err2 $(if ($body -and $body.error) { $body.error } else { $_.Exception.Message })
                exit 1
            }
        }
        "prune" {
            $dup = ($Rest -contains '--duplicates').ToString().ToLower()
            $yes = ($Rest -contains '--yes') -or ($Rest -contains '-y')
            $token = Get-SessionToken
            if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
            try { $plan = Invoke-RestMethod -Method Post -Uri "$base/api/rooms/prune?dry=true&duplicates=$dup" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 20 }
            catch {
                $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
                if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
                if ($code -eq 403) { Write-Err2 "Only the steward prunes rooms."; exit 1 }
                Write-Err2 "The server did not answer at $base - is it running? ($($_.Exception.Message))"; exit 1
            }
            $rooms = @($plan.rooms)
            if ($rooms.Count -eq 0) { Write-Host "Nothing to prune."; return }
            Write-Host "Would demolish $($rooms.Count) room(s):"
            foreach ($r in $rooms) { Write-Host ("  {0} - {1}" -f $r.roomId, $r.name) }
            if (-not $yes) { Write-Host "Run again with --yes to demolish them (add --duplicates to include later copies of a name)."; return }
            $res = Invoke-RestMethod -Method Post -Uri "$base/api/rooms/prune?dry=false&duplicates=$dup" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 300
            foreach ($r in @($res.results)) { Write-Host (($(if ($r.ok) { 'ok   ' } else { 'kept ' })) + "$($r.name) - $($r.message)") }
        }
        "made" {
            # The rooms companions made: who each was made for, how long since anyone was in it,
            # whether the house holds it, and which are closed up.
            $token = Get-SessionToken
            if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
            try { $d = Invoke-RestMethod -Uri "$base/api/rooms/made" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 20 }
            catch {
                $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
                if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
                if ($code -eq 403) { Write-Err2 "Only the steward sees this list."; exit 1 }
                Write-Err2 "The server did not answer at $base - is it running? ($($_.Exception.Message))"; exit 1
            }
            $rows = @($d.rooms)
            Write-Host ("{0,-34} {1,-8} {2,-12} {3,7}  {4,-9} {5}" -f 'NAME', 'MADE BY', 'FOR', 'QUIET', 'STATE', 'HELD BECAUSE')
            foreach ($r in ($rows | Sort-Object @{ Expression = { [bool]$_.closed } }, @{ Expression = { [int]$_.quietDays }; Descending = $true })) {
                $name = "$($r.name)"; if (-not $name) { $name = "$($r.roomId)" }
                if ($name.Length -gt 34) { $name = $name.Substring(0, 31) + '...' }
                $by = "$($r.madeBy)"; if ($by.Length -gt 8) { $by = $by.Substring(0, 8) }
                $state = if ($r.cold) { "cold $([int]$r.closedDays)d" } elseif ($r.closed) { "closed $([int]$r.closedDays)d" } else { 'open' }
                Write-Host ("{0,-34} {1,-8} {2,-12} {3,5}d   {4,-9} {5}" -f $name, $by, "$($r.madeFor)", [int]$r.quietDays, $state, "$($r.held)")
            }
            $closed = @($rows | Where-Object { $_.closed }).Count
            $own = @($rows | Where-Object { -not $_.held -and -not $_.closed }).Count
            $max = if ($d.openMax) { $d.openMax } else { 'none' }
            Write-Host "$($rows.Count) made room(s); $closed closed up; $own open and counted against a companion (limit $max each)"
            Write-Host "A room nobody enters is closed up after $($d.emptyDays) days ($($d.heldDays) when it holds something). Closed-up rooms are kept; go to one by name, or: wyrd rooms open <room>. Search them by what they were: wyrd rooms find <words>"
        }
        "find" {
            Show-ArchiveFind 'rooms' $base @($Rest | Select-Object -Skip 1)
        }
        "tidy" {
            # Close up, now, what the nightly pass would. Lists first; --yes closes. Nothing is deleted.
            $yes = ($Rest -contains '--yes') -or ($Rest -contains '-y')
            $token = Get-SessionToken
            if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
            try { $plan = Invoke-RestMethod -Method Post -Uri "$base/api/rooms/tidy?dry=true" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 180 }
            catch {
                $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
                if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
                if ($code -eq 403) { Write-Err2 "Only the steward tidies rooms."; exit 1 }
                Write-Err2 "The server did not answer at $base - is it running? ($($_.Exception.Message))"; exit 1
            }
            $rooms = @($plan.rooms)
            if ($rooms.Count -eq 0) { Write-Host "Nothing to close up: no room of a companion has been quiet past the setting."; return }
            Write-Host "Would close up $($rooms.Count) room(s) (kept as they are; each opens again when someone goes to it):"
            foreach ($r in ($rooms | Sort-Object maker, @{ Expression = { [int]$_.quietDays }; Descending = $true })) {
                $name = "$($r.name)"; if ($name.Length -gt 40) { $name = $name.Substring(0, 40) }
                Write-Host ("  {0,-8} {1,-40} quiet {2} d" -f "$($r.maker)", $name, [int]$r.quietDays)
            }
            if (-not $yes) { Write-Host "Run again with --yes to close them up. Each companion is told which of hers were closed."; return }
            $res = Invoke-RestMethod -Method Post -Uri "$base/api/rooms/tidy?dry=false" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 600
            Write-Host "Closed up $(@($res.rooms).Count) room(s)."
        }
        { $_ -in "close", "open", "keep" } {
            $room = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            if (-not $room) { Write-Err2 "Usage: wyrd rooms $sub <room-id-or-name>"; exit 2 }
            $token = Get-SessionToken
            if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
            $enc = [uri]::EscapeDataString($room)
            try {
                $d = Invoke-RestMethod -Method Post -Uri "$base/api/rooms/$enc/$sub" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 40
                Write-Host $d.message
            } catch {
                $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
                if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
                $body = $null; try { $body = $_.ErrorDetails.Message | ConvertFrom-Json } catch { }
                Write-Err2 $(if ($body -and $body.message) { $body.message } elseif ($body -and $body.error) { $body.error } else { $_.Exception.Message })
                exit 1
            }
        }
        default { Write-Host "Usage: wyrd rooms [list] | made | find [words] [--cold] | tidy [--yes] | keep <room> | close <room> | open <room> | demolish <room> | prune [--duplicates] [--yes]"; exit 64 }
    }
}

function Invoke-InviteCmd {
    $rc = Invoke-WyrdJavaClassStream -Class "org.wyrdsekai.server.InviteAdminMain" -JavaArgs @($Rest)
    if ($rc -ne 0) { exit $rc }
}

function Invoke-KeyCmd {
    $rc = Invoke-WyrdJavaClassStream -Class "org.wyrdsekai.server.KeyAdminMain" -JavaArgs @($Rest)
    if ($rc -ne 0) { exit $rc }
}

function Write-JournalEntries {
    param($Entries)
    if ($null -eq $Entries) { return }
    foreach ($e in @($Entries)) {
        if ($null -eq $e) { continue }
        $meta = Get-JProp $e 'metadata'
        $ts = [long](Get-JProp $meta 'timestamp' 0)
        $when = if ($ts) { [DateTimeOffset]::FromUnixTimeMilliseconds($ts).ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss") } else { "?" }
        Write-Host "  $when"
        $content = [string](Get-JProp $e 'content' '')
        foreach ($line in (($content -split "`n") | Select-Object -First 6)) { Write-Host "    $line" }
        Write-Host ""
    }
}

function Invoke-Journal {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "help" }
    $api = Get-ApiBase
    switch ($sub) {
        "list" {
            $user = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            if (-not $user) { Write-Err2 (_T 'journal.usage_list'); exit 1 }
            $tag = if ($Rest.Count -ge 3) { $Rest[2] } else { $null }
            $limit = if ($Rest.Count -ge 4) { $Rest[3] } else { 20 }
            $url = "$api/api/familiar/journal?user=$([uri]::EscapeDataString($user))&limit=$limit"
            if ($tag) { $url += "&tag=$([uri]::EscapeDataString($tag))" }
            try { $d = Invoke-RestMethod -Uri $url -TimeoutSec 20 }
            catch {
                $code = try { [int]$_.Exception.Response.StatusCode } catch { 0 }
                if ($code -eq 401 -or $code -eq 403) { Write-Err2 (_T 'journal.needs_login'); exit 1 }
                Write-Err2 (_T 'journal.list_failed' $api); exit 1
            }
            $tagSuffix = if (Get-JProp $d 'tag') { " [tag=$(Get-JProp $d 'tag')]" } else { "" }
            Write-Host "$(Get-JProp $d 'count' 0) entries for $(Get-JProp $d 'user' $user)$tagSuffix"
            Write-Host ""
            Write-JournalEntries (Get-JProp $d 'entries')
        }
        "search" {
            $user = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            $query = if ($Rest.Count -ge 3) { $Rest[2] } else { $null }
            if (-not $user -or -not $query) { Write-Err2 (_T 'journal.usage_search'); exit 1 }
            $limit = if ($Rest.Count -ge 4) { $Rest[3] } else { 20 }
            $url = "$api/api/familiar/journal/search?user=$([uri]::EscapeDataString($user))&q=$([uri]::EscapeDataString($query))&limit=$limit"
            try { $d = Invoke-RestMethod -Uri $url -TimeoutSec 30 }
            catch {
                $code = try { [int]$_.Exception.Response.StatusCode } catch { 0 }
                if ($code -eq 401 -or $code -eq 403) { Write-Err2 (_T 'journal.needs_login'); exit 1 }
                Write-Err2 (_T 'journal.search_failed' $api); exit 1
            }
            Write-Host "$(Get-JProp $d 'count' 0) matches for '$(Get-JProp $d 'query' $query)' (user $(Get-JProp $d 'user' $user))"
            Write-Host ""
            Write-JournalEntries (Get-JProp $d 'entries')
        }
        "tags" {
            Write-Host (_T 'journal.tags.title')
            foreach ($k in @('familiar_shaped','familiar_revised','familiar_retired','familiar_unretired',
                             'familiar_summoned','familiar_returned','familiar_stuck','familiar_cancelled',
                             'bunshin_dispatch','bunshin_return','imprint_created','imprint_restored')) {
                Write-Host (_T "journal.tags.$k")
            }
            Write-Host ""
            Write-Host (_T 'journal.tags.example')
        }
        { $_ -in @("help","-h","--help") } {
            Write-Host (_T 'journal.help.usage_header')
            Write-Host (_T 'journal.help.cmd_list')
            Write-Host (_T 'journal.help.cmd_search')
            Write-Host (_T 'journal.help.cmd_tags')
            Write-Host ""
            Write-Host (_T 'journal.help.env_header')
            Write-Host (_T 'journal.help.env_api_url')
        }
        default {
            Write-Err2 (_T 'journal.unknown_subcommand' $sub)
            Write-Err2 (_T 'journal.try_help')
            exit 1
        }
    }
}

function Invoke-Recipes {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "help" }
    $api = Get-ApiBase
    switch ($sub) {
        "list" {
            try { $d = Invoke-RestMethod -Uri "$api/api/recipes" -TimeoutSec 20 }
            catch { Write-Err2 (_T 'recipes.request_failed' $api); exit 1 }
            $n = [int](Get-JProp $d 'count' 0)
            if ($n -eq 0) { Write-Host (_T 'recipes.list.empty'); return }
            Write-Host (_T 'recipes.list.header' "$n")
            foreach ($r in @(Get-JProp $d 'rows' @())) {
                $en = if (Get-JProp $r 'enabled' $false) { "on" } else { "off" }
                Write-Host (_T 'recipes.list.row' "$(Get-JProp $r 'recipeId' '?')" $en "$(Get-JProp $r 'cadenceTier' '?')" "$(Get-JProp $r 'queueDepth' 0)" "$(Get-JProp $r 'lastStatus' '-')")
            }
        }
        "status" {
            $name = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            if (-not $name) { Write-Err2 (_T 'recipes.usage.status'); exit 1 }
            try { $d = Invoke-RestMethod -Uri "$api/api/recipes/$name" -TimeoutSec 20 }
            catch { Write-Err2 (_T 'recipes.request_failed' $api); exit 1 }
            $enrolls = @(Get-JProp $d 'enrollments' @())
            $runs = @(Get-JProp $d 'runs' @())
            if ($enrolls.Count -eq 0 -and $runs.Count -eq 0) { Write-Host (_T 'recipes.status.not_found' $name); return }
            Write-Host (_T 'recipes.status.header' "$(Get-JProp $d 'recipeId' $name)")
            Write-Host (_T 'recipes.status.enrollments_header' "$($enrolls.Count)")
            foreach ($e in $enrolls) {
                $gaps = @(Get-JProp $e 'gapKeys' @()) -join ','
                if (-not $gaps) { $gaps = '-' }
                $en = if (Get-JProp $e 'enabled' $false) { "on" } else { "off" }
                Write-Host (_T 'recipes.status.enrollment_row' "$(Get-JProp $e 'agentDid' '*')" $en "$(Get-JProp $e 'cadenceTier' '?')" "$(Get-JProp $e 'consecutiveSuccesses' 0)" $gaps)
            }
            Write-Host ""
            Write-Host (_T 'recipes.status.runs_header' "$($runs.Count)")
            foreach ($r in ($runs | Select-Object -First 10)) {
                $ts = Get-JProp $r 'completedAt' (Get-JProp $r 'attemptedAt' (Get-JProp $r 'enqueuedAt' '?'))
                Write-Host (_T 'recipes.status.run_row' "$ts" "$(Get-JProp $r 'status' '?')" "$(Get-JProp $r 'triggerSource' '?')" "$(Get-JProp $r 'triggerReason' '-')")
            }
        }
        "log" {
            $name = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            if (-not $name) { Write-Err2 (_T 'recipes.usage.log'); exit 1 }
            $limit = 20
            for ($i = 2; $i -lt $Rest.Count; $i++) {
                if ($Rest[$i] -eq "--limit" -and ($i + 1) -lt $Rest.Count) { $limit = $Rest[$i+1]; $i++ }
            }
            try { $d = Invoke-RestMethod -Uri "$api/api/recipes/$name/log?limit=$limit" -TimeoutSec 20 }
            catch { Write-Err2 (_T 'recipes.request_failed' $api); exit 1 }
            $n = [int](Get-JProp $d 'count' 0)
            if ($n -eq 0) { Write-Host (_T 'recipes.log.empty' $name); return }
            Write-Host (_T 'recipes.log.header' $name "$n")
            foreach ($r in @(Get-JProp $d 'rows' @())) {
                Write-Host (_T 'recipes.log.row' "$(Get-JProp $r 'completedAt' '?')" "$(Get-JProp $r 'status' '?')" "$(Get-JProp $r 'triggerSource' '?')" "$(Get-JProp $r 'agentDid' '*')")
            }
        }
        { $_ -in @("pause","resume") } {
            $verb = $_
            $name = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            $did = if ($Rest.Count -ge 3) { $Rest[2] } else { $null }
            if (-not $name) { Write-Err2 (_T "recipes.usage.$verb"); exit 1 }
            $url = "$api/api/recipes/$name/$verb"
            if ($did) { $url += "?agentDid=$([uri]::EscapeDataString($did))" }
            try { $d = Invoke-RestMethod -Method Post -Uri $url -TimeoutSec 20 }
            catch { Write-Err2 (_T 'recipes.request_failed' $api); exit 1 }
            $expected = if ($verb -eq "pause") { "paused" } else { "resumed" }
            $tpl = if ((Get-JProp $d 'status') -eq $expected) { "recipes.$verb.ok" } else { "recipes.$verb.not_found" }
            Write-Host (_T $tpl "$(Get-JProp $d 'recipeId' $name)" "$(Get-JProp $d 'agentDid' '*')")
        }
        "run" {
            $name = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            if (-not $name) { Write-Err2 (_T 'recipes.usage.run'); exit 1 }
            $entity = ""; $paramsKv = ""
            for ($i = 2; $i -lt $Rest.Count; $i++) {
                switch ($Rest[$i]) {
                    "--entity" { if (($i + 1) -lt $Rest.Count) { $entity = $Rest[$i+1]; $i++ } }
                    "--params" { if (($i + 1) -lt $Rest.Count) { $paramsKv = $Rest[$i+1]; $i++ } }
                }
            }
            if (-not $entity) {
                # Auto-pick when exactly one companion is enrolled in this recipe;
                # otherwise the operator must pass --entity to disambiguate.
                try {
                    $probe = Invoke-RestMethod -Uri "$api/api/recipes/$name" -TimeoutSec 10
                    $dids = @(@(Get-JProp $probe 'enrollments' @()) | ForEach-Object { Get-JProp $_ 'agentDid' } | Where-Object { $_ } | Select-Object -Unique)
                    if ($dids.Count -eq 1) { $entity = $dids[0] }
                } catch { }
                if (-not $entity) { Write-Err2 (_T 'recipes.run.no_entity'); exit 1 }
                Write-Info "auto-selected sole enrolled companion: $entity"
            }
            $params = @{}
            if ($paramsKv) {
                foreach ($tok in ($paramsKv -split ',')) {
                    if ($tok -match '=') {
                        $kv = $tok -split '=', 2
                        $params[$kv[0].Trim()] = $kv[1].Trim()
                    }
                }
            }
            # W16 — production route, steward-token gated (wyrd login first).
            $token = Get-SessionToken
            if (-not $token) { Write-Err2 (_T 'recipes.run.needs_token'); exit 1 }
            $body = @{ entityId = $entity; recipe = $name; reason = "wyrd recipes run (steward override)"; params = $params } | ConvertTo-Json -Compress
            try {
                Invoke-RestMethod -Method Post -Uri "$api/api/recipes/run" -ContentType 'application/json' `
                    -Headers @{ Authorization = "Bearer $token" } -Body $body -TimeoutSec 60 | Out-Null
            } catch { Write-Err2 (_T 'recipes.request_failed' $api); exit 1 }
            Write-Host (_T 'recipes.run.dispatched' $name $entity)
        }
        "bondholder-eligibility" {
            $map = @{ "--bondholder" = "bondholder"; "--agent" = "agent"; "--min-corpus-pairs" = "min-corpus-pairs";
                      "--min-bond-age-days" = "min-bond-age-days"; "--min-distinct-sessions" = "min-distinct-sessions";
                      "--required-bond-state" = "required-bond-state"; "--substrate-pressure-threshold" = "substrate-pressure-threshold";
                      "--min-new-turns" = "min-new-turns" }
            $q = ""
            for ($i = 1; $i -lt $Rest.Count; $i++) {
                if ($map.ContainsKey($Rest[$i]) -and ($i + 1) -lt $Rest.Count) {
                    $q += "&$($map[$Rest[$i]])=$([uri]::EscapeDataString($Rest[$i+1]))"; $i++
                }
            }
            try { Invoke-RestMethod -Method Post -Uri "$api/api/recipes/bondholder/eligibility?$($q.TrimStart('&'))" -Headers (Get-AdminHeaders) -TimeoutSec 60 | ConvertTo-Json -Depth 6 }
            catch { Write-Err2 (_T 'recipes.request_failed' $api); exit 1 }
        }
        "bondholder-pairs" {
            $map = @{ "--bondholder" = "bondholder"; "--agent" = "agent"; "--output" = "output"; "--max-pairs" = "max-pairs" }
            $q = ""
            for ($i = 1; $i -lt $Rest.Count; $i++) {
                if ($map.ContainsKey($Rest[$i]) -and ($i + 1) -lt $Rest.Count) {
                    $q += "&$($map[$Rest[$i]])=$([uri]::EscapeDataString($Rest[$i+1]))"; $i++
                }
            }
            try { Invoke-RestMethod -Method Post -Uri "$api/api/recipes/bondholder/pairs?$($q.TrimStart('&'))" -Headers (Get-AdminHeaders) -TimeoutSec 300 | ConvertTo-Json -Depth 6 }
            catch { Write-Err2 (_T 'recipes.request_failed' $api); exit 1 }
        }
        { $_ -in @("help","-h","--help") } {
            Write-Host (_T 'recipes.help.usage_header')
            Write-Host (_T 'recipes.help.cmd_list')
            Write-Host (_T 'recipes.help.cmd_status')
            Write-Host (_T 'recipes.help.cmd_log')
            Write-Host (_T 'recipes.help.cmd_pause')
            Write-Host (_T 'recipes.help.cmd_resume')
            Write-Host (_T 'recipes.help.cmd_run')
            Write-Host "  bondholder-eligibility --bondholder <did> --agent <did>  [#1035]"
            Write-Host "  bondholder-pairs --bondholder <did> --agent <did> --output <path>  [#1035]"
            Write-Host ""
            Write-Host (_T 'recipes.help.env_header')
            Write-Host (_T 'recipes.help.env_api_url')
        }
        default {
            Write-Err2 (_T 'recipes.unknown_subcommand' $sub)
            Write-Err2 (_T 'recipes.try_help')
            exit 1
        }
    }
}

# ── ResearchZosho, the research librarian ────────────────────────────────────
# wyrd researcher: install ResearchZosho (its own checked installer), run ITS setup,
# then connect this node as a patron: allow-list entry + bearer token for the
# household's identity, an MCP service entry (http, token in the conf),
# WYRDSEKAI_LIBRARY_SERVICE pointed at it, a restart. ASCII only in this block:
# Windows PowerShell 5.1 reads a BOM-less file in the system codepage.
$ResearchZoshoServiceId = "researchzosho"
$ResearchZoshoInstallUrl = if ($env:RESEARCHZOSHO_INSTALL_URL) { $env:RESEARCHZOSHO_INSTALL_URL } else { "https://researchzosho.org/install.ps1" }
$ResearchZoshoDefaultUrl = "http://127.0.0.1:4649"   # the librarian's own default (researchzosho serve)

# The librarian's reader commands: the public release says `reader`, older ones said `patron` (kept as an alias).
function Invoke-RzReader {
    param([string]$Rz, [string[]]$Rest)
    $out = & $Rz reader @Rest 2>$null
    if ($LASTEXITCODE -ne 0) { $out = & $Rz patron @Rest 2>$null }
    return $out
}

function Get-ResearchZoshoCmd {
    foreach ($n in @("researchzosho.cmd", "researchzosho.bat", "researchzosho")) {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if ($c) { return $c.Source }
    }
    $prefix = if ($env:RESEARCHZOSHO_PREFIX) { $env:RESEARCHZOSHO_PREFIX } else { Join-Path $env:LOCALAPPDATA "Programs" }
    foreach ($n in @("researchzosho.cmd", "researchzosho.bat")) {
        $p = Join-Path (Join-Path (Join-Path $prefix "researchzosho") "bin") $n
        if (Test-Path $p) { return $p }
    }
    return $null
}

function Read-ResearcherAnswer { param($Question, $Default, [switch]$Yes)
    if ($Yes) { return $Default }
    $a = Read-Host "$Question [$Default]"
    if ([string]::IsNullOrWhiteSpace($a)) { return $Default } else { return $a }
}

# Where ResearchZosho should find this home's brain: a value already in the environment, else the
# node's brain address (WYRDSEKAI_LLAMA_URL) when it is http, else the brain on this machine.
function Get-RzBrainUrl {
    if ($env:RESEARCHZOSHO_DRIVE_DEFAULT) { return $env:RESEARCHZOSHO_DRIVE_DEFAULT }
    $conf = Get-Conf
    $u = if ($env:WYRDSEKAI_LLAMA_URL) { $env:WYRDSEKAI_LLAMA_URL } elseif ($conf.Contains('WYRDSEKAI_LLAMA_URL')) { [string]$conf['WYRDSEKAI_LLAMA_URL'] } else { "" }
    if ($u -match '^https?://') { return ($u.TrimEnd('/') -replace '/v1$', '') }
    return "http://127.0.0.1:$DrivePort"
}

function Install-ResearchZosho { param([switch]$Yes)
    $have = Get-ResearchZoshoCmd
    if ($have) { Write-Ok "ResearchZosho already installed: $have"; return $have }
    # No Java warning here: since ResearchZosho 0.1.6 its installer takes the build that carries its own runtime when Java 21 is missing.
    $tmp = Join-Path $env:TEMP "wyrd-researchzosho-install.ps1"
    Write-Info "Fetching the ResearchZosho installer from $ResearchZoshoInstallUrl"
    try { Invoke-WebRequest -Uri $ResearchZoshoInstallUrl -OutFile $tmp -TimeoutSec 120 } catch { Write-Err2 "Could not fetch the installer: $($_.Exception.Message)"; return $null }
    # The installer downloads the release and its SHA256SUMS from the same GitHub release and refuses a mismatch.
    & powershell -NoProfile -ExecutionPolicy Bypass -File $tmp
    if ($LASTEXITCODE -ne 0) { Write-Err2 "The ResearchZosho installer failed."; return $null }
    Remove-Item $tmp -ErrorAction SilentlyContinue
    $have = Get-ResearchZoshoCmd
    if (-not $have) { Write-Err2 "Installed, but researchzosho is not on PATH yet. Open a new terminal, then: wyrd researcher setup"; return $null }
    return $have
}

function Write-ResearcherService { param($Entry, $Disable)
    $f = Join-Path $DataDir "mcp-services.json"
    $doc = @{ mcp_services = @() }
    if (Test-Path $f) {
        try {
            $loaded = Get-Content $f -Raw | ConvertFrom-Json
            if ($loaded.mcp_services) { $doc = @{ mcp_services = @($loaded.mcp_services) } }
        } catch { }
    }
    $out = @()
    foreach ($s in $doc.mcp_services) {
        if ($s.id -eq $Entry.id) { continue }
        if ($Disable -and $s.id -eq $Disable) { $s | Add-Member -NotePropertyName enabled -NotePropertyValue $false -Force }
        $out += $s
    }
    $out += $Entry
    $json = @{ mcp_services = $out } | ConvertTo-Json -Depth 6
    New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
    # ASCII: the file is read by the JVM as UTF-8 and every value here is ASCII anyway.
    Set-Content -Path $f -Value $json -Encoding ASCII
    return $f
}

function Get-WyrdLanIp {
    if ($env:WYRDSEKAI_LAN_IP) { return $env:WYRDSEKAI_LAN_IP }
    try {
        $c = Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPv4DefaultGateway -and $_.IPv4Address } | Select-Object -First 1
        if ($c) { return $c.IPv4Address.IPAddress }
    } catch { }
    return $null
}

# Ask the librarian to let this household in (contract 1.5), wait for the owner's answer, collect the token.
function Request-ResearchZoshoAccess { param($Url, $Did, $Name, [switch]$Yes, [int]$WaitSeconds)
    $f = Join-Path $DataDir "researcher-request.json"
    $reqId = $null; $claim = $null
    if (Test-Path $f) {
        try { $saved = Get-Content $f -Raw | ConvertFrom-Json; if ($saved.url -eq $Url) { $reqId = $saved.request_id; $claim = $saved.claim; Write-Info "Resuming access request $reqId at $Url" } } catch { }
    }
    if (-not $reqId) {
        $body = @{ did = $Did; name = $Name; note = "A Wyrdsekai household asking to be a patron: its companions ask the desk, read what is established, and hand questions over for the night." } | ConvertTo-Json -Compress
        try { $r = Invoke-RestMethod -Method Post -Uri "$Url/v1/request_access" -ContentType 'application/json' -Body $body -TimeoutSec 15 }
        catch { Write-Err2 "The librarian at $Url did not take an access request. Is it running, and reachable from here?"; return $null }
        $reqId = $r.request_id; $claim = $r.claim
        if (-not $reqId) { Write-Err2 "The librarian answered without a request id."; return $null }
        if (-not $claim) { Write-Err2 "A request from this household is already pending there as $reqId, but its claim secret is not on this machine. Ask the owner to deny it (researchzosho reader deny $reqId), then link again."; return $null }
        New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
        @{ url = $Url; request_id = $reqId; claim = $claim; did = $Did } | ConvertTo-Json -Compress | Set-Content -Path $f -Encoding ASCII
        Write-Info "Asked to be let in: request $reqId."
    }
    Write-Host ""
    Write-Host "  On the librarian's machine, the owner approves with:"
    Write-Host "      researchzosho reader approve $reqId write"
    Write-Host "  (or denies with: researchzosho reader deny $reqId)"
    Write-Host ""
    if ($WaitSeconds -le 0) { $WaitSeconds = if ($Yes) { 120 } else { 600 } }
    $waited = 0
    while ($true) {
        try { $o = Invoke-RestMethod -Method Post -Uri "$Url/v1/access" -ContentType 'application/json' -Body (@{ request_id = $reqId; claim = $claim } | ConvertTo-Json -Compress) -TimeoutSec 10 } catch { $o = $null }
        if ($o -and $o.state -eq 'approved') {
            if ($o.token) { Remove-Item $f -ErrorAction SilentlyContinue; Write-Ok "Let in as a $($o.level) reader."; return $o.token }
            Write-Err2 "Approved, but the token was already collected once; ask the owner for a new token."; Remove-Item $f -ErrorAction SilentlyContinue; return $null
        }
        if ($o -and $o.state -eq 'denied') { Write-Err2 "The owner denied the request: $($o.reason)"; Remove-Item $f -ErrorAction SilentlyContinue; return $null }
        if ($o -and $o.state -eq 'lapsed') { Write-Err2 "The request lapsed unanswered; link again to ask afresh."; Remove-Item $f -ErrorAction SilentlyContinue; return $null }
        if ($waited -ge $WaitSeconds) { Write-Warn2 "Still pending after $([int]($WaitSeconds/60)) min. Run 'wyrd researcher link $Url' again after the owner approves - the request is remembered."; return $null }
        if ($waited -eq 0) { Write-Info "Waiting for the owner's answer (up to $([int]($WaitSeconds/60)) min; Ctrl-C and link again later is fine)..." }
        Start-Sleep -Seconds 5; $waited += 5
    }
}

# Subscribe this node's webhook door to the librarian's changes (contract 1.5). Best effort.
function Subscribe-ResearchZosho { param($Url, $Token, [switch]$NoWebhook)
    if ($NoWebhook) { return }
    # Loopback first for a librarian on this machine (a LAN address stops working when it changes);
    # a librarian that refuses loopback is given the LAN address. The other form is dropped only
    # after one is accepted.
    $lan = Get-WyrdLanIp
    $hosts = @()
    if ($Url -match '^https?://(127\.|localhost[:/]|localhost$|\[::1\])') { $hosts += '127.0.0.1' }
    if ($lan) { $hosts += $lan }
    if ($hosts.Count -eq 0) { Write-Warn2 "No LAN address found for this node - the librarian's pushes are off; recall runs at sleep from the feed."; return }
    $port = if ($env:WYRDSEKAI_PORT) { $env:WYRDSEKAI_PORT } else { $RestPort }
    $headers = @{ Authorization = "Bearer $Token" }
    $r = $null; $hook = $null; $used = $null
    foreach ($ip in $hosts) {
        $hook = "http://${ip}:${port}/api/library/webhook/$ResearchZoshoServiceId"
        try { $r = Invoke-RestMethod -Method Post -Uri "$Url/v1/subscribe" -Headers $headers -ContentType 'application/json' -Body (@{ url = $hook } | ConvertTo-Json -Compress) -TimeoutSec 15 } catch { $r = $null }
        if ($r -and $r.secret) { $used = $ip; break }
    }
    if (-not $used) { Write-Warn2 "The librarian did not accept a webhook to $hook (it may not reach this node) - recall runs at sleep from the feed."; return }
    foreach ($ip in $hosts) {
        if ($ip -eq $used) { continue }
        $stale = "http://${ip}:${port}/api/library/webhook/$ResearchZoshoServiceId"
        try { Invoke-RestMethod -Method Post -Uri "$Url/v1/unsubscribe" -Headers $headers -ContentType 'application/json' -Body (@{ url = $stale } | ConvertTo-Json -Compress) -TimeoutSec 10 | Out-Null } catch { }
    }
    Set-ConfKey ("WYRDSEKAI_LIBRARY_WEBHOOK_SECRET_" + $ResearchZoshoServiceId.ToUpper().Replace('-', '_')) $r.secret
    Write-Ok "The librarian will push its changes to $hook (signed): recalls apply on the spot, and a landed write-up is told to the companions."
}

function Connect-ResearchZosho { param($Url, $Token, $Rz, $Stdio, [switch]$Yes, [switch]$NoRestart, [switch]$NoWebhook, [int]$WaitSeconds)
    $api = Get-ApiBase
    $did = $null
    try { $ctx = Invoke-RestMethod -Uri "$api/api/study/sharing-context" -TimeoutSec 8; $did = $ctx.person } catch { }
    if (-not $did) { Write-Err2 "The node is not running at $api, or has no identity yet; the token names the household, so start it first: wyrd start"; return $false }
    $zone = if ($env:WYRDSEKAI_ZONE_NAME) { $env:WYRDSEKAI_ZONE_NAME } else { $env:COMPUTERNAME }
    if ($Stdio) {
        if ($Rz) { Invoke-RzReader -Rz $Rz -Rest @('allow', $did, 'write', "$zone household (wyrdsekai)") | Out-Null; Write-Ok "Allowed $did to write to the library." }
        else { Write-Warn2 "On the librarian's machine, allow this household:  researchzosho reader allow $did write ""$zone household (wyrdsekai)""" }
        $entry = [ordered]@{ id = $ResearchZoshoServiceId; name = "ResearchZosho"; transport = "stdio"; endpoint = $Stdio; tier = "local"; enabled = $true }
    } else {
        if (-not $Token -and $Rz) {
            Invoke-RzReader -Rz $Rz -Rest @('allow', $did, 'write', "$zone household (wyrdsekai)") | Out-Null
            $Token = (Invoke-RzReader -Rz $Rz -Rest @('token', $did) | Select-Object -Last 1)
            if (-not $Token) { Write-Err2 "Could not issue a token for $did."; return $false }
            Write-Ok "Allowed $did to write to the library and issued its token (kept only as a hash there)."
        }
        if (-not $Token) {
            # No shell on the librarian's machine: ask to be let in (contract 1.5), then collect the token.
            $Token = Request-ResearchZoshoAccess -Url $Url.TrimEnd('/') -Did $did -Name "$zone household (wyrdsekai)" -Yes:$Yes -WaitSeconds $WaitSeconds
            if (-not $Token) { return $false }
        }
        try { $st = Invoke-RestMethod -Uri "$($Url.TrimEnd('/'))/v1/status" -Headers @{ Authorization = "Bearer $Token" } -TimeoutSec 8 }
        catch { Write-Err2 "The librarian at $Url did not answer with that token. Is the service running (researchzosho service status)?"; return $false }
        Write-Ok "The librarian answers: $($st.library_name) (contract $($st.contract))"
        Set-ConfKey ("WYRDSEKAI_MCP_KEY_" + $ResearchZoshoServiceId.ToUpper().Replace('-', '_')) $Token
        Subscribe-ResearchZosho -Url $Url.TrimEnd('/') -Token $Token -NoWebhook:$NoWebhook
        $entry = [ordered]@{ id = $ResearchZoshoServiceId; name = "ResearchZosho"; transport = "http"; endpoint = ($Url.TrimEnd('/') + "/rpc"); tier = "local"; auth = @{ type = "bearer"; safe_key = $ResearchZoshoServiceId }; enabled = $true }
    }
    $conf = Get-Conf
    $old = if ($conf.Contains('WYRDSEKAI_LIBRARY_SERVICE')) { $conf['WYRDSEKAI_LIBRARY_SERVICE'] } else { "" }
    $disable = $null
    if ($old -and $old -ne $ResearchZoshoServiceId) {
        $a = Read-ResearcherAnswer "The library role is played by '$old' today. Disable that entry now that ResearchZosho takes the role? (Y/n)" "Y" -Yes:$Yes
        if ($a -match '^[Yy]') { $disable = $old }
    }
    $f = Write-ResearcherService -Entry $entry -Disable $disable
    Set-ConfKey 'WYRDSEKAI_LIBRARY_SERVICE' $ResearchZoshoServiceId
    Write-Ok "Registered '$ResearchZoshoServiceId' in $f and made it the library role."
    $r = if ($NoRestart) { "n" } else { Read-ResearcherAnswer "Restart the node so the companions can reach the librarian? (Y/n)" "Y" -Yes:$Yes }
    if ($r -match '^[Yy]') { Invoke-Stop; Start-Sleep -Seconds 1; Invoke-Start; Write-Ok "Restarted." } else { Write-Info "Restart when convenient: wyrd restart" }
    Write-Host ""
    Write-Host "Next:  the desk item 'librarian_desk' in a room - ask, search:, established?, research: <question>, jobs, read <id>"
    Write-Host "       wyrd researcher status"
    return $true
}

function Invoke-Items {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "check" }
    $args2 = if ($Rest.Count -gt 1) { @($Rest[1..($Rest.Count-1)]) } else { @() }
    switch ($sub) {
        "check" {
            # Every item script's world.* calls against the API this build serves; exit 1 on any mis-wired item.
            $env:WYRDSEKAI_DATA_DIR = $DataDir
            $prevOpts = $env:JAVA_TOOL_OPTIONS
            $env:JAVA_TOOL_OPTIONS = "--enable-native-access=ALL-UNNAMED --sun-misc-unsafe-memory-access=allow -Dpolyglot.engine.WarnInterpreterOnly=false -Dpolyglot.log.level=OFF"
            try { $rc = Invoke-WyrdJavaClass -Class "org.wyrdsekai.core.item.ItemWiringCli" -JavaArgs $args2 }
            finally { if ($null -eq $prevOpts) { Remove-Item Env:\JAVA_TOOL_OPTIONS -ErrorAction SilentlyContinue } else { $env:JAVA_TOOL_OPTIONS = $prevOpts } }
            exit $rc
        }
        { $_ -in @("broken", "repair") } {
            # Items that are placed and would be refused by today's contract gate, and the way to
            # have one repaired: a copy goes through the coding backend, and the placed file is
            # replaced only when the copy has no problems left.
            $token = Get-SessionToken
            if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
            $hdr = @{ Authorization = "Bearer $token" }
            $base = Get-ApiBase
            try {
                $broken = @((Invoke-RestMethod -Uri "$base/api/items/broken" -Headers $hdr -TimeoutSec 120).broken)
                if ($sub -eq "broken") {
                    if ($broken.Count -eq 0) { Write-Host "Every household item passes the contract gate."; return }
                    foreach ($r in $broken) { Write-Host "BROKEN  $($r.item)"; foreach ($q in $r.problems) { Write-Host "    $q" } }
                    Write-Host "$($broken.Count) item(s). Repair one with: wyrd items repair <name>   (or --all)"
                    return
                }
                $names = if ($args2.Count -ge 1 -and $args2[0] -eq '--all') { @($broken | ForEach-Object { $_.item }) } elseif ($args2.Count -ge 1) { @($args2[0]) } else { @() }
                if ($names.Count -eq 0) { Write-Host "Usage: wyrd items repair <name> | --all"; exit 64 }
                foreach ($n in $names) {
                    Write-Info "Repairing $n (a copy goes through the coding backend; this can take a few minutes)..."
                    $d = Invoke-RestMethod -Method Post -Uri "$base/api/items/repair" -Headers $hdr -ContentType 'application/json' -Body (@{ item = $n } | ConvertTo-Json) -TimeoutSec 1800
                    Write-Host ("    {0}: {1}" -f $(if ($d.fixed) { "FIXED" } else { "not fixed" }), $d.note)
                    foreach ($q in @($d.after)) { Write-Host "    still: $q" }
                }
            } catch {
                $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
                if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
                if ($code -eq 403) { Write-Err2 "Only the steward repairs items."; exit 1 }
                Write-Err2 "The server did not answer at $base - is it running?"; exit 1
            }
        }
        "made" {
            $token = Get-SessionToken
            if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
            $base = Get-ApiBase
            try { $d = Invoke-RestMethod -Uri "$base/api/items/made" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 20 }
            catch {
                $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
                if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
                if ($code -eq 403) { Write-Err2 "Only the steward sees this list."; exit 1 }
                Write-Err2 "The server did not answer at $base - is it running? ($($_.Exception.Message))"; exit 1
            }
            $rows = @($d.items)
            Write-Host ("{0,-34} {1,-16} {2,-12} {3,7}  {4,-8} {5}" -f 'ITEM', 'MADE BY', 'FOR', 'UNUSED', 'STATE', 'HELD BECAUSE')
            foreach ($r in ($rows | Sort-Object @{ Expression = { [bool]$_.putAway } }, @{ Expression = { [int]$_.unusedDays }; Descending = $true })) {
                $name = "$($r.item)"; if ($name.Length -gt 34) { $name = $name.Substring(0, 31) + '...' }
                $by = "$($r.madeBy)"; if ($by.Length -gt 16) { $by = $by.Substring(0, 16) }
                $state = if ($r.cold) { 'cold' } elseif ($r.putAway) { 'away' } else { 'out' }
                Write-Host ("{0,-34} {1,-16} {2,-12} {3,5}d   {4,-8} {5}" -f $name, $by, "$($r.madeFor)", [int]$r.unusedDays, $state, "$($r.held)")
            }
            $away = @($rows | Where-Object { $_.putAway }).Count
            Write-Host "$($rows.Count) made item(s); $away put away. An item unused for $($d.unusedDays) days is put away ($($d.firstLookDays) days of watching for ones made before the record); it is kept, and named again it is taken out. $($d.outMax) stay out per companion."
        }
        "find" {
            Show-ArchiveFind 'items' (Get-ApiBase) @($Rest | Select-Object -Skip 1)
        }
        "out" {
            $item = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            if (-not $item -or $item.StartsWith('--')) { Write-Err2 "Usage: wyrd items out <item> [--of <companion-id>]"; exit 2 }
            $of = $null; for ($i = 2; $i -lt $Rest.Count - 1; $i++) { if ($Rest[$i] -eq '--of') { $of = $Rest[$i + 1] } }
            $token = Get-SessionToken
            if (-not $token) { Write-Err2 "Log in first: wyrd login"; exit 1 }
            $base = Get-ApiBase
            $q = "item=" + [uri]::EscapeDataString($item); if ($of) { $q += "&of=" + [uri]::EscapeDataString($of) }
            try {
                $d = Invoke-RestMethod -Method Post -Uri "$base/api/items/made/out?$q" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 20
                Write-Host $d.message
            } catch {
                $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
                if ($code -eq 401) { Write-Err2 "Your session has expired - run: wyrd login"; exit 1 }
                $body = $null; try { $body = $_.ErrorDetails.Message | ConvertFrom-Json } catch { }
                Write-Err2 $(if ($body -and $body.message) { $body.message } elseif ($body -and $body.error) { $body.error } else { $_.Exception.Message })
                exit 1
            }
        }
        default { Write-Host "Usage: wyrd items check [--quiet] [dir...] | broken | repair <name>|--all | made | find [words] [--cold] | out <item>"; if ($sub -ne 'help') { exit 2 } }
    }
}

# -- The library's model: the companions' brain by default, or a model of its own --------------
# `wyrd researcher setup` offers ResearchZosho this home's brain, and that stays the default. A
# research run can hold that model for up to 90 minutes, so `wyrd researcher gpu` shows where the
# library's model runs and moves it: to a model server on another household machine, or back to the
# brain. Choosing a card of this machine (`researchzosho model install --own --gpu <n>`) is Linux
# only. Every change goes through ResearchZosho's own commands; Wyrdsekai never writes its files.
# ResearchZosho 0.5.1 switches its model while the service runs (`model use`); 0.5.0's service reads
# the address only when it starts, so with 0.5.0 the service is restarted.

# ResearchZosho's own `model status` (its first line says where its model is), or $null.
function Get-RzModelStatus([string]$Rz) {
    $out = $null; $rc = 1
    $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & $Rz model status 2>$null; $rc = $LASTEXITCODE } catch { $out = $null } finally { $ErrorActionPreference = $prevEAP }
    if ($rc -ne 0 -or -not $out) { return $null }
    return (($out | Out-String).TrimEnd())
}
function Get-RzDriveOf([string]$Status) {
    if (-not $Status) { return $null }
    foreach ($l in ($Status -split "`r?`n")) { if ($l -match '^\s*drive:\s*(.+?)\s*$') { return $Matches[1] } }
    return $null
}
function Test-RzHasOwnModel([string]$Status) {
    return ([bool]$Status) -and ($Status -notmatch "no model server of this machine's own")
}
function Test-RzLocalHost([string]$HostName) {
    if ($HostName -in @('localhost', '::1', '[::1]', '0.0.0.0') -or $HostName -like '127.*') { return $true }
    $mine = @($env:COMPUTERNAME, $env:WYRDSEKAI_LAN_IP)
    try { $mine += [System.Net.Dns]::GetHostName() } catch { }
    try { $mine += @([System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) | ForEach-Object { $_.IPAddressToString }) } catch { }
    foreach ($m in $mine) { if ($m -and ([string]$m).ToLower() -eq $HostName) { return $true } }
    return $false
}
# A model server's address as "<host>:<port>" for comparing two of them; this machine reads as "local".
function ConvertTo-RzUrlKey([string]$Url) {
    if (-not $Url) { return $null }
    $scheme = if ($Url -match '^https://') { 'https' } else { 'http' }
    $hp = (($Url -replace '^[a-zA-Z]+://', '') -split '/')[0]
    if (-not $hp) { return $null }
    $h = $hp; $p = $null
    if ($hp -match '^(\[[^\]]+\])(?::(\d+))?$') { $h = $Matches[1]; $p = $Matches[2] }
    elseif ($hp -match '^([^:]+):(\d+)$') { $h = $Matches[1]; $p = $Matches[2] }
    if (-not $p) { $p = if ($scheme -eq 'https') { '443' } else { '80' } }
    $h = $h.ToLower()
    if (Test-RzLocalHost $h) { $h = 'local' }
    return "${h}:$p"
}
# Where the library's model runs, against this node's brain: shared | own (this machine) | other.
function Get-RzWhere([string]$Drive, [string]$Brain) {
    if (-not $Drive -or $Drive -eq '(unset)') { $Drive = 'http://localhost:8200' }   # ResearchZosho's own default
    $dk = ConvertTo-RzUrlKey $Drive
    if (-not $dk) { return 'other' }
    $bk = ConvertTo-RzUrlKey $Brain
    if ($bk -and ($dk -eq $bk -or $dk -eq (($bk -replace ':\d+$', '') + ":$VoicePort"))) { return 'shared' }
    if ($dk -like 'local:*') { return 'own' }
    return 'other'
}
# This machine's NVIDIA cards (index, name, MiB, MiB in use, who: brain, free or empty), or $null.
function Get-RzGpuCards([string]$Brain) {
    if (-not (Get-Command nvidia-smi -ErrorAction SilentlyContinue)) { return $null }
    $rows = @(); $apps = @()
    $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        # quoted: a comma in a bare argument makes an array
        $rows = @(& nvidia-smi '--query-gpu=index,uuid,name,memory.total,memory.used' '--format=csv,noheader,nounits' 2>$null)
        $apps = @(& nvidia-smi '--query-compute-apps=gpu_uuid,pid' '--format=csv,noheader' 2>$null)
    } catch { } finally { $ErrorActionPreference = $prevEAP }
    $brainPids = @()
    if ((ConvertTo-RzUrlKey $Brain) -like 'local:*') {
        foreach ($f in @($LlamaPidFile, $VoicePidFile)) { $p = Get-LlamaPid -File $f; if ($p) { $brainPids += [string]$p } }
    }
    $cards = @()
    foreach ($r in $rows) {
        $f = @(([string]$r) -split ',' | ForEach-Object { $_.Trim() })
        if ($f.Count -lt 5 -or -not $f[0]) { continue }
        $onBrain = $false; $n = 0
        foreach ($a in $apps) {
            $g = @(([string]$a) -split ',' | ForEach-Object { $_.Trim() })
            if ($g.Count -lt 2 -or $g[0] -ne $f[1]) { continue }
            $n++
            if ($brainPids -contains $g[1]) { $onBrain = $true }
        }
        $total = 0; $used = 0
        [void][int]::TryParse($f[3], [ref]$total); [void][int]::TryParse($f[4], [ref]$used)
        $who = if ($onBrain) { 'brain' } elseif ($n -eq 0 -and $total -gt 0 -and ($used * 5) -lt $total) { 'free' } else { '' }
        $cards += [pscustomobject]@{ Index = $f[0]; Name = $f[2]; Total = $f[3]; Used = $f[4]; Who = $who }
    }
    if ($cards.Count -eq 0) { return $null }
    return ,$cards
}

# The suggestion, never automatic: when the library shares the companions' brain, what it is, why
# it matters, and the command. Empty otherwise.
function Get-RzGpuSuggestion([string]$Rz) {
    $st = Get-RzModelStatus $Rz
    if (-not $st) { return @() }
    $brain = Get-RzBrainUrl
    if ((Get-RzWhere (Get-RzDriveOf $st) $brain) -ne 'shared') { return @() }
    return @((_T 'researcher.gpu.suggest_shares' $brain), (_T 'researcher.gpu.suggest_why'), (_T 'researcher.gpu.suggest_cmd'))
}

# `wyrd researcher gpu`: one screen, where the library's model runs and how to change it.
function Show-RzGpu([string]$Rz) {
    $brain = Get-RzBrainUrl
    $st = Get-RzModelStatus $Rz
    $where = ''
    Write-Host (_T 'researcher.gpu.title')
    if (-not $st) { Write-Host (_T 'researcher.gpu.now_unknown') }
    else {
        $d = Get-RzDriveOf $st; $where = Get-RzWhere $d $brain
        if (-not $d -or $d -eq '(unset)') { $d = 'http://localhost:8200' }
        switch ($where) {
            'shared' { Write-Host (_T 'researcher.gpu.now_shared' $d) }
            'own' { Write-Host (_T 'researcher.gpu.now_own' $d); Write-Host (_T 'researcher.gpu.brain' $brain) }
            default { Write-Host (_T 'researcher.gpu.now_other' $d); Write-Host (_T 'researcher.gpu.brain' $brain) }
        }
    }
    $cards = Get-RzGpuCards $brain
    if ($cards) {
        Write-Host (_T 'researcher.gpu.cards')
        foreach ($c in $cards) {
            $mark = switch ($c.Who) { 'brain' { _T 'researcher.gpu.card_brain' } 'free' { _T 'researcher.gpu.card_free' } default { '' } }
            Write-Host (_T 'researcher.gpu.card' $c.Index $c.Name $c.Total $c.Used $mark)
        }
    } else { Write-Host (_T 'researcher.gpu.no_cards') }
    Write-Host ""
    if ($where -eq 'shared' -or -not $where) {
        Write-Host (_T 'researcher.gpu.why')
        Write-Host (_T 'researcher.gpu.linux_only')
        Write-Host (_T 'researcher.gpu.cmd_host')
    } else { Write-Host (_T 'researcher.gpu.cmd_shared') }
}

# ResearchZosho 0.5.0: restart the librarian's logon task so it reads its model address again (it reads it once, at start):
# stop the server it recorded, start its task script, as ResearchZosho's own service install does.
function Restart-RzService {
    $state = Join-Path $env:USERPROFILE '.researchzosho'
    if (-not (Test-Path $state) -and (Test-Path (Join-Path $env:USERPROFILE '.codezaiku'))) { $state = Join-Path $env:USERPROFILE '.codezaiku' }
    $taskScript = Join-Path $state 'ResearchZosho.ps1'
    if (-not (Test-Path $taskScript)) { Write-Info (_T 'researcher.gpu.no_service'); return }
    $pidFile = Join-Path $state 'researchzosho.pid'
    if (Test-Path $pidFile) {
        try {
            $p = Get-Process -Id ([int]((Get-Content $pidFile -Raw).Trim())) -ErrorAction Stop
            if ($p.ProcessName -like 'java*') { Stop-Process -Id $p.Id -Force -ErrorAction Stop; Start-Sleep -Seconds 1 }
        } catch { }
    }
    try {
        Start-Process -FilePath powershell -ArgumentList ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $taskScript + '"') -WindowStyle Hidden -ErrorAction Stop
        Write-Ok (_T 'researcher.gpu.restarted')
    } catch { Write-Warn2 (_T 'researcher.gpu.restart_failed' 'schtasks /Run /TN ResearchZosho') }
}

# ResearchZosho 0.5.1 switches its model while its service runs (`model use`), after checking that the
# server answers and the model replies; its service takes it for the next run and question. 0.5.0 has no
# such command and its service reads the address only when it starts. Invoke-RzGpu sets this once.
$script:RzLiveSwitch = $false

function Get-RzVersion([string]$Rz) {
    $v = $null
    $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $v = ((& $Rz version 2>$null | Out-String) -replace '[^\d.]', ' ').Trim().Split(' ')[0] } catch { } finally { $ErrorActionPreference = $prevEAP }
    return $v
}
# The one chat model a server lists (an embeddings or rerank model left out), or $null. ResearchZosho's
# own proxy lists its model and "embed", and `model use` needs the name when a server lists more than one.
function Get-RzChatModel([string]$Url, [string]$Now) {
    try { $r = Invoke-RestMethod -Uri ($Url.TrimEnd('/') + '/v1/models') -TimeoutSec 10 } catch { return $null }
    $chat = @(@($r.data) | ForEach-Object { [string]$_.id } | Where-Object { $_ -and $_ -notmatch 'embed|rerank' })
    # A server with several models keeps the one the library uses now.
    if ($Now -and ($chat -contains $Now)) { return $Now }
    if ($chat.Count -eq 1) { return $chat[0] }
    return $null
}
# The model the library uses now (RESEARCHZOSHO_MODEL in its own settings file; nothing in it is changed), or $null.
function Get-RzCurrentModel {
    $dir = if ($env:RESEARCHZOSHO_HOME) { $env:RESEARCHZOSHO_HOME } else { Join-Path $env:USERPROFILE '.researchzosho' }
    $f = Join-Path $dir 'config'
    if (-not (Test-Path $f)) { return $null }
    foreach ($line in (Get-Content -LiteralPath $f -ErrorAction SilentlyContinue)) {
        if ($line -match '^\s*RESEARCHZOSHO_MODEL\s*=\s*"?([^"\s]+)"?\s*$') { return $Matches[1] }
    }
    return $null
}
# ResearchZosho's own `model use`; sets $script:RzUseRc (0 switched; otherwise nothing changed, 2 = name the
# model). Called as a statement, so its words go straight to the console.
function Invoke-RzModelUse([string]$Rz, [string]$Url, [string]$Model) {
    if (-not $Model) { $Model = Get-RzChatModel $Url (Get-RzCurrentModel) }
    $script:RzUseRc = 1
    $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        if ($Model) { & $Rz model use $Url $Model } else { & $Rz model use $Url }
        $script:RzUseRc = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prevEAP }
}

# Point the library's model at <url>. With 0.5.1: `model use`. With 0.5.0, which has no command that sets
# only that address, its own setup runs with the address (and a model named) in its environment for that
# one run: it offers them and saves them (--no-service --no-claude keep it to the questions about the
# library and the model); then what it kept is checked. Sets $script:RzDriveOk (and $script:RzUseRc).
# Called as a statement: its setup's questions go straight to the console.
function Set-RzDrive([string]$Rz, [string]$Url, [string]$Model, [switch]$Yes) {
    $script:RzDriveOk = $false
    if ($script:RzLiveSwitch) {
        Invoke-RzModelUse $Rz $Url $Model
        if ($script:RzUseRc -ne 0) { Write-Err2 (_T 'researcher.gpu.use_failed' $Url); return }
        $script:RzDriveOk = $true; return
    }
    $had = Test-Path Env:RESEARCHZOSHO_DRIVE; $prev = $env:RESEARCHZOSHO_DRIVE
    $hadM = Test-Path Env:RESEARCHZOSHO_MODEL; $prevM = $env:RESEARCHZOSHO_MODEL
    $env:RESEARCHZOSHO_DRIVE = $Url
    if ($Model) { $env:RESEARCHZOSHO_MODEL = $Model }
    $rc = 1
    $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        if ($Yes) { & $Rz setup --yes --no-service --no-claude } else { & $Rz setup --no-service --no-claude }
        $rc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEAP
        if ($had) { $env:RESEARCHZOSHO_DRIVE = $prev } else { Remove-Item Env:RESEARCHZOSHO_DRIVE -ErrorAction SilentlyContinue }
        if ($hadM) { $env:RESEARCHZOSHO_MODEL = $prevM } else { Remove-Item Env:RESEARCHZOSHO_MODEL -ErrorAction SilentlyContinue }
    }
    $d = Get-RzDriveOf (Get-RzModelStatus $Rz)
    if ($rc -ne 0 -or -not $d -or (ConvertTo-RzUrlKey $d) -ne (ConvertTo-RzUrlKey $Url)) {
        Write-Err2 (_T 'researcher.gpu.drive_not_kept' $Url $(if ($d) { $d } else { '?' })); return
    }
    $script:RzDriveOk = $true
}

function Get-RzHostUrl([string]$Target) {
    $scheme = 'http'; $rest = $Target
    if ($rest -match '^(https?)://(.*)$') { $scheme = $Matches[1]; $rest = $Matches[2] }
    $rest = ($rest -split '/')[0]
    if ($rest -notmatch ':\d+$') { $rest = "${rest}:8211" }
    return "${scheme}://$rest"
}
function Test-RzHostAnswers([string]$Url) {
    try { $null = Invoke-WebRequest -Uri ($Url.TrimEnd('/') + '/v1/models') -UseBasicParsing -TimeoutSec 10; return $true } catch { return $false }
}
function Write-RzPlanAfter {
    if ($script:RzLiveSwitch) { Write-Info (_T 'researcher.gpu.plan_use') } else { Write-Info (_T 'researcher.gpu.plan_restart') }
}
function Complete-RzGpu([string]$Rz) {
    if (-not $script:RzLiveSwitch) { Restart-RzService }
    $st = Get-RzModelStatus $Rz
    if ($st) { Write-Info (_T 'researcher.gpu.done'); Write-Host $st }
}

function Invoke-RzGpuHost([string]$Rz, [string]$Target, [string]$Model, [bool]$Yes) {
    $url = Get-RzHostUrl $Target
    if (-not (Test-RzHostAnswers $url)) {
        Write-Err2 (_T 'researcher.gpu.host_down' $url)
        Write-Host (_T 'researcher.gpu.host_prepare')
        Write-Host (_T 'researcher.gpu.host_again' $Target)
        $script:RzGpuRc = 1; return
    }
    $st = Get-RzModelStatus $Rz
    Write-Info (_T 'researcher.gpu.plan_host' $url)
    if (-not $script:RzLiveSwitch) { Write-Info (_T 'researcher.gpu.plan_setup') }
    Write-RzPlanAfter
    $a = Read-ResearcherAnswer ((_T 'researcher.gpu.ask') + " (Y/n)") "Y" -Yes:$Yes
    if ($a -notmatch '^[Yy]') { Write-Info (_T 'researcher.gpu.nothing'); return }
    $script:RzUseRc = 0
    Set-RzDrive $Rz $url $Model -Yes:$Yes
    if (-not $script:RzDriveOk) {
        if ($script:RzLiveSwitch -and $script:RzUseRc -eq 2) { Write-Host (_T 'researcher.gpu.use_name' $Target) }
        $script:RzGpuRc = 1; return
    }
    if (Test-RzHasOwnModel $st) { Write-Info (_T 'researcher.gpu.own_stays') }
    Complete-RzGpu $Rz
}

function Invoke-RzGpuShared([string]$Rz, [bool]$Yes) {
    $brain = Get-RzBrainUrl
    $st = Get-RzModelStatus $Rz
    $d = Get-RzDriveOf $st
    $own = Test-RzHasOwnModel $st
    if (-not $own -and $st -and (Get-RzWhere $d $brain) -eq 'shared') { Write-Info (_T 'researcher.gpu.already_shared' $brain); return }
    Write-Info (_T 'researcher.gpu.plan_shared' $brain)
    if ($own) { Write-Info (_T 'researcher.gpu.plan_uninstall') }
    elseif (-not $script:RzLiveSwitch) { Write-Info (_T 'researcher.gpu.plan_setup') }
    Write-RzPlanAfter
    $a = Read-ResearcherAnswer ((_T 'researcher.gpu.ask') + " (Y/n)") "Y" -Yes:$Yes
    if ($a -notmatch '^[Yy]') { Write-Info (_T 'researcher.gpu.nothing'); return }
    if ($own) {
        $rc = 1
        $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { & $Rz model uninstall; $rc = $LASTEXITCODE } finally { $ErrorActionPreference = $prevEAP }
        if ($rc -ne 0) { Write-Err2 (_T 'researcher.gpu.uninstall_failed'); $script:RzGpuRc = 1; return }
        $st = Get-RzModelStatus $Rz; $d = Get-RzDriveOf $st
    }
    if (-not $st -or (Get-RzWhere $d $brain) -ne 'shared') {
        if ($own -and -not $script:RzLiveSwitch) { Write-Info (_T 'researcher.gpu.plan_setup') }
        Set-RzDrive $Rz $brain $null -Yes:$Yes
        if (-not $script:RzDriveOk) { $script:RzGpuRc = 1; return }
    }
    Complete-RzGpu $Rz
}

# `wyrd researcher gpu [<machine> [<model>] | shared] [--yes]`; sets $script:RzGpuRc.
function Invoke-RzGpu([string[]]$GpuArgs) {
    $script:RzGpuRc = 0
    $yes = $false; $target = $null; $model = $null
    foreach ($a in @($GpuArgs)) {
        if (-not $a) { continue }
        if ($a -in @('--yes', '-y')) { $yes = $true }
        elseif ($a -in @('help', '-h', '--help')) { Write-Host (_T 'researcher.gpu.usage'); return }
        elseif ($a -like '-*' -or $model) { Write-Host (_T 'researcher.gpu.usage'); $script:RzGpuRc = 2; return }
        elseif ($target) { $model = $a }
        else { $target = $a }
    }
    if ($model -and ($target -eq 'shared' -or $target -match '^\d+$')) { Write-Host (_T 'researcher.gpu.usage'); $script:RzGpuRc = 2; return }
    $rz = Get-ResearchZoshoCmd
    if (-not $rz) { Write-Err2 (_T 'researcher.gpu.not_installed'); $script:RzGpuRc = 1; return }
    if (-not $target) { Show-RzGpu $rz; return }
    if ($target -match '^\d+$') {
        Write-Warn2 (_T 'researcher.gpu.linux_only'); Write-Host (_T 'researcher.gpu.cmd_host')
        $script:RzGpuRc = 1; return
    }
    $v = Get-RzVersion $rz
    $script:RzLiveSwitch = $false
    try { if ($v -and ([version]$v -ge [version]'0.5.1')) { $script:RzLiveSwitch = $true } } catch { }
    if ($target -eq 'shared') { Invoke-RzGpuShared $rz $yes; return }
    Invoke-RzGpuHost $rz $target $model $yes
}

function Invoke-Researcher {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }
    $args2 = if ($Rest.Count -gt 1) { @($Rest[1..($Rest.Count-1)]) } else { @() }
    $yes = $args2 -contains '--yes'
    $noRestart = $args2 -contains '--no-restart'
    $noWebhook = $args2 -contains '--no-webhook'
    $waitSeconds = 0
    for ($wi = 0; $wi -lt $args2.Count; $wi++) { if ($args2[$wi] -eq '--wait' -and ($wi + 1) -lt $args2.Count) { $waitSeconds = [int]$args2[$wi+1] * 60 } }
    switch ($sub) {
        "gpu" {
            Invoke-RzGpu $args2
            if ($script:RzGpuRc -ne 0) { exit $script:RzGpuRc }
        }
        "update" {
            # The librarian's own updater (researchzosho 0.1.2+): the latest release, verified, service restarted.
            if ($args2 | Where-Object { $_ -in @('help', '-h', '--help') }) { Write-Host (_T 'researcher.update.usage'); return }
            $rz = Get-ResearchZoshoCmd
            if (-not $rz) { Write-Err2 "ResearchZosho is not installed here (wyrd researcher setup). A librarian on another machine updates itself there: researchzosho update now"; exit 1 }
            & $rz update now @args2
            exit $LASTEXITCODE
        }
        "status" {
            $rz = Get-ResearchZoshoCmd
            Write-Host "ResearchZosho:"
            Write-Host ("  command   = {0}" -f $(if ($rz) { $rz } else { "not installed (wyrd researcher setup)" }))
            if ($rz -and (Get-UpdateMode) -ne 'off') {
                $rzv = $null; try { $rzv = ((& $rz version 2>$null | Out-String) -replace '[^\d.]', ' ').Trim().Split(' ')[0] } catch { }
                $rzl = Get-LatestRelease 'Wyrdsekai/researchzosho'
                if ($rzl -and $rzv -and (Test-VersionNewer $rzl $rzv)) { Write-Host "  latest    = $rzl - newer than $rzv (wyrd researcher update)" }
                elseif ($rzl) { Write-Host "  latest    = $rzl" }
            }
            $f = Join-Path $DataDir "mcp-services.json"
            $ep = "not registered in $f"
            if (Test-Path $f) { try { $d = Get-Content $f -Raw | ConvertFrom-Json; foreach ($s in $d.mcp_services) { if ($s.id -eq $ResearchZoshoServiceId) { $ep = "$($s.transport) $($s.endpoint)" + $(if ($s.enabled -eq $false) { " (disabled)" } else { "" }) } } } catch { } }
            Write-Host "  service   = $ep"
            $conf = Get-Conf
            $role = if ($conf.Contains('WYRDSEKAI_LIBRARY_SERVICE')) { $conf['WYRDSEKAI_LIBRARY_SERVICE'] } else { "(unset - no library configured)" }
            Write-Host "  role      = WYRDSEKAI_LIBRARY_SERVICE=$role"
            $keyvar = "WYRDSEKAI_MCP_KEY_" + $ResearchZoshoServiceId.ToUpper().Replace('-', '_')
            Write-Host ("  token     = {0}" -f $(if ($conf.Contains($keyvar)) { "set ($keyvar in $ConfFile)" } else { "none (stdio, or not linked)" }))
            if ($ep -like "http *") {
                $url = ($ep -replace '^http ', '') -replace '/rpc$', ''
                try { $h = @{}; if ($conf.Contains($keyvar)) { $h['Authorization'] = "Bearer " + $conf[$keyvar] }
                      $st = Invoke-RestMethod -Uri "$url/v1/status" -Headers $h -TimeoutSec 6; Write-Host "  daemon    = answers: $($st.library_name), contract $($st.contract)" }
                catch { Write-Host "  daemon    = not answering at $url" }
            }
            Write-Host "  grants    = none needed (the household's librarian; its own allow list decides)"
            $secretVar = "WYRDSEKAI_LIBRARY_WEBHOOK_SECRET_" + $ResearchZoshoServiceId.ToUpper().Replace('-', '_')
            Write-Host ("  webhook   = {0}" -f $(if ($conf.Contains($secretVar)) { "subscribed (changes are pushed to this node)" } else { "none (recall reads the feed at sleep)" }))
            $rq = Join-Path $DataDir "researcher-request.json"
            if (Test-Path $rq) { try { $sv = Get-Content $rq -Raw | ConvertFrom-Json; Write-Host "  pending   = access request $($sv.request_id) at $($sv.url) - link again once the owner approves" } catch { } }
        }
        "install" {
            $rz = Install-ResearchZosho -Yes:$yes
            if (-not $rz) { exit 1 }
            Write-Info "Run its setup next: $rz setup   (or all at once: wyrd researcher setup)"
        }
        "setup" {
            $url = $ResearchZoshoDefaultUrl; $port = 4649
            for ($i = 0; $i -lt $args2.Count; $i++) {
                switch ($args2[$i]) {
                    "--url"  { if (($i + 1) -lt $args2.Count) { $url = $args2[$i+1]; $i++ } }
                    "--port" { if (($i + 1) -lt $args2.Count) { $port = [int]$args2[$i+1]; $url = "http://127.0.0.1:$port"; $i++ } }
                }
            }
            $rz = Install-ResearchZosho -Yes:$yes
            if (-not $rz) { exit 1 }
            Write-Host ""
            Write-Info "ResearchZosho's own setup asks where the library goes, which model reads, and whether it runs as a service."
            Write-Info "Say yes to the service: that is what the companions talk to."
            # Tell its setup where the brain is, so it does not take the first model server that answers
            # on the usual ports (Ollama or LM Studio). A default only: a model the person already chose
            # stays, and its setup saves the choice in its own config.
            $brain = Get-RzBrainUrl
            Write-Info "The librarian will be offered this home's brain: $brain"
            $hadDefault = Test-Path Env:RESEARCHZOSHO_DRIVE_DEFAULT
            $env:RESEARCHZOSHO_DRIVE_DEFAULT = $brain
            try {
                if ($yes) { & $rz setup --yes } else { & $rz setup }
            } finally {
                if (-not $hadDefault) { Remove-Item Env:RESEARCHZOSHO_DRIVE_DEFAULT -ErrorAction SilentlyContinue }
            }
            if ($LASTEXITCODE -ne 0) { Write-Err2 "researchzosho setup failed"; exit 1 }
            Write-Host ""
            $st = $null
            try { $st = Invoke-RestMethod -Uri "$($url.TrimEnd('/'))/v1/status" -TimeoutSec 6 } catch { }
            if (-not $st) {
                Write-Warn2 "The librarian's service is not answering at $url."
                $a = Read-ResearcherAnswer "Install it as a logon task now (researchzosho service install)? (Y/n)" "Y" -Yes:$yes
                if ($a -match '^[Yy]') {
                    & $rz service install --port $port
                    for ($i = 0; $i -lt 10 -and -not $st; $i++) { Start-Sleep -Seconds 2; try { $st = Invoke-RestMethod -Uri "$($url.TrimEnd('/'))/v1/status" -TimeoutSec 4 } catch { } }
                }
            }
            if ($st) { if (-not (Connect-ResearchZosho -Url $url -Token $null -Rz $rz -Stdio $null -Yes:$yes -NoRestart:$noRestart -NoWebhook:$noWebhook)) { exit 1 } }
            else {
                Write-Warn2 "No daemon at $url - connecting over stdio instead (no overnight asks until the service runs)."
                if (-not (Connect-ResearchZosho -Url "" -Token $null -Rz $rz -Stdio "$rz mcp" -Yes:$yes -NoRestart:$noRestart -NoWebhook:$noWebhook)) { exit 1 }
            }
            $sugg = @(Get-RzGpuSuggestion $rz)
            if ($sugg.Count -gt 0) { Write-Host ""; foreach ($l in $sugg) { Write-Info $l } }
        }
        "link" {
            $url = ""; $token = $null; $stdio = $null
            for ($i = 0; $i -lt $args2.Count; $i++) {
                switch -Regex ($args2[$i]) {
                    '^--token$' { if (($i + 1) -lt $args2.Count) { $token = $args2[$i+1]; $i++ } }
                    '^--stdio$' { if (($i + 1) -lt $args2.Count) { $stdio = $args2[$i+1]; $i++ } }
                    '^https?://' { $url = $args2[$i] }
                }
            }
            if (-not $stdio -and -not $url) { $url = $ResearchZoshoDefaultUrl }
            $rz = Get-ResearchZoshoCmd
            if (-not (Connect-ResearchZosho -Url $url -Token $token -Rz $rz -Stdio $stdio -Yes:$yes -NoRestart:$noRestart -NoWebhook:$noWebhook -WaitSeconds $waitSeconds)) { exit 1 }
        }
        "unlink" {
            $entry = [ordered]@{ id = $ResearchZoshoServiceId; name = "ResearchZosho"; transport = "http"; endpoint = ""; tier = "local"; enabled = $false }
            $f = Write-ResearcherService -Entry $entry -Disable $null
            $lines = if (Test-Path $ConfFile) { Get-Content $ConfFile | Where-Object { $_ -notmatch '^\s*WYRDSEKAI_LIBRARY_SERVICE\s*=' -and $_ -notmatch '^\s*WYRDSEKAI_LIBRARY_WEBHOOK_SECRET_' } } else { @() }
            Set-Content -Path $ConfFile -Value $lines -Encoding ASCII
            Write-Ok "ResearchZosho is no longer the library role (entry disabled in $f). Restart to apply: wyrd restart"
        }
        default {
            Write-Host "Usage: wyrd researcher <setup|install|link|status|gpu|update|unlink>"
            Write-Host "  setup [--yes] [--url U|--port N]   install ResearchZosho if needed, run its setup, connect this node (the wizard)"
            Write-Host "  install [--yes]                    install ResearchZosho only (its checked one-line installer)"
            Write-Host "  link [url] [--token T]             connect to a librarian that already runs (default $ResearchZoshoDefaultUrl)"
            Write-Host "  link --stdio ""<command>""           connect to one reached as a child process"
            Write-Host "  status                             what is installed, registered, and answering"
            Write-Host "  gpu                                where the library's model runs: the companions' brain (the default) or its own"
            Write-Host "  gpu <machine> [<model>] | shared [--yes]"
            Write-Host "                                     a model on another machine, or the brain again (choosing a card is Linux only)"
            Write-Host "  unlink                             stop using it as the library role"
            if ($sub -ne 'help') { exit 2 }
        }
    }
}

# `wyrd library reembed [study|status]` — every passage on the shelf that carries a vector gets it
# again from its own text, in the background. Parity with bin/wyrd do_library reembed. Returns the exit code.
function Invoke-LibraryReembed($coll) {
    if (-not $coll) { $coll = 'study' }
    if ($coll -notin @('study', 'status')) { Write-Err2 (_T 'library.reembed.usage'); return 64 }
    $token = Get-ApiToken
    if (-not $token) { Write-Err2 (_T 'soul.language.login'); return 1 }
    $api = Get-ApiBase
    $r = if ($coll -eq 'status') { Read-WyrdApi 'Get' "$api/api/library/reembed" $token }
         else { Read-WyrdApi 'Post' "$api/api/library/reembed?collection=$coll" $token }
    $code = [int]$r.Code
    if ($code -eq 0) { Write-Err2 (_T 'api.no_answer' $api); return 1 }
    switch ($code) {
        { $_ -in 401, 403 } { Write-Err2 (_T 'library.reembed.only_steward'); return 1 }
        409 { Write-Host (_T 'library.reembed.running') }
        202 { Write-Host (_T 'library.reembed.started' $coll) }
        200 { }
        default { Write-Err2 (_T 'api.answered' $code $r.Content); return 1 }
    }
    try { $d = $r.Content | ConvertFrom-Json } catch { Write-Host $r.Content; return 0 }
    $startedAt = [string](Get-JProp $d 'startedAt' '')
    $finishedAt = [string](Get-JProp $d 'finishedAt' '')
    $state = if (Get-JProp $d 'running' $false) { (_T 'library.reembed.state.running') } elseif ($finishedAt) { (_T 'library.reembed.state.finished') } else { (_T 'library.reembed.state.never') }
    $started = if ($startedAt) { (_T 'library.reembed.started_at' $startedAt.Substring(0, [Math]::Min(19, $startedAt.Length))) } else { '' }
    $finished = if ($finishedAt) { (_T 'library.reembed.finished_at' $finishedAt.Substring(0, [Math]::Min(19, $finishedAt.Length))) } else { '' }
    Write-Host (_T 'library.reembed.status' $state (Get-JProp $d 'done' 0) (Get-JProp $d 'collection' '-') $started $finished)
    $err = [string](Get-JProp $d 'error' '')
    if ($err) { Write-Host ("  error: " + $err) }
    return 0
}

function Invoke-Library {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "help" }
    $api = Get-ApiBase
    $subArgs = if ($Rest.Count -gt 1) { @($Rest[1..($Rest.Count-1)]) } else { @() }
    switch ($sub) {
        "reembed" {
            $rc = Invoke-LibraryReembed $(if ($subArgs.Count -ge 1) { $subArgs[0] } else { $null })
            if ($rc -ne 0) { exit $rc }
        }
        { $_ -in 'reader','readers' } {
            # Readers of the library door (LIBRARY_PROTOCOL.md, "Serving it"): a peer librarian speaks /v1 with a token this issues.
            $f = Join-Path $DataDir "library-readers.json"
            $op = if ($subArgs.Count -ge 1) { $subArgs[0] } else { "list" }
            $doc = @{ readers = @() }
            if (Test-Path $f) { try { $loaded = Get-Content $f -Raw | ConvertFrom-Json; if ($loaded.readers) { $doc = @{ readers = @($loaded.readers) } } } catch { } }
            switch ($op) {
                "list" {
                    if ($doc.readers.Count -eq 0) { Write-Host "no readers yet - wyrd library reader add <name> [--did did] [--write]" }
                    foreach ($r in $doc.readers) { Write-Host ("- {0} - {1} - {2}" -f $r.name, $(if ($r.did) { $r.did } else { "(no did)" }), $r.level) }
                }
                "add" {
                    $name = if ($subArgs.Count -ge 2) { $subArgs[1] } else { $null }
                    if (-not $name) { Write-Host "Usage: wyrd library reader add <name> [--did <did>] [--write]"; exit 1 }
                    $did = ""; $level = "read"
                    for ($i = 2; $i -lt $subArgs.Count; $i++) { if ($subArgs[$i] -eq '--did' -and ($i + 1) -lt $subArgs.Count) { $did = $subArgs[$i+1]; $i++ } elseif ($subArgs[$i] -eq '--write') { $level = "write" } }
                    $bytes = New-Object byte[] 32; [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
                    $tok = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
                    $sha = [System.Security.Cryptography.SHA256]::Create()
                    $hash = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($tok))) -replace '-', '').ToLower()
                    $kept = @($doc.readers | Where-Object { $_.name.ToLower() -ne $name.ToLower() })
                    $kept += [ordered]@{ name = $name; did = $did; level = $level; token_hash = $hash }
                    New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
                    (@{ readers = $kept } | ConvertTo-Json -Depth 4) | Set-Content -Path $f -Encoding ASCII
                    Write-Host "reader token for '$name' ($level) - shown once; only its hash is kept:"
                    Write-Host $tok
                    $ip = Get-WyrdLanIp; $port = if ($env:WYRDSEKAI_PORT) { $env:WYRDSEKAI_PORT } else { $RestPort }
                    Write-Host "  Give it to the librarian: researchzosho peer add <name> http://${ip}:${port} <token>"
                }
                "remove" {
                    $name = if ($subArgs.Count -ge 2) { $subArgs[1] } else { $null }
                    if (-not $name) { Write-Host "Usage: wyrd library reader remove <name>"; exit 1 }
                    $kept = @($doc.readers | Where-Object { $_.name.ToLower() -ne $name.ToLower() })
                    Write-Host $(if ($kept.Count -ne $doc.readers.Count) { "removed" } else { "no such reader" })
                    (@{ readers = $kept } | ConvertTo-Json -Depth 4) | Set-Content -Path $f -Encoding ASCII
                }
                default { Write-Host "Usage: wyrd library reader <list|add <name> [--did <did>] [--write]|remove <name>>"; exit 1 }
            }
        }
        "install" {
            $pack = if ($subArgs.Count -ge 1 -and $subArgs[0] -notlike '--*') { $subArgs[0] } else { $null }
            $url = $null
            for ($i = 0; $i -lt $subArgs.Count; $i++) {
                switch ($subArgs[$i]) {
                    "--from-dir" { if (($i + 1) -lt $subArgs.Count) { $url = "file:///" + ((Resolve-Path $subArgs[$i+1]).Path -replace '\\','/'); $i++ } }
                    "--url"      { if (($i + 1) -lt $subArgs.Count) { $url = $subArgs[$i+1]; $i++ } }
                }
            }
            if (-not $pack) { Write-Host "Usage: wyrd library install <pack-name> [--from-dir <path> | --url <url>]"; exit 1 }
            $payload = if ($url) { @{ pack = $pack; url = $url } } else { @{ pack = $pack } }
            try {
                $resp = Invoke-RestMethod -Method Post -Uri "$api/api/library/install" -ContentType 'application/json' -Body ($payload | ConvertTo-Json -Compress) -TimeoutSec 120
                Write-Host ($resp | ConvertTo-Json -Depth 6 -Compress)
            } catch { Write-Err2 "library install failed - is the node running at $api?"; exit 1 }
        }
        "ingest" {
            $dir = if ($subArgs.Count -ge 1 -and $subArgs[0] -notlike '--*') { $subArgs[0] } else { $null }
            $collection = ""
            $user = if ($env:WYRDSEKAI_USER) { $env:WYRDSEKAI_USER } else { $env:USERNAME }
            $ingestMode = "auto"
            for ($i = 1; $i -lt $subArgs.Count; $i++) {
                switch ($subArgs[$i]) {
                    "--collection" { if (($i + 1) -lt $subArgs.Count) { $collection = $subArgs[$i+1]; $i++ } }
                    "--user"       { if (($i + 1) -lt $subArgs.Count) { $user = $subArgs[$i+1]; $i++ } }
                    "--catalog"    { $ingestMode = "catalog" }
                    "--full-text"  { $ingestMode = "full" }
                }
            }
            if (-not $dir -or -not (Test-Path $dir -PathType Container)) {
                Write-Host "Usage: wyrd library ingest <directory> [--collection <name>] [--user <name>] [--catalog | --full-text]"
                Write-Host "  Indexes documents under <directory> (recursive) into the Study library:"
                Write-Host "  epub, pdf, docx, pptx, md, txt, csv, json, ... Calibre libraries default"
                Write-Host "  to --catalog (instant card catalog from metadata.db); --full-text extracts"
                Write-Host "  everything (resumable)."
                if ($dir) { Write-Err2 "not a directory: $dir" }
                exit 1
            }
            $absDir = (Resolve-Path $dir).Path
            if (-not $collection) { $collection = Split-Path $absDir -Leaf }
            $payload = @{ user = $user; path = $absDir; collection = $collection; mode = $ingestMode } | ConvertTo-Json -Compress
            try {
                $resp = Invoke-RestMethod -Method Post -Uri "$api/api/study/add" -ContentType 'application/json' -Body $payload -TimeoutSec 60
                Write-Host ($resp | ConvertTo-Json -Depth 6 -Compress)
            } catch { Write-Err2 "library ingest failed - is the node running at $api?"; exit 1 }
            Write-Info "Ingest accepted - indexing runs in the background (collection: $collection)."
            Write-Info "Check progress with: wyrd library status"
        }
        "available" {
            try { Invoke-RestMethod -Uri "$api/api/library/available" -TimeoutSec 20 | ConvertTo-Json -Depth 6 }
            catch { Write-Err2 "library request failed - is the node running at $api?"; exit 1 }
        }
        "status" {
            try { Invoke-RestMethod -Uri "$api/api/library/status" -TimeoutSec 20 | ConvertTo-Json -Depth 6 }
            catch { Write-Err2 "library request failed - is the node running at $api?"; exit 1 }
        }
        "compact" {
            $action = if ($subArgs.Count -ge 1) { $subArgs[0] } else { "help" }
            $collection = $null; $probes = $null
            for ($i = 1; $i -lt $subArgs.Count; $i++) {
                switch ($subArgs[$i]) {
                    "--collection" { if (($i + 1) -lt $subArgs.Count) { $collection = $subArgs[$i+1]; $i++ } }
                    "--probes"     { if (($i + 1) -lt $subArgs.Count) { $probes = $subArgs[$i+1]; $i++ } }
                }
            }
            $q = if ($collection) { "?collection=$([uri]::EscapeDataString($collection))" } else { "" }
            switch ($action) {
                { $_ -in @("snapshot","merge","prune","reembed") } {
                    try { Invoke-RestMethod -Method Post -Uri "$api/api/library/compact/$action$q" -Headers (Get-AdminHeaders) -TimeoutSec 300 | ConvertTo-Json -Depth 6 }
                    catch { Write-Err2 "library compact $action failed"; exit 1 }
                }
                "probe" {
                    if (-not $probes) { Write-Err2 "library compact probe needs --probes <path>"; exit 1 }
                    $sep = if ($q) { "&" } else { "?" }
                    try { Invoke-RestMethod -Method Post -Uri "$api/api/library/compact/probe$q${sep}probes_file=$([uri]::EscapeDataString($probes))" -Headers (Get-AdminHeaders) -TimeoutSec 300 | ConvertTo-Json -Depth 6 }
                    catch { Write-Err2 "library compact probe failed"; exit 1 }
                }
                default { Write-Host "Usage: wyrd library compact <snapshot|merge|prune|reembed|probe> --collection <name> [--probes <jsonl-path>]" }
            }
        }
        "freshness" {
            $action = if ($subArgs.Count -ge 1) { $subArgs[0] } else { "help" }
            switch ($action) {
                "enumerate" {
                    $limit = 500
                    for ($i = 1; $i -lt $subArgs.Count; $i++) {
                        if ($subArgs[$i] -eq "--limit" -and ($i + 1) -lt $subArgs.Count) { $limit = $subArgs[$i+1]; $i++ }
                    }
                    try { Invoke-RestMethod -Method Post -Uri "$api/api/library/freshness/enumerate?limit=$limit" -Headers (Get-AdminHeaders) -TimeoutSec 300 | ConvertTo-Json -Depth 6 }
                    catch { Write-Err2 "library freshness enumerate failed"; exit 1 }
                }
                "prune-ids" {
                    $ids = ""; $idsFile = ""
                    for ($i = 1; $i -lt $subArgs.Count; $i++) {
                        switch ($subArgs[$i]) {
                            "--ids"      { if (($i + 1) -lt $subArgs.Count) { $ids = $subArgs[$i+1]; $i++ } }
                            "--ids-file" { if (($i + 1) -lt $subArgs.Count) { $idsFile = $subArgs[$i+1]; $i++ } }
                        }
                    }
                    $idList = @()
                    if ($ids) { $idList += ($ids -split ',') }
                    if ($idsFile -and (Test-Path $idsFile)) { $idList += (Get-Content $idsFile) }
                    $idList = @($idList | ForEach-Object { ([string]$_).Trim().Trim('"') } | Where-Object { $_ })
                    if ($idList.Count -eq 0) { Write-Err2 "library freshness prune-ids needs --ids a,b,c or --ids-file <path>"; exit 1 }
                    $body = @{ ids = $idList } | ConvertTo-Json -Compress
                    try { Invoke-RestMethod -Method Post -Uri "$api/api/library/freshness/prune-ids" -ContentType 'application/json' -Headers (Get-AdminHeaders) -Body $body -TimeoutSec 300 | ConvertTo-Json -Depth 6 }
                    catch { Write-Err2 "library freshness prune-ids failed"; exit 1 }
                }
                default {
                    Write-Host "Usage: wyrd library freshness <enumerate|prune-ids>"
                    Write-Host "       enumerate [--limit N]"
                    Write-Host "       prune-ids --ids a,b,c | --ids-file <path>"
                }
            }
        }
        "bundle" {
            # Air-gap pack pre-downloader — pure Java CLI on the lib\cli classpath
            # (staged into the .msi by build-msi.ps1 as part of W9 full-peer).
            $rc = Invoke-WyrdJavaClassStream -Class "org.wyrdsekai.core.library.LibraryBundleCli" -JavaArgs $subArgs -LibSubdir "cli"
            if ($rc -ne 0) { exit $rc }
        }
        default {
            Write-Host "Usage: wyrd library <subcommand>"
            Write-Host "  install <pack-name> [--from-dir <path> | --url <url>]"
            Write-Host "  ingest <dir> [--collection <name>] [--user <name>] [--catalog | --full-text]"
            Write-Host "  available                       (registry packs)"
            Write-Host "  status                          (installed packs + chunk counts)"
            Write-Host "  bundle [--dest <dir>] [--packs <csv> | --langs <csv>]   (air-gap pre-download)"
            Write-Host "  reembed [study|status]          (every passage there that carries a vector gets it again)"
            Write-Host "  compact <snapshot|merge|prune|reembed|probe> ..."
            Write-Host "  freshness <enumerate|prune-ids> ..."
        }
    }
}

function Invoke-Federate {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "help" }
    $api = Get-ApiBase
    switch ($sub) {
        "propose" {
            $zone = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            if (-not $zone) { Write-Err2 (_T 'federate.propose.usage'); exit 1 }
            Write-Info (_T 'federate.propose.proposing' $zone)
            try { $d = Invoke-RestMethod -Method Post -Uri "$api/api/federation/propose/$zone" -TimeoutSec 20 }
            catch { Write-Err2 (_T 'federate.propose.failed' $api); exit 1 }
            Write-Host "  $(Get-JProp $d 'result' '(no result)')"
        }
        "accept" {
            $zone = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            if (-not $zone) { Write-Err2 (_T 'federate.accept.usage'); exit 1 }
            Write-Info (_T 'federate.accept.accepting' $zone)
            try { $d = Invoke-RestMethod -Method Post -Uri "$api/api/federation/accept/$zone" -TimeoutSec 20 }
            catch { Write-Err2 (_T 'federate.accept.failed'); exit 1 }
            Write-Host "  $(Get-JProp $d 'result' '(no result)')"
        }
        "revoke" {
            $zone = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
            if (-not $zone) { Write-Err2 (_T 'federate.revoke.usage'); exit 1 }
            Write-Info (_T 'federate.revoke.revoking' $zone)
            try { $d = Invoke-RestMethod -Method Post -Uri "$api/api/federation/revoke/$zone" -TimeoutSec 20 }
            catch { Write-Err2 (_T 'federate.revoke.failed'); exit 1 }
            Write-Host "  $(Get-JProp $d 'result' '(no result)')"
        }
        "status" {
            if ($Rest.Count -ge 2 -and $Rest[1] -eq '--mesh') {
                # F12: both-sides consensus matrix.
                try { $d = Invoke-RestMethod -Uri "$api/api/federation/mesh-status" -TimeoutSec 12 }
                catch { Write-Err2 (_T 'federate.status.mesh_failed'); exit 1 }
                if (-not $d) {
                    Write-Host "  Mesh status unavailable - the zone returned an empty response."
                    Write-Host "  Use 'wyrd federate status' for the single-zone view."
                    return
                }
                $entries = @(Get-JProp $d 'entries' @())
                Write-Host ("Federation mesh status (local zone: {0}, probed at {1})" -f (Get-JProp $d 'localZone' '?'), (Get-JProp $d 'probedAt' '?'))
                Write-Host ""
                if ($entries.Count -eq 0) { Write-Host "  No bilateral agreements recorded."; return }
                $sym = @{ agree = "+"; mismatch = "x"; unreachable = "?" }
                Write-Host ("  {0,-24} {1,-10} {2,-14} consensus" -f 'partner','local view','partner view')
                Write-Host ("  " + ("-" * 60))
                foreach ($e in $entries) {
                    $cons = [string](Get-JProp $e 'consensus' '?')
                    $s = if ($sym.ContainsKey($cons)) { $sym[$cons] } else { "." }
                    Write-Host ("  {0,-24} {1,-10} {2,-14} {3} {4}" -f (Get-JProp $e 'partnerZoneId' '?'), (Get-JProp $e 'localStatus' '?'), (Get-JProp $e 'partnerStatus' '?'), $s, $cons)
                }
                Write-Host ""
                $agree = Get-JProp $d 'agreeCount' 0
                $mismatch = Get-JProp $d 'mismatchCount' 0
                $unreach = Get-JProp $d 'unreachableCount' 0
                Write-Host "  $($entries.Count) partner(s); + $agree, x $mismatch, ? $unreach"
                if ([int]$mismatch -gt 0) {
                    Write-Host ""
                    Write-Host "  ! mismatch means the two sides disagree about the agreement state."
                    Write-Host "    Try: wyrd federate propose <partner>   (re-handshake; F6 reconciles)"
                }
                if ([int]$unreach -gt 0) {
                    Write-Host "  ! unreachable means the partner didn't reply within 3s."
                    Write-Host "    Check: relay is up; partner is reachable; partner runs F6+ code."
                }
                return
            }
            try { $d = Invoke-RestMethod -Uri "$api/api/federation/status" -TimeoutSec 12 }
            catch { Write-Err2 (_T 'federate.status.failed'); exit 1 }
            Write-Host (Get-JProp $d 'status' '(no status)')
        }
        "list" {
            try { $d = Invoke-RestMethod -Uri "$api/api/federation/agreements" -TimeoutSec 12 }
            catch { Write-Err2 (_T 'federate.list.failed'); exit 1 }
            $agreements = @(Get-JProp $d 'agreements' @())
            if ($agreements.Count -eq 0) { Write-Host "  (no agreements)"; return }
            Write-Host "  $($agreements.Count) agreement(s) for zone '$(Get-JProp $d 'localZone' '?')':"
            foreach ($a in $agreements) {
                $remote = Get-JProp $a 'remoteZone' (Get-JProp $a 'remoteZoneId' '?')
                Write-Host ("    - {0,-20} {1,-10} {2}" -f $remote, (Get-JProp $a 'status' '?'), (Get-JProp $a 'trustLevel' ''))
            }
        }
        "code" {
            # Steward-side: show the pending pair code (a new node is waiting).
            try { $d = Invoke-RestMethod -Uri "$api/api/pair/code" -TimeoutSec 10 }
            catch { Write-Err2 (_T 'federate.code.none_pending'); exit 1 }
            Write-Host ("  code: {0}    expires-at: {1}" -f (Get-JProp $d 'code' '?'), (Get-JProp $d 'expiresAt' '?'))
            $fp = Get-JProp $d 'home_ca_fp'
            if ($fp) { Write-Host "  certificate fingerprint (the new machine checks it): $fp" }
        }
        "household-key" {
            $action = if ($Rest.Count -ge 2) { $Rest[1] } else { "show" }
            switch ($action) {
                { $_ -in @("show","get") } {
                    try { $d = Invoke-RestMethod -Uri "$api/api/pair/household-key" -TimeoutSec 10 }
                    catch { Write-Err2 (_T 'federate.household_key.no_active'); exit 1 }
                    Write-Host "  key: $(Get-JProp $d 'join_key' (Get-JProp $d 'key' '?'))"
                    Write-Host "  created: $(Get-JProp $d 'createdAt' '?')"
                }
                { $_ -in @("generate","new") } {
                    try { $d = Invoke-RestMethod -Method Post -Uri "$api/api/pair/household-key/generate" -TimeoutSec 10 }
                    catch { Write-Err2 (_T 'federate.household_key.generate_failed'); exit 1 }
                    Write-Host "  new key: $(Get-JProp $d 'join_key' (Get-JProp $d 'key' '?'))"
                    Write-Host "  Share with new nodes via: wyrd join <host> --household-key <key>"
                }
                default { Write-Err2 (_T 'federate.household_key.usage'); exit 1 }
            }
        }
        "join" {
            # --lan discover | --request HOST[:PORT] [--name N] [--household-key K]
            # | direct --relay-url URL --user HH --token TOKEN. The request flow
            # rides the same /api/pair/* endpoints phone clients use.
            $joinMode = ""; $rurl = ""; $ruser = ""; $rtoken = ""; $reqHost = ""; $reqName = ""; $hhKey = ""; $caFp = ""
            for ($i = 1; $i -lt $Rest.Count; $i++) {
                switch ($Rest[$i]) {
                    "--lan"           { $joinMode = "lan" }
                    "--request"       { $joinMode = "request"; if (($i + 1) -lt $Rest.Count) { $reqHost = $Rest[$i+1]; $i++ } }
                    "--name"          { if (($i + 1) -lt $Rest.Count) { $reqName = $Rest[$i+1]; $i++ } }
                    "--household-key" { if (($i + 1) -lt $Rest.Count) { $hhKey = $Rest[$i+1]; $i++ } }
                    "--ca-fp"         { if (($i + 1) -lt $Rest.Count) { $caFp = $Rest[$i+1]; $i++ } }
                    "--relay-url"     { if (($i + 1) -lt $Rest.Count) { $rurl = $Rest[$i+1]; $i++ } }
                    "--user"          { if (($i + 1) -lt $Rest.Count) { $ruser = $Rest[$i+1]; $i++ } }
                    "--token"         { if (($i + 1) -lt $Rest.Count) { $rtoken = $Rest[$i+1]; $i++ } }
                    default           { Write-Err2 (_T 'federate.join.unknown_arg' $Rest[$i]); exit 1 }
                }
            }
            if ($joinMode -eq "lan") {
                Write-Info (_T 'federate.join.lan.browsing')
                Invoke-Discover
                Write-Host ""
                Write-Info (_T 'federate.join.lan.hint_header')
                Write-Host (_T 'federate.join.lan.hint_request_code')
                Write-Host (_T 'federate.join.lan.hint_request_key')
                return
            }
            if ($joinMode -eq "request") {
                if (-not $reqHost) { Write-Err2 (_T 'federate.join.request.needs_host'); exit 1 }
# The hub answers the network over HTTPS only ( W2), its CA pinned:
                # from the join key (<key>.<fingerprint>) or --ca-fp; the pairing-code path needs --ca-fp
                # (shown by `wyrd federate code` on the hub).
                $pairHost = $reqHost
                if ($pairHost -notmatch ':') { $pairHost = "${pairHost}:7443" }
                $pairUrl = "https://$pairHost"
                if ($hhKey -match '^(.+)\.([0-9a-fA-F]{64})$') { $hhKey = $Matches[1]; if (-not $caFp) { $caFp = $Matches[2] } }
                if (-not $caFp) { Write-Err2 (_T 'federate.join.request.needs_ca_fp'); exit 1 }
                $nm = if ($reqName) { $reqName } else { $env:COMPUTERNAME.ToLower() }
                $result = $null
                if ($hhKey) {
                    Write-Info (_T 'federate.join.request.with_key' $reqHost)
                    $body = @{ deviceName = $nm; deviceType = "node"; key = $hhKey } | ConvertTo-Json -Compress
                    try { $result = Invoke-PinnedHubPost -Uri "$pairUrl/api/pair/key" -Body $body -Fingerprint $caFp }
                    catch { Write-Err2 (_T 'federate.join.request.key_failed'); exit 1 }
                } else {
                    Write-Info (_T 'federate.join.request.requesting_code' $reqHost)
                    $body = @{ deviceName = $nm; deviceType = "node" } | ConvertTo-Json -Compress
                    try { $reqResp = Invoke-PinnedHubPost -Uri "$pairUrl/api/pair/request" -Body $body -Fingerprint $caFp }
                    catch { Write-Err2 (_T 'federate.join.request.host_unreachable'); exit 1 }
                    $cid = [string](Get-JProp $reqResp 'challengeId')
                    if (-not $cid) { Write-Err2 (_T 'federate.join.request.no_challenge' ($reqResp | ConvertTo-Json -Compress -Depth 4)); exit 1 }
                    Write-Info (_T 'federate.join.request.challenge_issued')
                    Write-Info (_T 'federate.join.request.ask_admin')
                    $code = Read-Host (_T 'federate.join.request.code_prompt')
                    if (-not $code) { Write-Err2 (_T 'federate.join.request.no_code'); exit 1 }
                    $body = @{ challengeId = $cid; code = $code } | ConvertTo-Json -Compress
                    try { $result = Invoke-PinnedHubPost -Uri "$pairUrl/api/pair/verify" -Body $body -Fingerprint $caFp }
                    catch { Write-Err2 (_T 'federate.join.request.verify_failed'); exit 1 }
                }
                $rurl = [string](Get-JProp $result 'relayUrl' '')
                $ruser = [string](Get-JProp $result 'householdId' '')
                $rtoken = [string](Get-JProp $result 'relayToken' (Get-JProp $result 'token' ''))
                if (-not $rurl -or -not $rtoken) {
                    Write-Err2 (_T 'federate.join.request.no_creds' ($result | ConvertTo-Json -Compress -Depth 4))
                    exit 1
                }
                Write-Info (_T 'federate.join.paired')
                # fall through to the direct-config profile write below
            }
            if (-not $rurl -or -not $ruser -or -not $rtoken) {
                Write-Err2 (_T 'federate.join.usage_lan')
                Write-Err2 (_T 'federate.join.usage_direct')
                exit 1
            }
            # Replace-or-append the [relay] section in profile.toml (idempotent —
            # re-running join with new creds updates in place).
            New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
            $profilePath = Join-Path $DataDir "profile.toml"
            $content = ""
            if (Test-Path $profilePath) {
                $raw = Get-Content $profilePath -Raw -ErrorAction SilentlyContinue
                if ($raw) { $content = $raw }
            }
            $content = [regex]::Replace($content, '(?ms)^#?\s*\[relay\].*?(?=^\[|\Z)', '')
            $relayBlock = "[relay]`nurl = `"$rurl`"`nuser = `"$ruser`"`ntoken = `"$rtoken`""
            Set-Content -Path $profilePath -Value ($content.TrimEnd() + "`n`n" + $relayBlock + "`n") -Encoding ASCII
            Write-Info (_T 'federate.join.wrote_relay' $profilePath)
            Write-Info (_T 'federate.join.restart_hint')
        }
        default {
            Write-Host (_T 'federate.help.usage')
            Write-Host ""
            Write-Host (_T 'federate.help.tagline')
            Write-Host ""
            Write-Host (_T 'federate.help.commands_label')
            Write-Host (_T 'federate.help.cmd_join_lan')
            Write-Host (_T 'federate.help.cmd_join_request_code')
            Write-Host (_T 'federate.help.cmd_join_request_key')
            Write-Host (_T 'federate.help.cmd_join_direct')
            Write-Host (_T 'federate.help.cmd_code')
            Write-Host (_T 'federate.help.cmd_household_key')
            Write-Host (_T 'federate.help.cmd_propose')
            Write-Host (_T 'federate.help.cmd_accept')
            Write-Host (_T 'federate.help.cmd_revoke')
            Write-Host (_T 'federate.help.cmd_status')
            Write-Host (_T 'federate.help.cmd_list')
            Write-Host ""
            Write-Host (_T 'federate.help.env_label')
            Write-Host (_T 'federate.help.env_api_url')
            Write-Host ""
            Write-Host (_T 'federate.help.normal_flow')
        }
    }
}

function Invoke-ZoneCmd {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "help" }
    $target = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
    $api = Get-ApiBase
    switch ($sub) {
        "federate" {
            if (-not $target) { Write-Host (_T 'zone.usage_federate'); exit 1 }
            Write-Info (_T 'zone.proposing' $target)
            try {
                $d = Invoke-RestMethod -Method Post -Uri "$api/api/federation/propose/$target" -TimeoutSec 20
                Write-Host (Get-JProp $d 'result' 'unknown')
            } catch { Write-Host (_T 'zone.failed_between') }
        }
        "accept" {
            if (-not $target) { Write-Host (_T 'zone.usage_accept'); exit 1 }
            Write-Info (_T 'zone.accepting' $target)
            try {
                $d = Invoke-RestMethod -Method Post -Uri "$api/api/federation/accept/$target" -TimeoutSec 20
                Write-Host (Get-JProp $d 'result' 'unknown')
            } catch { Write-Host (_T 'zone.failed_between') }
        }
        "revoke" {
            if (-not $target) { Write-Host (_T 'zone.usage_revoke'); exit 1 }
            Write-Info (_T 'zone.revoking' $target)
            try { Invoke-RestMethod -Method Post -Uri "$api/api/federation/revoke/$target" -TimeoutSec 20 | Out-Null }
            catch { Write-Host (_T 'zone.failed_between') }
        }
        "status" {
            try {
                $d = Invoke-RestMethod -Uri "$api/api/federation/status" -TimeoutSec 12
                Write-Host (Get-JProp $d 'status' 'unknown')
            } catch { Write-Host (_T 'zone.status_unavailable') }
        }
        default {
            Write-Host (_T 'zone.help_title')
            Write-Host ""
            Write-Host (_T 'zone.help_commands')
            Write-Host (_T 'zone.help_federate')
            Write-Host (_T 'zone.help_accept')
            Write-Host (_T 'zone.help_revoke')
            Write-Host (_T 'zone.help_status')
        }
    }
}

function Invoke-Login {
    $user = if ($Rest.Count -ge 1) { $Rest[0] } else { $null }
    $pass = if ($Rest.Count -ge 2) { $Rest[1] } else { $null }
    if (-not $user) { $user = Read-Host (_T 'login.username_prompt') }
    if (-not $pass) {
        $sec = Read-Host (_T 'login.password_prompt') -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { $pass = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
    if (-not $user -or -not $pass) { Write-Err2 (_T 'login.username_password_required'); exit 1 }
    $body = @{ username = $user; password = $pass } | ConvertTo-Json -Compress
    try {
        $resp = Invoke-RestMethod -Method Post -Uri "$(Get-ApiBase)/api/auth/login" -ContentType 'application/json' -Body $body -TimeoutSec 15
    } catch { Write-Err2 (_T 'login.failed'); exit 1 }
    $tok = [string](Get-JProp $resp 'token' '')
    $role = [string](Get-JProp $resp 'role' '')
    if (-not $tok) { Write-Err2 (_T 'login.no_token_in_response' ($resp | ConvertTo-Json -Compress -Depth 4)); exit 1 }
    New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
    $f = Join-Path $DataDir "session.token"
    Set-Content -Path $f -Value $tok -Encoding ASCII -NoNewline
    Write-Info (_T 'login.success' $user $role)
    Write-Host (_T 'login.token_stored_at' $f)
    Write-Host (_T 'login.hint_logout')
}

function Invoke-Logout {
    $f = Join-Path $DataDir "session.token"
    if (Test-Path $f) {
        Remove-Item $f -Force
        Write-Info (_T 'logout.cleared' $f)
    } else {
        Write-Info (_T 'logout.no_session')
    }
}

function Invoke-Uninstall {
    Write-Warn2 (_T 'uninstall.warning')
    $removeData = Read-Host (_T 'uninstall.prompt_remove_data')

    # Best-effort relay deregister first (parity with bin/wyrd) — NEVER blocks
    # the uninstall if the relay is unreachable.
    $conf = Get-Conf
    if ($conf.Contains('WYRDSEKAI_RELAY_URL') -or ($conf.Contains('WYRDSEKAI_RELAY_ENABLED') -and $conf['WYRDSEKAI_RELAY_ENABLED'] -eq 'true')) {
        Write-Info "Deregistering from relay before uninstall (best-effort)..."
        try { Invoke-WyrdJavaClass -Class "org.wyrdsekai.server.RelayNkeyAdminMain" -JavaArgs @("deregister") | Out-Null }
        catch { Write-Warn2 "Relay deregister skipped (unreachable or not configured) - continuing uninstall." }
    }

    Invoke-Stop

    if ($removeData -match '^[Yy]') {
        Remove-Item $DataDir -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path $DataDir) { Write-Warn2 (_T 'uninstall.wipe_incomplete' $DataDir) }
        else { Write-Info (_T 'uninstall.data_removed' $DataDir) }
    }

    # Remove the login-autostart Run key, then hand the payload removal to the
    # MSI engine (the .msi's uninstall entry is the single source of truth for
    # what was installed). Needs elevation; msiexec triggers UAC itself.
    Remove-ItemProperty -Path "HKLM:\Software\Microsoft\Windows\CurrentVersion\Run" -Name "Wyrdsekai" -ErrorAction SilentlyContinue
    $product = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*" -ErrorAction SilentlyContinue |
        Where-Object { (Get-JProp $_ 'DisplayName') -eq 'Wyrdsekai' } | Select-Object -First 1
    if ($product) {
        Write-Info "Launching MSI uninstall ($($product.PSChildName))..."
        Start-Process msiexec.exe -ArgumentList @("/x", $product.PSChildName, "/qb") -Wait
    } else {
        Write-Warn2 "MSI product entry not found - remove 'Wyrdsekai' via Settings > Apps (or msiexec /x <msi>)."
    }
    Write-Info (_T 'uninstall.done')
}

function Invoke-Purge {
    # Windows analog of the .deb nuke-and-pave: stop everything, wipe the data
    # dir, then reinstall from WYRDSEKAI_MSI if set. Non-interactive with -y.
    $yes = ($Rest -contains '-y') -or ($Rest -contains '--yes')
    if (-not $yes) {
        Write-Warn2 "This will STOP the node and WIPE $DataDir (and reinstall if WYRDSEKAI_MSI points at an .msi)."
        $ans = Read-Host (_T 'purge.prompt_proceed')
        if ($ans -notmatch '^[Yy]') { Write-Host "Cancelled."; return }
    }
    Invoke-Stop
    Remove-Item $DataDir -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path $DataDir) { Write-Warn2 "Some files under $DataDir could not be removed (still in use?) - close processes and retry." }
    else { Write-Info "Data dir wiped: $DataDir" }
    $msi = $env:WYRDSEKAI_MSI
    if ($msi -and (Test-Path $msi)) {
        Write-Info "Reinstalling from $msi..."
        Start-Process msiexec.exe -ArgumentList @("/i", "`"$msi`"", "/qb") -Wait
        Write-Info "Reinstalled. Next: wyrd setup, then wyrd start"
    } else {
        Write-Info "State wiped. Reinstall by running the .msi again (or set WYRDSEKAI_MSI=<path> before 'wyrd purge')."
    }
}

# ── Recovery Seed — parity with bin/wyrd do_seed ─────
# `wyrd seed generate [<companion>] [--out <file>] | verify <file> | restore <file>`.
# Steward only: the server checks (a steward session, or this node's operator token
# from the machine itself). The passphrase is read without echo, sent only in the
# request body, and never written to disk or log.
function Get-SeedToken {
    $t = Get-SessionToken
    if ($t) { return $t }
    $op = Join-Path $DataDir "operator.token"
    if (Test-Path $op) {
        $v = Get-Content $op -Raw -ErrorAction SilentlyContinue
        if ($v) { return $v.Trim() }
    }
    return $null
}

function Read-SeedPassphrase([bool]$Confirm) {
    if ([Console]::IsInputRedirected) { return [Console]::In.ReadLine() }
    $plain = {
        param($secure)
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
    $p1 = & $plain (Read-Host -AsSecureString -Prompt ((_T 'seed.passphrase_prompt').TrimEnd().TrimEnd(':')))
    if ($Confirm) {
        $p2 = & $plain (Read-Host -AsSecureString -Prompt ((_T 'seed.passphrase_again').TrimEnd().TrimEnd(':')))
        if ($p1 -ne $p2) { Write-Err2 (_T 'seed.passphrase_mismatch'); return $null }
    }
    return $p1
}

function Send-SeedRequest([string]$Sub, [string]$Token, [string]$Json) {
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$(Get-ApiBase)/api/seed/$Sub" `
            -Headers @{ Authorization = "Bearer $Token" } -ContentType 'application/json' `
            -Body $Json -TimeoutSec 120
        return @{ Code = [int]$r.StatusCode; Text = [string]$r.Content }
    } catch {
        $resp = $_.Exception.Response
        if ($null -eq $resp) { return @{ Code = 0; Text = '' } }
        $text = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { '' }
        return @{ Code = [int]$resp.StatusCode; Text = $text }
    }
}

function Write-SeedRefusal([int]$Code, [string]$Text) {
    if ($Code -eq 0) { Write-Err2 (_T 'seed.no_server' (Get-ApiBase)); return }
    $d = $null
    try { $d = $Text | ConvertFrom-Json } catch { $d = $null }
    $error_ = if ($d -and $d.PSObject.Properties['error']) { [string]$d.error } else { '' }
    if (($Code -eq 401 -or $Code -eq 403) -and $error_ -ne 'insecure_channel') { Write-Err2 (_T 'seed.err.forbidden'); return }
    $names = if ($d -and $d.PSObject.Properties['names']) { (@($d.names) -join ', ') } else { '' }
    $said = if ($error_) { _T "seed.err.$error_" $names } else { "seed.err." }
    if ($said -eq "seed.err.$error_") {
        $msg = if ($d -and $d.PSObject.Properties['message']) { [string]$d.message } else { "HTTP $Code" }
        $said = _T 'seed.err.other' $msg
    }
    Write-Err2 $said
}

function Invoke-Seed {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "help" }
    if ($sub -notin @('generate', 'verify', 'restore')) {
        Write-Host (_T 'seed.help.title'); Write-Host ""
        Write-Host (_T 'seed.help.generate'); Write-Host (_T 'seed.help.verify'); Write-Host (_T 'seed.help.restore')
        if ($sub -eq 'help') { return 0 } else { return 64 }
    }
    $who = ''; $out = ''; $file = ''
    for ($i = 1; $i -lt $Rest.Count; $i++) {
        if ($Rest[$i] -in @('--out', '-o')) { if ($i + 1 -lt $Rest.Count) { $out = $Rest[$i + 1] }; $i++; continue }
        if ($sub -eq 'generate') { if (-not $who) { $who = $Rest[$i] } } elseif (-not $file) { $file = $Rest[$i] }
    }
    if ($sub -ne 'generate') {
        if (-not $file) { Write-Host (_T "seed.help.$sub"); return 64 }
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { Write-Err2 (_T 'seed.file_missing' $file); return 1 }
    }
    $token = Get-SeedToken
    if (-not $token) { Write-Err2 (_T 'seed.no_token'); return 1 }
    $pass = Read-SeedPassphrase ($sub -eq 'generate')
    if ($null -eq $pass) { return 1 }
    $body = if ($sub -eq 'generate') { [ordered]@{ companion = $who; passphrase = $pass } }
            else { [ordered]@{ file = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $file).Path)); passphrase = $pass } }
    $json = $body | ConvertTo-Json -Compress
    $pass = $null; $body = $null
    $r = Send-SeedRequest $sub $token $json
    $json = $null
    if ($r.Code -ne 200) { Write-SeedRefusal $r.Code $r.Text; return 1 }
    $d = $r.Text | ConvertFrom-Json
    switch ($sub) {
        'generate' {
            if (-not $out) {
                $homeDir = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
                $out = Join-Path $homeDir ("{0}-recovery-seed-{1}.wsrs" -f $d.entityId, (Get-Date -Format 'yyyyMMdd'))
            }
            # .NET resolves a relative path against its own current directory, not the shell's.
            $out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($out)
            if (Test-Path -LiteralPath $out) { Write-Err2 (_T 'seed.out_exists' $out); return 1 }
            $bytes = [Convert]::FromBase64String([string]$d.file)
            $fs = [IO.File]::Open($out, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
            try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
            Write-Ok (_T 'seed.made' $d.name $out)
            if ($d.localCopy) { Write-Host ("  " + (_T 'seed.local_copy' $d.localCopy)) }
            if (-not $d.carriesKey) { Write-Warn2 (_T 'seed.no_key_warn' $d.name) }
            Write-Host ""
            Write-Host ("  " + (_T 'seed.keep_offsite'))
            Write-Host ("  " + (_T 'seed.keep_passphrase'))
        }
        'verify' {
            $key = if ($d.carriesKey) { _T 'seed.key_included' } else { _T 'seed.key_missing' }
            $made = if ($d.createdAt -is [datetime]) { $d.createdAt.ToUniversalTime().ToString('yyyy-MM-dd') } else { ([string]$d.createdAt).Substring(0, 10) }
            Write-Ok (_T 'seed.verified' $d.name $made ([string]$d.bonds) $key)
            if ($d.hereAlready) { Write-Host ("  " + (_T 'seed.verified_here' $d.name)) }
        }
        'restore' {
            Write-Ok (_T 'seed.restored' $d.name)
            if (-not $d.carriesKey) { Write-Warn2 (_T 'seed.no_key_warn' $d.name) }
        }
    }
    return 0
}

# ── wyrd phone invite — parity with bin/wyrd do_phone ─────────────────────────
# The relay mints the invite through RelayNkeyAdminMain phone-invite, the same class
# the Linux/macOS launcher runs. That class also stamps this node's zone id and tunnel
# key (zk) into it and refuses a zone-less invite (exit 3). This draws the QR with the
# bundled Java, since Windows has no python3 by default.
# Runs the relay's phone-invite; returns @{ Rc; Lines } (stdout lines, stderr to the console).
function Get-PhoneInviteOutput([string[]]$JavaArgs) {
    $res = @(Invoke-WyrdJavaClass -Class "org.wyrdsekai.server.RelayNkeyAdminMain" -JavaArgs $JavaArgs)
    $rc = if ($res.Count -gt 0) { $res[-1] } else { 1 }
    $lines = if ($res.Count -gt 1) { @($res[0..($res.Count - 2)] | ForEach-Object { "$_" }) } else { @() }
    return @{ Rc = $rc; Lines = $lines }
}

function Show-InviteQr([string]$Url) {
    $prev = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        $rc = Invoke-WyrdJavaClassStream -Class "org.wyrdsekai.server.QrPrintMain" -JavaArgs @($Url)
        return ($rc -eq 0)
    } catch { return $false }
    finally { [Console]::OutputEncoding = $prev }
}

function Invoke-Phone {
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "help" }
    if ($sub -ne 'invite') {
        Write-Host (_T 'phone.help.title'); Write-Host ""
        Write-Host (_T 'phone.help.cmd_invite'); Write-Host (_T 'phone.help.flag_relay'); Write-Host (_T 'phone.help.flag_fingerprint')
        return 0
    }
    $fwd = @('phone-invite')
    for ($i = 1; $i -lt $Rest.Count; $i++) {
        $v = if ($i + 1 -lt $Rest.Count) { $Rest[$i + 1] } else { '' }
        switch ($Rest[$i]) {
            '--relay'       { $fwd += @('--registration-url', $v); $i++ }
            '--fingerprint' { $fwd += @('--fingerprint', $v); $i++ }
        }
    }
    $r = Get-PhoneInviteOutput $fwd
    if ($r.Rc -eq 3) { Write-Err2 (_T 'phone.invite.no_zone'); return 1 }
    if ($r.Rc -ne 0) { Write-Err2 (_T 'phone.invite.failed'); return 1 }
    $jsonLine = @($r.Lines | Where-Object { "$_".StartsWith('{') }) | Select-Object -First 1
    $url = ''
    if ($jsonLine) { try { $url = [string](($jsonLine | ConvertFrom-Json).invite_url) } catch { $url = '' } }
    if (-not $url) { Write-Err2 (_T 'phone.invite.no_url'); $r.Lines | ForEach-Object { Write-Host $_ }; return 1 }
    Write-Host ""
    Write-Info (_T 'phone.invite.scan')
    Write-Host ""
    if (-not (Show-InviteQr $url)) { Write-Warn2 (_T 'phone.invite.no_qr_tool') }
    Write-Host ""
    Write-Host "  $url"
    Write-Host ""
    Write-Host (_T 'phone.invite.paste_hint')
    return 0
}

# Commands that are Linux/macOS-only by nature (systemd/docker/launchd, or not
# yet ported). Honest stubs: say so, point at the working alternative, exit 3.
function Resolve-HermodConfig {
    $conf = Get-Conf
    $url = if ($env:WYRDSEKAI_HERMOD_URL) { $env:WYRDSEKAI_HERMOD_URL }
           elseif ($conf.Contains('WYRDSEKAI_HERMOD_URL')) { $conf['WYRDSEKAI_HERMOD_URL'] }
           else { "http://127.0.0.1:4220" }
    $url = $url.TrimEnd('/')
    if ($url.EndsWith('/v1')) { $url = $url.Substring(0, $url.Length - 3) }
    $key = if ($env:WYRDSEKAI_HERMOD_KEY) { $env:WYRDSEKAI_HERMOD_KEY.Trim() }
           elseif ($conf.Contains('WYRDSEKAI_HERMOD_KEY')) { $conf['WYRDSEKAI_HERMOD_KEY'].Trim() }
           else { "" }
    if (-not $key) {
        $kf = if ($env:WYRDSEKAI_HERMOD_KEY_FILE) { $env:WYRDSEKAI_HERMOD_KEY_FILE }
              elseif ($conf.Contains('WYRDSEKAI_HERMOD_KEY_FILE')) { $conf['WYRDSEKAI_HERMOD_KEY_FILE'] }
              else { Join-Path $DataDir "hermod.key" }
        if ($kf -and (Test-Path $kf)) {
            $rawKey = Get-Content -Path $kf -Raw -ErrorAction SilentlyContinue
            if ($rawKey -match '\b(hermod-[A-Za-z0-9_-]+)\b') { $key = $Matches[1] }
            elseif ($rawKey) {
                $first = ($rawKey -split "`r?`n") | Where-Object { $_.Trim() -ne "" } | Select-Object -First 1
                if ($first) { $key = $first.Trim() }
            }
        }
    }
    return @{ Url = $url; Key = $key }
}

function Invoke-DoctorHermod {
    $cfg = Resolve-HermodConfig
    if (-not $cfg.Key) { return }
    try {
        $headers = @{ Authorization = "Bearer $($cfg.Key)"; Accept = "application/json" }
        $r = Invoke-RestMethod -Uri "$($cfg.Url)/v1/models" -Headers $headers -TimeoutSec 3
        $count = if ($r.data) { @($r.data).Count } else { 0 }
        Write-Host ("  hermod       : reachable at {0} ({1} model(s) advertised)" -f $cfg.Url, $count)
    } catch {
        Write-Warn2 ("hermod       : unreachable or refused at {0} ({1})" -f $cfg.Url, $_.Exception.Message)
    }
}

function Invoke-Hermod {
    $sub = if ($Rest.Count -ge 1) { $Rest[0].ToLower() } else { "help" }
    if ($sub -in @("help", "-h", "--help")) {
        Write-Host "Usage: wyrd hermod <setup|status|grants|models|proposals>"
        Write-Host "  setup      register Wyrdsekai as a Hermod Program and save its key (--name, --url, --house)"
        Write-Host "  status     show Program identity, reachability, and Hermod house status"
        Write-Host "  grants     list what this house currently allows Wyrdsekai to do (/v1/house/can)"
        Write-Host "  models     list models advertised by the Hermod house pool (/v1/models)"
        Write-Host "  proposals  list Wyrdsekai's open Hermod proposals (/v1/house/proposed)"
        Write-Host ""
        Write-Host "Configure a Program key via The Safe (hermod.program.key), WYRDSEKAI_HERMOD_KEY,"
        Write-Host "WYRDSEKAI_HERMOD_KEY_FILE, or $DataDir\hermod.key."
        return
    }
    if ($sub -eq "setup") {
        $hName = "wyrdsekai"
        $hUrl = if ($env:WYRDSEKAI_HERMOD_URL) { $env:WYRDSEKAI_HERMOD_URL.TrimEnd("/") } else { "http://127.0.0.1:4220" }
        $hHouse = $false
        $hFromHouseAccount = $false
        $hAccount = ""
        $hRotate = $false
        $i = 1
        while ($i -lt $Rest.Count) {
            $arg = $Rest[$i]
            if ($arg -eq "--name" -and ($i + 1) -lt $Rest.Count) { $hName = $Rest[$i + 1]; $i += 2 }
            elseif ($arg -like "--name=*") { $hName = $arg.Substring(7); $i++ }
            elseif ($arg -eq "--url" -and ($i + 1) -lt $Rest.Count) { $hUrl = $Rest[$i + 1].TrimEnd("/"); $i += 2 }
            elseif ($arg -like "--url=*") { $hUrl = $arg.Substring(6).TrimEnd("/"); $i++ }
            elseif ($arg -eq "--house") { $hHouse = $true; $i++ }
            elseif ($arg -eq "--account" -and ($i + 1) -lt $Rest.Count) { $hAccount = $Rest[$i + 1]; $i += 2 }
            elseif ($arg -like "--account=*") { $hAccount = $arg.Substring(10); $i++ }
            elseif ($arg -eq "--from-house-account") { $hFromHouseAccount = $true; $i++ }
            elseif ($arg -eq "--person") { $hHouse = $false; $i++ }
            elseif ($arg -eq "--rotate") { $hRotate = $true; $i++ }
            elseif ($arg -in @("-h", "--help")) {
                Write-Host "Usage: wyrd hermod setup [--name wyrdsekai] [--url http://127.0.0.1:4220] [--house [--account <user>]] [--from-house-account] [--rotate]"
                Write-Host "  Default: registers a personal Hermod Program ('hermod program add <name>') and mints"
                Write-Host "           its key ('hermod program key <name>') into $DataDir\hermod.key."
                Write-Host "  --house  registers a Program of the House ('hermod program add <name> --house');"
                Write-Host "           then run 'wyrd hermod setup --from-house-account' as that service account."
                Write-Host "  --rotate mint a fresh key even if $DataDir\hermod.key already exists."
                return
            } else {
                Write-Err2 "Unknown option: $arg"
                exit 2
            }
        }
        if (-not (Get-Command hermod -ErrorAction SilentlyContinue)) {
            Write-Err2 "The 'hermod' CLI was not found on PATH."
            Write-Host "Install Hermod 0.4.0 first (https://github.com/Wyrdsekai/hermod), then re-run 'wyrd hermod setup'."
            exit 1
        }
        if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
        $keyFile = if ($env:WYRDSEKAI_HERMOD_KEY_FILE) { $env:WYRDSEKAI_HERMOD_KEY_FILE } else { Join-Path $DataDir "hermod.key" }
        if ($hHouse -and -not $hFromHouseAccount) {
            Write-Info "Registering '$hName' as a Program of the House (--house)..."
            if ($hAccount) { & hermod program add $hName --house --account $hAccount }
            else { & hermod program add $hName --house }
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
            $svcAcct = if ($hAccount) { $hAccount } else { $hName }
            Write-Host ""
            Write-Host "Next steps:"
            Write-Host "  1. As the '$svcAcct' service account, mint and save the key:"
            Write-Host "       wyrd hermod setup --from-house-account"
            Write-Host "  2. Grant access in Hermod:"
            Write-Host "       hermod allow $hName models"
            Write-Host "       hermod allow everyone program:$hName"
            Write-Host "  3. Restart Wyrdsekai: wyrd restart"
            return
        }
        $key = ""
        if ((Test-Path $keyFile) -and -not $hRotate) {
            $existingRaw = (Get-Content -Path $keyFile -Raw -ErrorAction SilentlyContinue)
            if ($existingRaw -match '\b(hermod-[A-Za-z0-9_-]+)\b') { $key = $Matches[1] }
            elseif ($existingRaw) { $key = $existingRaw.Trim() }
            Write-Info "Using existing Hermod key in $keyFile (pass --rotate to mint a new one)."
        } else {
            $rawOut = ""
            if ($hFromHouseAccount) {
                Write-Info "Minting Program-of-the-House key from this account ('hermod program key')..."
                $rawOut = (& hermod program key | Out-String)
                if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
            } else {
                & hermod can $hName *> $null
                if ($LASTEXITCODE -ne 0) {
                    Write-Info "Registering personal Hermod Program '$hName'..."
                    & hermod program add $hName
                    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
                }
                Write-Info "Minting key via 'hermod program key $hName' (prompts for your Hermod PIN)..."
                $rawOut = (& hermod program key $hName | Out-String)
                if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
            }
            if ($rawOut -match '\b(hermod-[A-Za-z0-9_-]+)\b') { $key = $Matches[1] }
            if (-not $key) {
                Write-Err2 "Could not parse a 'hermod-...' key from 'hermod program key' output."
                exit 1
            }
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($keyFile, "$key`n", $utf8NoBom)
            Write-Ok "Saved Hermod Program key to $keyFile."
        }
        if ($hUrl -ne "http://127.0.0.1:4220") {
            Write-Info "Set WYRDSEKAI_HERMOD_URL=$hUrl in $ConfFile."
        }
        try {
            $r = Invoke-RestMethod -Uri "$hUrl/v1/models" -Headers @{ Authorization = "Bearer $key"; Accept = "application/json" } -TimeoutSec 5
            $models = @($r.data | ForEach-Object { $_.id } | Where-Object { $_ })
            if ($models.Count -eq 0) {
                Write-Ok "Hermod is reachable at $hUrl (0 models granted yet)."
                Write-Host "Next steps:"
                Write-Host "  hermod allow $hName models     # allow Wyrdsekai to use house models"
                Write-Host "  wyrd restart                   # load the key in the running server"
            } else {
                Write-Ok ("Hermod is reachable at {0} ({1} model(s): {2})." -f $hUrl, $models.Count, ($models -join ", "))
                Write-Host "Next: run 'wyrd restart' so the running server picks up $keyFile."
            }
        } catch {
            Write-Warn2 ("Hermod was not reachable at {0} ({1}) - start Hermod ('hermod serve') then run 'wyrd hermod status'." -f $hUrl, $_.Exception.Message)
        }
        return
    }
    if ($sub -notin @("status", "grants", "list", "models", "proposals")) {
        Write-Err2 "Usage: wyrd hermod <setup|status|grants|models|proposals>"
        exit 2
    }
    $cfg = Resolve-HermodConfig
    if (-not $cfg.Key) {
        Write-Err2 "No Hermod Program key found (checked WYRDSEKAI_HERMOD_KEY, WYRDSEKAI_HERMOD_KEY_FILE, and $DataDir\hermod.key)."
        Write-Host "If you stored the key in The Safe under 'hermod.program.key', the running server uses it directly."
        Write-Host "To register Wyrdsekai as a Program of a Hermod 0.4.0 house:"
        Write-Host "  wyrd hermod setup                       # personal program (prompts for Hermod PIN)"
        Write-Host "  wyrd hermod setup --house --account wyrdsekai  # dedicated house-program account"
        exit 1
    }
    $headers = @{ Authorization = "Bearer $($cfg.Key)"; Accept = "application/json" }
    try {
        switch ($sub) {
            "models" {
                $r = Invoke-RestMethod -Uri "$($cfg.Url)/v1/models" -Headers $headers -TimeoutSec 15
                $models = @($r.data | ForEach-Object { $_.id } | Where-Object { $_ })
                if ($models.Count -eq 0) { Write-Host "No models currently advertised by the Hermod house." }
                else { $models | ForEach-Object { Write-Host $_ } }
            }
            { $_ -in @("grants", "list") } {
                $r = Invoke-RestMethod -Method Post -Uri "$($cfg.Url)/v1/house/can" -Headers $headers -ContentType "application/json" -Body "{}" -TimeoutSec 15
                $lines = @($r.lines)
                if ($lines.Count -eq 0) { Write-Host "nothing yet" }
                else { $lines | ForEach-Object { Write-Host ("{0}  {1}" -f $_.id, $_.text) } }
            }
            "proposals" {
                $r = Invoke-RestMethod -Method Post -Uri "$($cfg.Url)/v1/house/proposed" -Headers $headers -ContentType "application/json" -Body "{}" -TimeoutSec 15
                $items = @($r.proposed)
                if ($items.Count -eq 0) { Write-Host "you proposed nothing in the last week" }
                else { $items | ForEach-Object { Write-Host ("{0}  {1}  {2}" -f $_.number, $_.change, $_.became) } }
            }
            "status" {
                $me = Invoke-RestMethod -Method Post -Uri "$($cfg.Url)/v1/house/me" -Headers $headers -ContentType "application/json" -Body "{}" -TimeoutSec 15
                $modelsResp = Invoke-RestMethod -Uri "$($cfg.Url)/v1/models" -Headers $headers -TimeoutSec 15
                $st = Invoke-RestMethod -Method Post -Uri "$($cfg.Url)/v1/house/status" -Headers $headers -ContentType "application/json" -Body "{}" -TimeoutSec 15
                $models = @($modelsResp.data | ForEach-Object { $_.id } | Where-Object { $_ })
                $person = if ($me.person) { $me.person } else { "(unknown)" }
                $house = if ($me.house) { $me.house } else { "(none)" }
                Write-Host ("Hermod URL : {0}" -f $cfg.Url)
                Write-Host ("Program    : {0} (house: {1})" -f $person, $house)
                Write-Host ("Models ({0}) : {1}" -f $models.Count, $(if ($models.Count -gt 0) { $models -join ", " } else { "none" }))
                $machines = @($st.machines)
                if ($machines.Count -gt 0) {
                    Write-Host ""
                    foreach ($m in $machines) {
                        $mname = [string]$m.name + $(if ($m.here) { " (here)" } else { "" })
                        if (-not $m.there) {
                            Write-Host ("{0,-24}  away" -f $mname)
                        } else {
                            $offers = @($m.offers)
                            if ($offers.Count -eq 0) { Write-Host ("{0,-24}  here" -f $mname) }
                            for ($i = 0; $i -lt $offers.Count; $i++) {
                                $label = if ($i -eq 0) { $mname } else { "" }
                                Write-Host ("{0,-24}  {1,-28}  {2}" -f $label, $offers[$i].what, $offers[$i].state)
                            }
                        }
                    }
                }
            }
        }
    } catch {
        Write-Err2 ("Hermod request failed ({0}): {1}" -f $cfg.Url, $_.Exception.Message)
        exit 1
    }
}

$script:WindowsStubCommands = @(
    "daemon","relay-server","rendezvous","web","reseed","embed-migrate",
    "embedding-model","verify-release","residency","connect","bond",
    "issue","voice","reset","nuke"
)

function Invoke-WindowsStub {
    param([string]$Name)
    Write-Warn2 "'wyrd $Name' is not yet available on Windows - use a Linux/macOS node (or the REST API on :$RestPort)."
    if ($Name -in @("reset","nuke")) {
        Write-Host "  Closest Windows equivalents: 'wyrd stop' / 'wyrd purge' (wipe data dir) / 'wyrd uninstall'."
    }
    exit 3
}

# ── Dispatch ──────────────────────────────────────────────────────────────────
switch ($Command.ToLower()) {
    "setup"     { Invoke-Setup }
    "start"     { Invoke-Start }
    "stop"      { Invoke-Stop }
    "restart"   { Invoke-Stop; Start-Sleep -Seconds 1; Invoke-Start }
    "status"    { Invoke-Status }
    "log"       { Invoke-Log }
    "logs"      { Invoke-Log }
    "report"    { Invoke-Report }
    "config"    { Invoke-Config }
    "cred"      { Invoke-Cred | Out-Null }
    "inference" { Invoke-Inference }
    "model"     { Invoke-Model }
    "brain"     { Invoke-Brain }
    "hermod"    { Invoke-Hermod }
    "relay"     { Invoke-Relay }
    "join"      { Invoke-Join }
    "household" { Invoke-Household }
    "discover"  { Invoke-Discover }
    "oracle"    { Invoke-Oracle }
    "coding"    { Invoke-Coding }
    "search"    { Invoke-Search }
    "doctor"    { Invoke-Doctor }
    "backup"    { Invoke-Backup }
    "restore"   { Invoke-Restore }
    "recover"   { Invoke-Recover }
    "reset-zone" { Invoke-ResetZone }
    "update"    { Invoke-Update }
    "version"   { Invoke-Version }
    "state"     { Invoke-State }
    "soul"      { Invoke-Soul }
    "seed"      { $rc = Invoke-Seed; if ($rc) { exit $rc } }
    "phone"     { $rc = Invoke-Phone; if ($rc) { exit $rc } }
    "rooms"     { Invoke-Rooms }
    "mail"      { Invoke-Mail }
    "body"      { Invoke-Body }
    "vault"     { Invoke-Vault }
    "visitors"  { Invoke-Visitors }
    "invite"    { Invoke-InviteCmd }
    "key"       { Invoke-KeyCmd }
    "journal"   { Invoke-Journal }
    "recipes"   { Invoke-Recipes }
    "library"   { Invoke-Library }
    "researcher" { Invoke-Researcher }
    "items"     { Invoke-Items }
    "federate"  { Invoke-Federate }
    "zone"      { Invoke-ZoneCmd }
    "zones"     { Invoke-NamingAdmin -Sub "zones" }
    "whoami"    { Invoke-NamingAdmin -Sub "whoami" }
    "contacts"  { Invoke-NamingAdmin -Sub "contacts" }
    "block"     { Invoke-NamingAdmin -Sub "block" }
    "unblock"   { Invoke-NamingAdmin -Sub "unblock" }
    "blocks"    { Invoke-NamingAdmin -Sub "blocks" }
    "safety"    { Invoke-NamingAdmin -Sub "safety" }
    "login"     { Invoke-Login }
    "logout"    { Invoke-Logout }
    "uninstall" { Invoke-Uninstall }
    "purge"     { Invoke-Purge }
    "help"      { Invoke-Help }
    "--help"    { Invoke-Help }
    "-h"        { Invoke-Help }
    default     {
        if ($script:WindowsStubCommands -contains $Command.ToLower()) {
            Invoke-WindowsStub -Name $Command.ToLower()
        } else {
            Write-Err2 "unknown command: $Command"; Invoke-Help; exit 2
        }
    }
}
