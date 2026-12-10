[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9_.-]+@[A-Za-z0-9.-]+$')]
    [string] $Target,
    [ValidateSet('Check', 'AuthorizeKey', 'Deploy')]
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

$repository = Split-Path -Parent $PSScriptRoot
$revisionRef = if ($Revision) { $Revision } else { 'HEAD' }
$deployRevision = & git -C $repository rev-parse --verify "${revisionRef}^{commit}"
if ($LASTEXITCODE -ne 0 -or $deployRevision -cnotmatch '^[a-f0-9]{40}$') {
    throw 'Run Deploy from the committed NAS staging revision.'
}
$archive = New-TemporaryFile
$scratch = $null
$batchOptions = $sshOptions + @('-o', 'BatchMode=yes')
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
        & ssh @batchOptions -T $Target "rm -f $scratch/bundle.tar $bundle/bootstrap.sh $bundle/compose.yml $bundle/pg_hba.conf $bundle/postgres-roles.sql $bundle/sample-stores.sql; rmdir $bundle $scratch/deploy $scratch 2>/dev/null || true"
    }
    Remove-Item -LiteralPath $archive.FullName -ErrorAction SilentlyContinue
}
