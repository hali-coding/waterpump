# Installing with one command

[← back to README](../README.md)

```bash
curl -fsSL https://deploy.halicode.com/waterpump.sh | bash        # user service, runs as you
curl -fsSL https://deploy.halicode.com/waterpump.sh | sudo bash   # system service, dedicated account
```

The script downloads a release, checks it against the release's `SHA256SUMS`,
installs the [systemd service](service.md) and turns on HTTPS with a
self-signed certificate and a local admin login. It asks for the admin
password on the terminal. It is `install/waterpump.sh` in the repository,
attached to each release, so it installs the release it came with.

It checks the host before it changes anything. If a check fails, it lists every
problem with the command that fixes it, then stops. It never installs
around a problem.

## What it checks

On every host:

- Linux with systemd, `/usr/bin/python3` at 3.10 or newer (the units run that
  exact path), and `tar`, `sha256sum`, `systemctl`.
- An LXD or Incus socket. If both daemons are present, it refuses until you
  name one with `WATERPUMP_FLAVOR`, because waterpump would otherwise use
  whichever it finds first. Ubuntu's `lxd-installer` placeholder socket is
  ignored and never connected to, since connecting to it installs the LXD
  snap. When it is present, the unit is pinned to Incus.
- Port 8099 is free, or is held by this installer's own service (an upgrade).
- An existing unit runs from this installer's directory. A unit from a
  checkout or another path must be removed first with its own
  `install-service.sh --uninstall`. Your data is kept.

As a user, it also checks:

- This session can use the daemon socket and the daemon trusts it.
- **Your systemd user manager can use it too.** The manager gets its groups
  when it starts, so after `usermod -aG lxd` it stays outside the group until
  `sudo systemctl restart user@$(id -u)` or a reboot. A fresh login is not
  enough. This is the most common reason for a service that cannot reach the
  daemon.
- The user manager is reachable. Log in over ssh or a console, not
  `su`/`sudo -u`.
- Lingering is on (`sudo loginctl enable-linger $USER`), so the service runs
  with nobody logged in and starts at boot.

As root, it checks that the daemon's admin group exists. It creates the
`waterpump` system account in that group, as `install-service.sh --system`
does.

Then it runs the downloaded `waterpump status` **as the service will run**:
inside your user manager (`systemd-run --user`), or as the `waterpump`
account. A permission problem shows up there, before the unit is installed,
not later as a crash loop.

## Where things go

| | user | root |
| --- | --- | --- |
| program | `~/.local/lib/waterpump/<version>`, `current` → it | `/opt/waterpump/<version>`, `current` → it |
| unit | `~/.config/systemd/user/waterpump.service` | `/etc/systemd/system/waterpump.service` |
| state | `~/.local/share/waterpump` | `/var/lib/waterpump/.local/share/waterpump` |

The unit runs `.../current/waterpump`. An upgrade unpacks the new version
beside the old one and moves `current` only after the new version has passed
the checks. If the new version does not come up, `current` goes back to the
old one. The running version and the one before it are kept.

## Re-running

Re-running the script upgrades to the release it names and restarts the
service. A node that is already configured keeps its logins, certificate and
address, so the script does not ask for a password.

## Options

Set these in the environment, after the pipe: `curl ... | WATERPUMP_FLAVOR=incus bash`.

| Variable | Default | |
| --- | --- | --- |
| `WATERPUMP_VERSION` | the release the script came with | install another release, e.g. `0.12.0` |
| `WATERPUMP_ADMIN` | your user name (`admin` as root) | the admin account to create |
| `WATERPUMP_PASSWORD` | asked on the terminal | for unattended installs; at least 8 characters |
| `WATERPUMP_HOST` | `0.0.0.0` | where to listen once configured; `127.0.0.1` keeps it to this host |
| `WATERPUMP_FLAVOR` | | `lxd` or `incus`, required when both are present |
| `WATERPUMP_BASE_URL` | GitHub releases | where `v<version>/waterpump-<version>.tar.gz` is fetched from (testing) |

## Removing it

```bash
~/.local/lib/waterpump/current/systemd/install-service.sh --uninstall
sudo /opt/waterpump/current/systemd/install-service.sh --system --uninstall
```

Both remove the unit and leave the state. Delete the program directory and
the state directory yourself if you want them gone.

## Publishing

The release workflow stamps the version into the script and attaches it to
the release as `waterpump.sh`, next to the archives and in `SHA256SUMS`.
It then uploads the same file to the root of the R2 bucket behind
deploy.halicode.com, which is the short URL. The bucket is shared with
other projects' deploy scripts; the workflow writes only `waterpump.sh`.
It needs these repository settings, and a release fails at that step without
them rather than leaving the short URL on the previous version:

| Name | Kind | Value |
|---|---|---|
| `CLOUDFLARE_API_TOKEN` | secret | an API token with Account → Workers R2 Storage → Edit |
| `CLOUDFLARE_ACCOUNT_ID` | secret | the account that holds the bucket |
| `R2_BUCKET` | variable | the bucket's name |

The upload is `wrangler r2 object put`, run through `npx` at a pinned
version. The object is served as `text/plain` with `Cache-Control:
no-cache`, so a new release is on the short URL as soon as the workflow
finishes. To install one particular release, use its own copy, which also
installs that release:

```bash
curl -fsSL https://github.com/hali-coding/waterpump/releases/download/v0.12.0/waterpump.sh | bash
```

Releases from before the installer have no `waterpump.sh`. Until the first
release that has one, the short URL returns 404.
