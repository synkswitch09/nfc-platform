[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9_.-]+@[A-Za-z0-9.-]+$')]
    [string] $Target,
    [ValidateSet('Check', 'AuthorizeKey', 'Deploy', 'EnableTunnel', 'Tunnel')]
    [string] $Action = 'Check',
    [ValidateRange(1, 65535)]
    [int] $Port = 22,
    [ValidatePattern('^[A-Za-z0-9.-]+$')]
    [string] $HostKeyAlias,
    [ValidatePattern('^[a-f0-9]{40}$')]
    [string] $Revision,
    [switch] $Interactive
)

$ErrorActionPreference = 'Stop'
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

if ($Action -eq 'Tunnel') {
    $pemLines = & ssh @sshOptions -o BatchMode=yes -T $Target 'curl -fsS --max-time 5 http://127.0.0.1:14080/root.crt'
    $pem = $pemLines -join "`n"
    if ($LASTEXITCODE -ne 0 -or $pem -cnotmatch '\A-----BEGIN CERTIFICATE-----\n[A-Za-z0-9+/=\n]+\n-----END CERTIFICATE-----\z') {
        throw 'The NAS did not return its staging CA certificate. Check the HTTPS gateway deployment.'
    }
    $caFile = Join-Path ([IO.Path]::GetTempPath()) 'nfc-nas-staging-root.crt'
    [IO.File]::WriteAllText($caFile, "$pem`n", [Text.Encoding]::ASCII)
    Write-Host "Staging CA certificate: $caFile"
    Write-Host 'Keeping the private HTTPS tunnel open on 127.0.0.1:443. Press Ctrl+C to close it.'
    & ssh @sshOptions -o BatchMode=yes -o ExitOnForwardFailure=yes -N -T -L '127.0.0.1:443:127.0.0.1:14443' $Target
    exit $LASTEXITCODE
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
    & ssh @batchOptions $tty $Target "$sudo sh $bootstrap $scratch/deploy/nas $deployRevision"
    if ($LASTEXITCODE -ne 0) { throw "NAS staging deployment failed (SSH exit $LASTEXITCODE)." }
} finally {
    if ($scratch -is [string] -and $scratch -cmatch '^/tmp/nas-staging\.[A-Za-z0-9]{8}$') {
        $bundle = "$scratch/deploy/nas"
        & ssh @batchOptions -T $Target "rm -f $scratch/bundle.tar $bundle/bootstrap.sh $bundle/compose.yml $bundle/pg_hba.conf $bundle/postgres-roles.sql $bundle/sample-stores.sql $bundle/Caddyfile; rmdir $bundle $scratch/deploy $scratch 2>/dev/null || true"
    }
    Remove-Item -LiteralPath $archive.FullName -ErrorAction SilentlyContinue
}
