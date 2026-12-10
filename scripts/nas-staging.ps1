[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9_.-]+@[A-Za-z0-9.-]+$')]
    [string] $Target,
    [ValidateSet('Check', 'AuthorizeKey', 'Deploy', 'EnableTunnel', 'Tunnel', 'OpenBrowser')]
    [string] $Action = 'Check',
    [ValidateRange(1, 65535)]
    [int] $Port = 22,
    [ValidatePattern('^[A-Za-z0-9.-]+$')]
    [string] $HostKeyAlias,
    [ValidatePattern('^[a-f0-9]{40}$')]
    [string] $Revision,
    [switch] $Cloudflare,
    [switch] $Interactive
)

$ErrorActionPreference = 'Stop'
if ($Cloudflare -and ($Action -ne 'Deploy' -or -not $Interactive)) {
    throw 'Use -Cloudflare with -Action Deploy -Interactive to enter a new tunnel token locally.'
}
$connectionOptions = @('-o', 'StrictHostKeyChecking=yes', '-o', 'ConnectTimeout=8')
if ($HostKeyAlias) {
    $connectionOptions += @('-o', "HostKeyAlias=$HostKeyAlias")
}

$sshDirectory = Join-Path $env:USERPROFILE '.ssh'
$identity = Join-Path $sshDirectory 'nas-staging-ed25519'

if ($Action -eq 'AuthorizeKey') {
    New-Item -ItemType Directory -Path $sshDirectory -Force | Out-Null
    if (-not (Test-Path -LiteralPath $identity)) {
        if (Test-Path -LiteralPath "$identity.pub") { throw 'The dedicated public key already exists without its private key.' }
        & ssh-keygen -t ed25519 -f $identity -C 'nas-staging'
        if ($LASTEXITCODE -ne 0) { throw 'SSH key generation failed.' }
    }

    $publicKey = (Get-Content -LiteralPath "$identity.pub" -Raw).Trim()
    if ($publicKey -notmatch '^ssh-ed25519 ([A-Za-z0-9+/=]+)(?: [^\r\n]*)?$') {
        throw 'The dedicated public key has an unexpected format.'
    }
    $keyData = $Matches[1]
    $authorize = @'
set -eu
umask 077
mkdir -p "$HOME/.ssh"
keys="$HOME/.ssh/authorized_keys"
if [ -L "$HOME/.ssh" ] || [ -L "$keys" ]; then
  printf '%s\n' 'Ask the NAS administrator to enroll the public key.' >&2
  exit 1
fi
touch "$keys"
chmod 0700 "$HOME/.ssh"
chmod 0600 "$keys"
if ! grep -Fq 'ssh-ed25519 __KEY_DATA__' "$keys"; then
  printf '\n%s\n' 'ssh-ed25519 __KEY_DATA__ nas-staging' >> "$keys"
fi
'@
    & ssh -p $Port @connectionOptions -o PubkeyAuthentication=no $Target $authorize.Replace('__KEY_DATA__', $keyData).Replace("`r", '')
    if ($LASTEXITCODE -ne 0) { throw 'SSH public key enrollment failed.' }

    if ((Get-Service ssh-agent -ErrorAction SilentlyContinue).Status -eq 'Running') {
        & ssh-add $identity
        if ($LASTEXITCODE -ne 0) { Write-Warning 'The dedicated key was enrolled on the NAS. Loading it into the Windows SSH agent failed.' }
    }
    $Action = 'Check'
    $Interactive = $true
}

if (Test-Path -LiteralPath $identity) {
    $connectionOptions += @('-i', $identity, '-o', 'IdentitiesOnly=yes')
}
$sshOptions = @('-p', "$Port") + $connectionOptions

if ($Action -eq 'EnableTunnel') {
    $setupPath = Join-Path $PSScriptRoot 'nas-enable-ssh-tunnel.sh'
    $setup = [IO.File]::ReadAllText($setupPath).Replace("`r`n", "`n")
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($setup))
    & ssh @sshOptions -o BatchMode=yes -t $Target "sudo sh -c 'printf %s $encoded | base64 -d | sh'"
    exit $LASTEXITCODE
}

if ($Action -eq 'Check') {
    $sudo = 'sudo -n'
    if ($Interactive) {
        $sshOptions += '-t'
        $sudo = 'sudo'
    } else {
        $sshOptions += @('-o', 'BatchMode=yes')
    }
    $probe = @'
set -e
id
df -h /volume1
free -h
command -v openssl
for dir in /volume1/Apps/platform /volume1/Apps/platform/staging; do
  if [ -d "$dir" ]; then ls -ld "$dir"; else printf 'Absent: %s\n' "$dir"; fi
done
__SUDO__ docker compose version
__SUDO__ docker info --format={{.DockerRootDir}}
__SUDO__ docker ps -a --format={{.Names}}
'@
    & ssh @sshOptions $Target $probe.Replace('__SUDO__', $sudo).Replace("`r", '')
    exit $LASTEXITCODE
}

if ($Action -in @('Tunnel', 'OpenBrowser')) {
    $pemLines = & ssh @sshOptions -o BatchMode=yes -T $Target 'curl -fsS --max-time 5 http://127.0.0.1:14080/root.crt'
    $pem = $pemLines -join "`n"
    if ($LASTEXITCODE -ne 0 -or $pem -cnotmatch '\A-----BEGIN CERTIFICATE-----\n[A-Za-z0-9+/=\n]+\n-----END CERTIFICATE-----\z') {
        throw 'The NAS did not return its staging CA certificate. Check the HTTPS gateway deployment.'
    }
    $caFile = Join-Path ([IO.Path]::GetTempPath()) 'nfc-nas-staging-root.crt'
    [IO.File]::WriteAllText($caFile, "$pem`n", [Text.Encoding]::ASCII)
    $localPort = if ($Action -eq 'Tunnel') { 443 } else { 15443 }
    $forward = @('-o', 'BatchMode=yes', '-o', 'ExitOnForwardFailure=yes', '-N', '-T', '-L', "127.0.0.1:${localPort}:127.0.0.1:14443", $Target)
    if ($Action -eq 'Tunnel') {
        Write-Host "Staging CA certificate: $caFile"
        Write-Host 'Keeping the private HTTPS tunnel open on 127.0.0.1:443. Press Ctrl+C to close it.'
        & ssh @sshOptions @forward
        exit $LASTEXITCODE
    }

    $localHosts = @('tapkin.staging.test', 'kosykin.staging.test', 'assistant.staging.test')
    $cloudflareHosts = @('nas-staging.tapkin.com.au', 'nas-staging.kosykin.com.au', 'asistentes-staging.tapkin.com.au')
    $activeHosts = & ssh @sshOptions -o BatchMode=yes -T $Target 'curl -fs --max-time 5 http://127.0.0.1:14080/staging-hostnames || true'
    if (-not $activeHosts -or $activeHosts -ceq ($localHosts -join ',')) {
        $siteHosts = $localHosts
    } elseif ($activeHosts -ceq ($cloudflareHosts -join ',')) {
        $siteHosts = $cloudflareHosts
    } else {
        throw 'El NAS devolvió una lista de dominios inesperada.'
    }

    $browser = @(
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe"
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe"
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
        "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
        "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe"
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if (-not $browser) { throw 'No se encontró Chrome ni Edge. Usa -Action Tunnel con tu navegador.' }
    $occupied = Get-NetTCPConnection -State Listen -LocalPort $localPort -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalAddress -in @('127.0.0.1', '0.0.0.0', '::') }
    if ($occupied) { throw "El puerto HTTPS local $localPort ya está ocupado. Cierra el túnel anterior antes de abrir otro." }

    $sshExecutable = (Get-Command ssh.exe).Source
    $processArgs = ($sshOptions + $forward) | ForEach-Object { '"' + $_ + '"' }
    $tunnel = Start-Process -FilePath $sshExecutable -ArgumentList ($processArgs -join ' ') -WindowStyle Hidden -PassThru
    try {
        @'
const { readFileSync } = require("node:fs");
const https = require("node:https");
const { setTimeout } = require("node:timers/promises");
const host = process.argv[4];
const ca = readFileSync(process.argv[2]);
const port = Number(process.argv[3]);

function probe() {
  return new Promise((resolve, reject) => {
    const request = https.get({
      hostname: "127.0.0.1", port, path: "/api/health/ready", servername: host,
      headers: { host }, ca, timeout: 3000,
    }, response => {
      response.resume();
      if (response.statusCode === 200) resolve();
      else reject(new Error("Gateway returned HTTP " + response.statusCode));
    });
    request.on("error", reject);
    request.on("timeout", () => request.destroy(new Error("Gateway timed out")));
  });
}

(async () => {
  for (let attempt = 1; ; attempt++) {
    try { await probe(); return; }
    catch (error) {
      if (attempt >= 15 || error.code !== "ECONNREFUSED") throw error;
      await setTimeout(250);
    }
  }
})().catch(error => { console.error(error.message); process.exitCode = 1; });
'@ | node - $caFile $localPort $siteHosts[0]
        if ($LASTEXITCODE -ne 0) { throw 'No se pudo verificar el gateway por el túnel HTTPS.' }

        $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new($caFile)
        try {
            $trusted = Test-Path -LiteralPath "Cert:\CurrentUser\Root\$($certificate.Thumbprint)"
            if (-not $trusted) {
                Write-Host "Certificado de staging verificado por SSH. Huella: $($certificate.Thumbprint)"
                $confirmation = Read-Host '¿Agregar esta autoridad al almacén de confianza de tu usuario de Windows? [s/N]'
                if ($confirmation -notin @('s', 'si', 'sí')) { return }
                Import-Certificate -FilePath $caFile -CertStoreLocation 'Cert:\CurrentUser\Root' | Out-Null
            }
        } finally {
            $certificate.Dispose()
        }

        $profile = Join-Path $env:LOCALAPPDATA ('NfcNasStaging\' + [IO.Path]::GetFileNameWithoutExtension($browser))
        $dnsMappings = ($siteHosts | ForEach-Object { "MAP $_ 127.0.0.1:$localPort" }) -join ', '
        $browserOptions = @(
            "--user-data-dir=`"$profile`""
            "--host-resolver-rules=`"$dnsMappings`""
            '--no-proxy-server'
        ) + @($siteHosts | ForEach-Object { "https://$_" })
        Start-Process -FilePath $browser -ArgumentList $browserOptions
        Write-Host 'Mantén esta terminal abierta mientras usas staging. Pulsa Ctrl+C para cerrar el túnel.'
        while (-not $tunnel.HasExited) { Start-Sleep -Seconds 1 }
    } finally {
        if (-not $tunnel.HasExited) { Stop-Process -Id $tunnel.Id }
    }
    exit $tunnel.ExitCode
}

$repository = Split-Path -Parent $PSScriptRoot
$batchOptions = $sshOptions + @('-o', 'BatchMode=yes')
if ($Revision) {
    $candidates = @(& git -C $repository rev-parse --verify "${Revision}^{commit}")
} else {
    $candidates = @(& git -C $repository rev-list --first-parent HEAD --not origin/main)
}
if ($LASTEXITCODE -ne 0 -or $candidates.Count -eq 0 -or ($candidates -cnotmatch '^[a-f0-9]{40}$')) {
    throw 'Run Deploy from the NAS staging worktree or specify a local NAS commit with -Revision.'
}
if ($Cloudflare) {
    $candidates = @(foreach ($candidate in $candidates) {
        & git -C $repository grep -q 'cloudflare/cloudflared' $candidate -- deploy/nas/compose.yml
        if ($LASTEXITCODE -eq 0) { $candidate }
    })
    if ($candidates.Count -eq 0) { throw 'The selected NAS revision has no Cloudflare connector.' }
}

$findPublished = @'
for revision in __CANDIDATES__; do
  image=ghcr.io/synkswitch09/nfc-platform:nas-$revision
  if docker manifest inspect $image >/dev/null 2>&1 &&
     docker manifest inspect $image-migrator >/dev/null 2>&1; then
    echo $revision
    exit 0
  fi
done
exit 1
'@
$deployRevision = & ssh @batchOptions -T $Target $findPublished.Replace('__CANDIDATES__', ($candidates -join ' ')).Replace("`r", '')
if ($LASTEXITCODE -ne 0 -or $deployRevision -isnot [string] -or $deployRevision -cnotmatch '^[a-f0-9]{40}$' -or $deployRevision -notin $candidates) {
    throw 'No matching runner and migrator are readable by the NAS. Check the NAS image workflow and GHCR access.'
}
Write-Host "Deploying published NAS revision $deployRevision"

$archive = New-TemporaryFile
$scratch = $null
try {
    & git -c core.autocrlf=false -C $repository archive --format=tar "--output=$($archive.FullName)" $deployRevision deploy/nas
    if ($LASTEXITCODE -ne 0) { throw 'Unable to package deployment files from Git.' }
    $scratch = & ssh @batchOptions -T $Target 'umask 077; mktemp -d /tmp/nas-staging.XXXXXXXX'
    if ($LASTEXITCODE -ne 0 -or $scratch -isnot [string] -or $scratch -cnotmatch '^/tmp/nas-staging\.[A-Za-z0-9]{8}$') {
        throw 'Unable to create the private upload directory on the NAS.'
    }
    # Windows PowerShell sends CRLF to native commands. Some NAS base64 decoders reject CR.
    $OutputEncoding = [Text.Encoding]::ASCII
    $payload = [Convert]::ToBase64String([IO.File]::ReadAllBytes($archive.FullName))
    $payload | & ssh @batchOptions -T $Target "tr -d '\015' | base64 -d > $scratch/bundle.tar"
    if ($LASTEXITCODE -ne 0) { throw 'Unable to upload the deployment archive.' }
    $remoteHash = & ssh @batchOptions -T $Target "sha256sum $scratch/bundle.tar"
    if ($LASTEXITCODE -ne 0 -or ($remoteHash -split '\s+')[0] -ne (Get-FileHash -LiteralPath $archive.FullName).Hash) {
        throw 'The deployment archive checksum on the NAS does not match the local copy.'
    }

    $sudo = 'sudo -n'
    $tty = '-T'
    if ($Interactive) {
        $sudo = 'sudo'
        $tty = '-t'
    }
    $bootstrap = "$scratch/deploy/nas/bootstrap.sh"
    $prepare = "tar -xf $scratch/bundle.tar -C $scratch && (tr -d '\015' < $bootstrap | cmp -s $bootstrap -) && sh -n $bootstrap"
    & ssh @batchOptions -T $Target $prepare
    if ($LASTEXITCODE -ne 0) { throw 'The extracted NAS bootstrap must be a POSIX shell script with LF line endings.' }
    $bootstrapOptions = if ($Cloudflare) { ' --cloudflare' } else { '' }
    & ssh @batchOptions $tty $Target "$sudo sh $bootstrap $scratch/deploy/nas $deployRevision$bootstrapOptions"
    if ($LASTEXITCODE -ne 0) { throw "NAS staging deployment failed (SSH exit $LASTEXITCODE)." }
} finally {
    if ($scratch -is [string] -and $scratch -cmatch '^/tmp/nas-staging\.[A-Za-z0-9]{8}$') {
        $bundle = "$scratch/deploy/nas"
        & ssh @batchOptions -T $Target "rm -f $scratch/bundle.tar $bundle/bootstrap.sh $bundle/compose.yml $bundle/pg_hba.conf $bundle/postgres-roles.sql $bundle/sample-stores.sql $bundle/Caddyfile; rmdir $bundle $scratch/deploy $scratch 2>/dev/null || true"
    }
    Remove-Item -LiteralPath $archive.FullName -ErrorAction SilentlyContinue
}
