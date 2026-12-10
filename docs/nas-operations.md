# NAS staging operations

Tapkin, Kosykin and the assistant portal run as three services. One dedicated PostgreSQL instance hosts three databases with independent logins and TLS. The databases share memory, disk and maintenance. Each service has its own network, session secret, media directory and sandbox outbox under `/volume1/Apps/platform/staging`.

## Access and deployment

1. Enable LAN SSH in the NAS panel and confirm its address and port. In your local PowerShell, run `ssh <user>@<nas>` to enroll the host after comparing its fingerprint with a trusted value. Enter passwords at the terminal prompts. For repeat deployment, select a dedicated SSH key in your local OpenSSH configuration or agent.
2. From this worktree, run `./scripts/nas-staging.ps1 -Target <user>@<nas> -Interactive` for the read-only preflight. It checks disk, memory, Docker and the staging directory. Drop `-Interactive` to check unattended access.
3. Publish the NAS branch to GitHub to trigger **Build NAS staging images**. The workflow validates the revision, builds the runner and migrator, smoke-tests the stack twice and publishes both images under SHA tags. If GHCR requires authentication, sign in with a package-read credential on the NAS in the privileged Docker context used for deploy. Supply it locally to `docker login --password-stdin`.
4. Run `./scripts/nas-staging.ps1 -Target <user>@<nas> -Action Deploy -Interactive` from the published revision. It transfers the committed NAS files over SSH, checks both image revisions, creates private secrets on the NAS and applies migrations one database at a time. It then checks readiness and blocked routes. Enter the sudo password in the local terminal when prompted. Omit `-Interactive` only if unattended sudo already works.

Deploy selects the newest commit on the NAS branch for which the NAS can read both images. Pass `-Revision <full-commit-sha>` to select a specific commit. The archive and both images come from the selected revision.

The initial stack uses local sandbox mail capture and disables payments and external workers. Apps and PostgreSQL have no published ports. The HTTPS gateway binds to NAS loopback on port 14443.

If the NAS disables OpenSSH forwarding by default, an administrator can run `./scripts/nas-staging.ps1 -Target <user>@<nas> -Action EnableTunnel` once from the staging SSH account. It validates and reloads the NAS SSH service with a drop-in allowing that account to forward only to `127.0.0.1:14443`. Remove `/etc/ssh/sshd_config.d/99-nfc-nas-staging.conf` and reload `ssh.service` to revoke the exception.

Run `./scripts/nas-staging.ps1 -Target <user>@<nas> -Action Tunnel` to forward HTTPS to port 443 on the Windows loopback address. The script copies the staging CA's public certificate over verified SSH and prints its path. Keep the terminal open to keep the tunnel alive. Resolve `tapkin.staging.test`, `kosykin.staging.test` and `assistant.staging.test` to `127.0.0.1` on the client and trust the supplied CA in the browser you use for staging. You can verify an endpoint without changing browser trust or DNS using `curl.exe --cacert <certificate-path> --resolve tapkin.staging.test:443:127.0.0.1 https://tapkin.staging.test/api/health/ready`. Azure deploy jobs and production DNS are independent of this flow.

On Windows, use `-Action OpenBrowser` to open the three sites in a dedicated Chrome or Edge profile with local name resolution. On first use, the action asks before adding the staging CA to the current user's Windows trust store. Closing the tunnel leaves that certificate in the store. To remove it later, use the certificate manager for the current user and match its displayed thumbprint.

## Optional Cloudflare private access

Use a Cloudflare Zero Trust Free organization and a remotely managed tunnel dedicated to NAS staging. Cloudflare One Client in Traffic and DNS mode provides private access away from home. Create only **Private hostname** routes on this connector. The existing GoDaddy records and nameservers continue serving Azure. [Private hostname routes](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/private-net/cloudflared/connect-private-hostname/)

1. Restrict device enrollment to the staging testers and enable the Gateway TCP and UDP proxy. In the dedicated staging organization, add a Gateway network Allow policy matching the three exact SNI values on TCP 443 and only the approved identities. Follow it with a Block policy for the organization's initial resolved IP ranges so other tunnel connections are denied. Keep those ranges within Cloudflare One Client's split tunnel routes. Leave Gateway TLS decryption disabled so browsers validate the NAS certificate directly. [Private hostname policies](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/private-net/cloudflared/connect-private-hostname/#3-recommended-filter-network-traffic-with-gateway) · [Split Tunnels](https://developers.cloudflare.com/cloudflare-one/team-and-resources/devices/cloudflare-one-client/configure/route-traffic/split-tunnels/)
2. Create the remotely managed staging tunnel. From the NAS worktree, run `./scripts/nas-staging.ps1 -Target <user>@<nas> -Action Deploy -Interactive -Cloudflare` against a revision with published NAS images. Enter the tunnel token at the hidden terminal prompt after sudo. The NAS stores it in a separate read-only container mount.
3. On the connected tunnel, add private hostname routes for `nas-staging.tapkin.com.au`, `nas-staging.kosykin.com.au` and `asistentes-staging.tapkin.com.au`. The connector resolves these names through Docker DNS on its dedicated gateway network. Do not create an IPv4 range route or a Published application route on this tunnel.
4. On a device enrolled through Cloudflare One Client, open the hostnames using the staging gateway CA. Use the CA already exported by the SSH helper on Windows or trust it in the authorized test browser on another device. Confirm the three URLs on a connection outside the home and verify that an unenrolled or unauthorized device cannot reach staging. The usual SSH browser command still works on the LAN and discovers the active hostnames from the gateway.

## Content transfer

Run `psql -X -W -d 'service=azure-readonly' -f scripts/nas-content-inventory.sql` with a local libpq service configured for a read-only Azure role over verified TLS. The inventory returns counts without selecting customer or workspace details. Record the counts and compare them after importing approved content.

- Use the storefront release export and preview per store. It includes products, variants, CMS pages, sections and supported images. Review configuration values and rewrite production URLs, sender addresses, pixels and provider references before import. Inventory videos, promotion records, experience settings and loose media separately.
- For assistants, select approved workspace settings, published prompts, knowledge and reviewed source resources. Assign fresh local owners and generate new widget identifiers. Exclude conversations, sessions, OAuth accounts, social connections, queued events, payment identifiers, campaigns and trading records.
- Use a temporary isolated destination for the first import. Compare slugs, SKUs, prices, page counts, image checksums and ownership. Use staging-only accounts and test NFC tags. Preserve production NFC IDs, URLs and peppers in Azure.

## Backup and operations

Use a custom-format `pg_dump` per database with a matching copy of its media directory. Stop the relevant service for an application-consistent copy. Keep encrypted copies and checksums off the NAS and test restores in a disposable database. The legacy `scripts/backup.sh` and `scripts/restore.sh` expect the development Compose layout.

Measure memory, swap, CPU and free disk after smoke tests and again after importing content. Preserve the bind mounts and secrets across redeployments. Monitor database TLS certificate expiry and check readiness for all three services after a restart.
