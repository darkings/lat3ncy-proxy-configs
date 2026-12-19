$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$configPath = Join-Path $repoRoot 'stash-ios.yaml'
if (-not (Test-Path -LiteralPath $configPath)) { throw 'Missing Stash iOS config' }
$config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8

function Assert-Match {
    param([string]$Pattern, [string]$Message)
    if ($config -notmatch $Pattern) { throw $Message }
}

function Assert-NoMatch {
    param([string]$Pattern, [string]$Message)
    if ($config -match $Pattern) { throw $Message }
}

foreach ($key in @('mode', 'dns', 'subscribe-url', 'proxies', 'proxy-providers', 'proxy-groups', 'rule-providers', 'rules')) {
    Assert-Match "(?m)^$([regex]::Escape($key)):\s*" "Stash config missing top-level key: $key"
}

Assert-Match '(?ms)^proxies:\s*\r?\n\s+- name: Tailscale-Node\s*\r?\n\s+type: tailscale\s*\r?\n\s+hostname: ios\s*\r?\n\s+control-url: https://controlplane\.tailscale\.com\s*\r?\n\s+ephemeral: false' 'Stash native Tailscale node is incomplete'
Assert-Match '(?ms)^proxies:.*?^\s+- name: Tailscale-Node.*?^\s+benchmark-disabled: true' 'Tailnet-only Tailscale node must not run a public latency test'
Assert-NoMatch '(?m)^\s*auth-key:' 'Public Stash config must not contain a Tailscale auth key'
Assert-NoMatch '(?m)^\s*exit-node:' 'Public Stash config must not force a Tailscale exit node'
Assert-NoMatch '(?i)authorization:\s*bearer|token=|password:' 'Public Stash config must not contain a private subscription or token'

# Sub-Store is built into Stash: the profile only references its endpoint and must
# not wire hosts/mitm/script/script-providers itself, or the built-in handler is
# bypassed and the frontend reports "code: 0 Network Error".
foreach ($forbidden in @('(?m)^hosts:\s*$', '(?m)^http:\s*$', '(?m)^script-providers:\s*$')) {
    if ($config -match $forbidden) { throw "Profile must not declare Sub-Store wiring: $forbidden" }
}

Assert-Match '(?ms)^proxy-providers:\s*\r?\n\s{2}SubStore:\s*\r?\n\s{4}url:\s*"http://sub\.store/download/ios\?target=Stash"\s*\r?\n\s{4}path:\s*\./providers/substore-ios\.yaml\s*\r?\n\s{4}interval:\s*(?:3600|86400)\s*\r?\n(?:\s{4}health-check:\s*\r?\n.*?\r?\n)?\s{4}headers:\s*\r?\n\s{6}User-Agent:\s*Stash\s*$' 'Stash fixed-name Sub-Store provider is incomplete'
Assert-Match '(?m)^subscribe-url:\s*"http://sub\.store/download/ios\?target=Stash"\s*$' 'Stash subscription info URL is missing'

$fakeIpMatch = [regex]::Match($config, '(?ms)^\s{2}fake-ip-filter:\s*\r?\n(.*?)(?=^\S|^\s{2}[a-zA-Z][^:]*:)')
if (-not $fakeIpMatch.Success) { throw 'Stash fake-ip-filter is missing' }
$fakeIpFilter = $fakeIpMatch.Groups[1].Value
if ($fakeIpFilter -notmatch '\+\.tailscale\.com') { throw 'Tailscale control domains must return real IPs' }
if ($fakeIpFilter -match '\+\.ts\.net') { throw 'MagicDNS names must retain fake IP mapping for routing to the native Tailscale node' }

foreach ($rule in @(
    'DOMAIN-SUFFIX,tailscale.com,DIRECT',
    'DOMAIN-SUFFIX,ts.net,Tailscale',
    'IP-CIDR,100.64.0.0/10,Tailscale,no-resolve',
    'IP-CIDR6,fd7a:115c:a1e0::/48,Tailscale,no-resolve'
)) {
    Assert-Match "(?m)^\s+- $([regex]::Escape($rule))\s*$" "Stash missing Tailscale rule: $rule"
}

$tailscalePosition = $config.IndexOf('  - DOMAIN-SUFFIX,ts.net,Tailscale')
$privatePosition = $config.IndexOf('  - RULE-SET,Private-Domain,DIRECT')
$adPosition = $config.IndexOf('  - RULE-SET,Cats-Team-AdRules,REJECT')
$finalPosition = $config.IndexOf('  - MATCH,Proxy')
if ($tailscalePosition -lt 0 -or $privatePosition -lt 0 -or $adPosition -lt 0 -or $finalPosition -lt 0 -or
    $tailscalePosition -gt $privatePosition -or $privatePosition -gt $adPosition -or $adPosition -gt $finalPosition) {
    throw 'Stash rules must order Tailscale, private networks, ads, then final routing'
}

# Passkey cross-device authentication (iPhone passkey used to sign in on
# Windows) must reach the Apple/Google relays directly and stay ahead of
# ad-block rules, which otherwise could swallow the caBLE handshake.
$passkeyRules = @(
    'DOMAIN,cable.auth.com,DIRECT',
    'DOMAIN,app-site-association.cdn-apple.com,DIRECT',
    'DOMAIN,app-site-association.networking.apple,DIRECT',
    'DOMAIN,cable.ua5v.com,DIRECT'
)
foreach ($rule in $passkeyRules) {
    Assert-Match "(?m)^\s+- $([regex]::Escape($rule))\s*$" "Stash missing passkey direct rule: $rule"
}
$passkeyPosition = $config.IndexOf('  - DOMAIN,cable.auth.com,DIRECT')
if ($passkeyPosition -lt 0 -or $passkeyPosition -gt $adPosition) {
    throw 'Stash passkey direct rules must precede ad-block rules'
}

$expectedGroups = @('Proxy', 'Tailscale', 'Spotify', 'Telegram', 'OpenAI', 'GitHub', 'Microsoft', 'Google', 'YouTube', 'TikTok', 'Smart', 'Google-Auto', 'Telegram-Auto', 'OpenAI-Auto', 'Auto', 'Hong Kong', 'Taiwan', 'Japan', 'Singapore', 'United States', 'United Kingdom', 'Germany', 'Canada')
foreach ($group in $expectedGroups) {
    Assert-Match "(?m)^\s+- name: $([regex]::Escape($group))\s*$" "Stash missing proxy group: $group"
}
$smartBlock = [regex]::Match($config, '(?ms)^\s{2}- name: Smart\s*\r?\n.*?(?=^\s{2}- name:|^rule-providers:)').Value
if ($smartBlock -notmatch '(?m)^\s{4}type:\s*smart\s*$') { throw 'Stash Smart group must use native type: smart' }
if ($smartBlock -notmatch '(?ms)^\s{4}use:\s*\r?\n\s{6}- SubStore\s*$') { throw 'Stash Smart group must reference SubStore' }
if ($smartBlock -notmatch '(?m)^\s{4}exclude-filter:.*Tailscale\(\?:-Node\)\?') { throw 'Stash Smart group must exclude Tailscale via exclude-filter' }

$apiAutoSpecs = @{
    'Google-Auto' = @{ Url = 'https://www.google.com/generate_204'; Status = '204'; Parent = 'Google' }
    'Telegram-Auto' = @{ Url = 'https://api.telegram.org/robots.txt'; Status = '200'; Parent = 'Telegram' }
    'OpenAI-Auto' = @{ Url = 'https://api.openai.com/v1/models'; Status = '401'; Parent = 'OpenAI' }
}
foreach ($apiGroup in $apiAutoSpecs.Keys) {
    $spec = $apiAutoSpecs[$apiGroup]
    $block = [regex]::Match($config, "(?ms)^\s{2}- name: $([regex]::Escape($apiGroup))\s*\r?\n.*?(?=^\s{2}- name:|^rule-providers:)").Value
    if ($block -notmatch '(?m)^\s{4}type:\s*url-test\s*$') { throw "Stash $apiGroup must be type: url-test" }
    if ($block -notmatch "(?m)^\s{4}url:\s*$([regex]::Escape($spec.Url))\s*$") { throw "Stash $apiGroup must probe $($spec.Url)" }
    if ($block -notmatch "(?m)^\s{4}expected-status:\s*$($spec.Status)\s*$") { throw "Stash $apiGroup must expect HTTP $($spec.Status)" }
    if ($block -notmatch '(?m)^\s{4}exclude-filter:.*Tailscale\(\?:-Node\)\?') { throw "Stash $apiGroup must exclude Tailscale via exclude-filter" }
    $parentBlock = [regex]::Match($config, "(?ms)^\s{2}- name: $([regex]::Escape($spec.Parent))\s*\r?\n.*?(?=^\s{2}- name:|^rule-providers:)").Value
    if ($parentBlock -notmatch "proxies:\s*\[$([regex]::Escape($apiGroup)), Smart,") { throw "Stash $($spec.Parent) must default to $apiGroup then Smart" }
}
foreach ($group in @('Hong Kong', 'Taiwan', 'Japan', 'Singapore', 'United States', 'United Kingdom', 'Germany', 'Canada')) {
    $block = [regex]::Match($config, "(?ms)^\s{2}- name: $([regex]::Escape($group))\s*\r?\n.*?(?=^\s{2}- name:|^rule-providers:)").Value
    if ($block -notmatch '(?ms)^\s{4}use:\s*\r?\n\s{6}- SubStore\s*$') { throw "Stash $group must reference the SubStore provider explicitly" }
    if ($block -notmatch '(?m)^\s{4}exclude-filter:.*Tailscale\(\?:-Node\)\?') { throw "Stash $group must exclude the Tailscale node via exclude-filter" }
    if ($block -notmatch '(?ms)^\s{4}type: url-test\s*$') { throw "Stash $group must be an auto url-test group" }
    if ($block -notmatch '(?m)^\s{4}interval:\s*1800\s*$') { throw "Stash $group must test every 1800 seconds" }
    if ($block -notmatch '(?m)^\s{4}tolerance:\s*150\s*$') { throw "Stash $group must set tolerance: 150" }
}
# Top level stays group-only: Proxy offers Auto/DIRECT/country groups and never
# expands individual subscription nodes (nodes live inside country groups).
$proxyBlock = [regex]::Match($config, '(?ms)^\s{2}- name: Proxy\s*\r?\n.*?(?=^\s{2}- name:)').Value
if ($proxyBlock -match '(?m)^\s{4}use:') { throw 'Stash Proxy must not expand individual nodes from SubStore' }
foreach ($choice in @('Smart', 'Auto', 'DIRECT', 'Hong Kong', 'Taiwan', 'Japan', 'Singapore', 'United States', 'United Kingdom', 'Germany', 'Canada')) {
    if ($proxyBlock -notmatch "(?m)^\s{6}- $([regex]::Escape($choice))\s*$") { throw "Stash Proxy must offer: $choice" }
}
# Auto latency-tests every subscription node; Proxy stays group-only.
$autoBlock = [regex]::Match($config, '(?ms)^\s{2}- name: Auto\s*\r?\n.*?(?=^rule-providers:)').Value
if (-not $autoBlock) { throw 'Stash missing Auto group block' }
if ($autoBlock -notmatch '(?ms)^\s{4}use:\s*\r?\n\s{6}- SubStore\s*$') {
    throw 'Stash Auto must latency-test every SubStore node (use: SubStore)'
}
if ($autoBlock -notmatch '(?m)^\s{4}exclude-filter:.*Tailscale\(\?:-Node\)\?') {
    throw 'Stash Auto must exclude the Tailscale node via exclude-filter'
}
if ($autoBlock -match '(?m)^\s{6}- (?:Hong Kong|Taiwan|Japan|Singapore|United States|United Kingdom|Germany|Canada)\s*$') {
    throw 'Stash Auto must not be composed of country groups'
}
Assert-Match '(?ms)^\s{2}- name: Tailscale\s*\r?\n\s{4}type: select\s*\r?\n\s{4}proxies:\s*\r?\n\s{6}- Tailscale-Node\s*$' 'Stash Tailscale strategy group is incomplete'
Assert-Match '(?ms)^\s{2}- name: Proxy\s*\r?\n.*?^\s{6}- Auto\s*$' 'Stash Proxy group must expose Auto as a selectable policy'
$proxyBlock = [regex]::Match($config, '(?ms)^\s{2}- name: Proxy\s*\r?\n.*?(?=^\s{2}- name:)').Value
if ($proxyBlock -match '(?m)^\s{6}- Tailscale\s*$') { throw 'Stash Proxy must not route ordinary internet traffic through Tailscale without an exit node' }

$providers = @('Cats-Team-AdRules', 'Private-Domain', 'Private-IP', 'Spotify', 'Telegram-Domain', 'Telegram-IP', 'OpenAI', 'GitHub', 'Microsoft-CN', 'Microsoft', 'Apple', 'YouTube', 'Google', 'TikTok', 'CN-Domain', 'NonCN-Domain', 'CN-IP')
foreach ($provider in $providers) {
    Assert-Match "(?m)^\s{2}$([regex]::Escape($provider)):\s*$" "Stash missing rule provider: $provider"
}
$mrsCount = [regex]::Matches($config, '(?m)^\s{4}format:\s*mrs\s*$').Count
if ($mrsCount -ne $providers.Count) { throw "Every Stash rule provider must use MRS; found $mrsCount of $($providers.Count)" }

if ($config.IndexOf('  - RULE-SET,Microsoft-CN,DIRECT') -gt $config.IndexOf('  - RULE-SET,Microsoft,Microsoft')) {
    throw 'Stash Microsoft-CN must precede broad Microsoft rules'
}
if ($config.IndexOf('  - RULE-SET,YouTube,YouTube') -gt $config.IndexOf('  - RULE-SET,Google,Google')) {
    throw 'Stash YouTube must precede broad Google rules'
}

Write-Output 'PASS: Stash iOS configuration validation'
