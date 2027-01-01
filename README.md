# credfeto-ssh-key-mgr

SSH Key Manager: a POSIX shell script that manages per-host SSH keys and their entries in `~/.ssh/config`.

Each host gets its own key pair (post-quantum by default, see [Key Algorithm](#key-algorithm)) named `id_<host>` stored in `~/.ssh/`. The script keeps `~/.ssh/config` in sync so SSH automatically uses the correct identity file for each host.

## Build Status

| Branch  | Status                                                                                                                                                                                                                                        |
| ------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| main    | [![Build: Pre-Release](https://github.com/credfeto/credfeto-ssh-key-mgr/actions/workflows/build-and-publish-pre-release.yml/badge.svg)](https://github.com/credfeto/credfeto-ssh-key-mgr/actions/workflows/build-and-publish-pre-release.yml) |
| release | [![Build: Release](https://github.com/credfeto/credfeto-ssh-key-mgr/actions/workflows/build-and-publish-release.yml/badge.svg)](https://github.com/credfeto/credfeto-ssh-key-mgr/actions/workflows/build-and-publish-release.yml)             |

## Prerequisites

- A POSIX-compatible shell (`/bin/sh`)
- `ssh-keygen` at `/bin/ssh-keygen`
- `cut` at `/bin/cut`
- `grep` at `/bin/grep`
- `ssh-add` (only required for the `use` subcommand)
- A running `ssh-agent` (only required for the `use` subcommand)

## Installation

Copy or symlink `ssh-key-mgr` to a directory on your `PATH`, for example:

```sh
cp ssh-key-mgr ~/.local/bin/ssh-key-mgr
chmod +x ~/.local/bin/ssh-key-mgr
```

On first run the script creates `~/.ssh/` (mode `700`) and a default `~/.ssh/config` (mode `600`) if either does not already exist. The generated config disables password authentication, enables public key authentication, and sets `IdentitiesOnly yes` so only the host-specific key is offered.

## Usage

```text
ssh-key-mgr <subcommand> [options]
```

### create

Generate a new SSH key pair for a host and add it to `~/.ssh/config`. The key algorithm is chosen as described in [Key Algorithm](#key-algorithm).

```sh
ssh-key-mgr create --host <host> --comment <comment> [--password] [--no-password] [--user <user>] [--algorithm <algorithm>]
```

| Option | Required | Description |
| --- | --- | --- |
| `--host <host>` | Yes | Hostname to create the key for. The key is stored as `~/.ssh/id_<host>`. |
| `--comment <comment>` | No | Key comment embedded in the public key. Defaults to `<host> for <user>@<hostname>`. |
| `--password` | No | Prompt for a passphrase to protect the key. Without it the key has no passphrase. |
| `--no-password` | No | Generate the key without a passphrase. This is the default, so the flag is accepted for compatibility. |
| `--user <user>` | No | User to register the key under on the key server. Defaults to `$USER`. Only used when `KEYS_SERVER_URL` is set. |
| `--algorithm <algorithm>` | No | Key algorithm: `mldsa87-p384`, `mldsa44-ed25519`, `ecdsa-p384`, `ecdsa-p521` or `ed25519`. Overrides `key-mgr.conf` and `SSH_KEY_ALGORITHM`. |

After generation the public key is printed to stdout. If `KEYS_SERVER_URL` is set, the new key is automatically uploaded to the key server. If the upload fails, a warning is printed but the local key and config entry are retained.

### alias

Add an additional hostname to an existing host's `~/.ssh/config` entry so that it reuses the same key.

```sh
ssh-key-mgr alias --host <host> --additional-host <additional-host>
```

| Option | Required | Description |
| --- | --- | --- |
| `--host <host>` | Yes | The existing host whose key will be reused. |
| `--additional-host <additional-host>` | Yes | The new hostname to associate with that key. |

### revoke

Revoke an SSH key by moving both key files into `~/.ssh/old/` with a `.revoked` suffix and removing the host entry from `~/.ssh/config`.

```sh
ssh-key-mgr revoke --host <host> [--user <user>]
```

| Option | Required | Description |
| --- | --- | --- |
| `--host <host>` | Yes | Hostname whose key is to be revoked. |
| `--user <user>` | No | User to remove the key for on the key server. Defaults to `$USER`. Only used when `KEYS_SERVER_URL` is set. |

The old key files are retained in `~/.ssh/old/` so they can be recovered if needed, though they should not be reused.

If `KEYS_SERVER_URL` is set and a `.keyserver-id` file exists for the host, the key is removed from the key server before the local files are moved. The key server step is skipped with a warning if `KEYS_SERVER_URL` is unset, `curl`/`jq` are unavailable, or no `.keyserver-id` file is present; the local revoke operation always completes.

If the key server removal fails (a curl error, a non-2xx response, an invalid challenge or namespace, or a signing failure), the local revoke still completes, but the key ID is saved as `~/.ssh/old/id_<host>.revoked.keyserver-id` beside the revoked key and the command exits non-zero with the [`retry-removal`](#retry-removal) command to run.

### rotate

Replace an existing host key with a freshly generated one. The old key pair is moved to `~/.ssh/old/` before the new key is written.

```sh
ssh-key-mgr rotate --host <host> --comment <comment> [--password] [--no-password] [--user <user>] [--algorithm <algorithm>]
```

| Option | Required | Description |
| --- | --- | --- |
| `--host <host>` | Yes | Hostname whose key is to be rotated. |
| `--comment <comment>` | Yes | Key comment for the new public key. |
| `--password` | No | Prompt for a passphrase to protect the replacement key. Without it the key has no passphrase. |
| `--no-password` | No | Generate the replacement key without a passphrase. This is the default, so the flag is accepted for compatibility. |
| `--user <user>` | No | User to update the key for on the key server. Defaults to `$USER`. Only used when `KEYS_SERVER_URL` is set. |
| `--algorithm <algorithm>` | No | Key algorithm for the new key, as for `create`. |

After rotation the new public key is printed to stdout.

If `KEYS_SERVER_URL` is set, the old key is removed from the key server (signed with the old private key, before it is moved) and the new key is uploaded. The upload is skipped with a warning if it cannot complete, and a failed removal is handled as described below; the local rotate operation always completes.

If removing the old key from the key server fails, its key ID is saved as `~/.ssh/old/id_<host>.old.keyserver-id` beside the retired key, so the new key's ID cannot overwrite it, and the command exits non-zero with the [`retry-removal`](#retry-removal) command to run.

### retry-removal

Retry removing retired keys that `rotate` or `revoke` could not remove from the key server. Each saved key ID is removed with a delete request signed by the retired private key saved beside it, and the saved key ID is deleted once the server confirms the removal.

```sh
ssh-key-mgr retry-removal --host <host> [--user <user>]
```

| Option | Required | Description |
| --- | --- | --- |
| `--host <host>` | Yes | Host name in the retired key's file name (`id_<host>`), as shown in the `rotate` or `revoke` warning. |
| `--user <user>` | No | User the key is registered under on the server. Defaults to `$USER`. |

The `KEYS_SERVER_URL` environment variable must be set, and `curl` and `jq` must be installed. The command exits non-zero if no retired key for the host is waiting for removal, or if any removal fails; a failed removal keeps its saved key ID so it can be retried again.

### show

Print the public key for a host to stdout.

```sh
ssh-key-mgr show --host <host>
```

| Option | Required | Description |
| --- | --- | --- |
| `--host <host>` | Yes | Hostname whose public key to display. |

### use

Unlock a host's private key and add it to the running `ssh-agent`.

```sh
ssh-key-mgr use --host <host>
```

| Option | Required | Description |
| --- | --- | --- |
| `--host <host>` | Yes | Hostname whose key to load into the agent. |

The `SSH_AUTH_SOCK` environment variable must be set and an `ssh-agent` must be running. To enable the user-level agent on systemd systems:

```sh
systemctl enable --now --user ssh-agent.service
```

After loading, the public key and the full list of keys currently held by the agent are printed.

### import

Import an existing key pair for a host. Both the private key and its `.pub` companion must exist at the source path.

```sh
ssh-key-mgr import --host <host> --source <path-to-private-key>
```

| Option | Required | Description |
| --- | --- | --- |
| `--host <host>` | Yes | Hostname to associate with the imported key. |
| `--source <path>` | Yes | Path to the existing private key file. The public key is expected at `<path>.pub`. |

The key pair is copied to `~/.ssh/id_<host>` and a host entry is added to `~/.ssh/config`.

### upload

Upload an already-installed public key to a [credfeto-ssh-key-server](https://github.com/credfeto/credfeto-ssh-key-server) instance. The key must already exist locally; this command does not create or modify any local key files.

```sh
ssh-key-mgr upload --host <host> [--user <user>]
```

| Option | Required | Description |
| --- | --- | --- |
| `--host <host>` | Yes | Hostname whose public key to upload. Reads `~/.ssh/id_<host>.pub`. |
| `--user <user>` | No | User to register the key under on the server. Defaults to `$USER`. |

The `KEYS_SERVER_URL` environment variable must be set to the base URL of the key server (see [Key Server Integration](#key-server-integration)).

The server accepts `ssh-mldsa44-ed25519`, `ssh-mldsa87-p384`, `ecdsa-sha2-nistp384`, `ecdsa-sha2-nistp521`, `ssh-ed25519` and `sk-ssh-ed25519@openssh.com` keys. Post-quantum and ECDSA keys need a key server version that accepts them. The command fails fast with a clear message if the key type is not supported.

The key ID returned by the server is stored in `~/.ssh/id_<host>.keyserver-id` for use by future `rotate` and `revoke` operations.

### audit

Report the algorithm and fingerprint of every key pair currently installed in `~/.ssh/`.

```sh
ssh-key-mgr audit
```

No options. The command also warns if a default `id_rsa` or `id_ed25519` key is present, since those are not managed by `ssh-key-mgr`.

## Key Storage

| Path | Purpose |
| --- | --- |
| `~/.ssh/id_<host>` | Private key for `<host>` |
| `~/.ssh/id_<host>.pub` | Public key for `<host>` |
| `~/.ssh/old/id_<host>.old` | Superseded private key after `rotate` |
| `~/.ssh/old/id_<host>.old.pub` | Superseded public key after `rotate` |
| `~/.ssh/old/id_<host>.revoked` | Revoked private key after `revoke` |
| `~/.ssh/old/id_<host>.revoked.pub` | Revoked public key after `revoke` |
| `~/.ssh/old/id_<host>.old.keyserver-id` | Key server ID of a rotated key that could not be removed from the key server |
| `~/.ssh/old/id_<host>.revoked.keyserver-id` | Key server ID of a revoked key that could not be removed from the key server |
| `~/.ssh/id_<host>.keyserver-id` | Key server UUID stored after a successful `upload` |

When a retired key name is already in use, the new retired key, public key and saved key ID get a UTC timestamp suffix, such as `~/.ssh/old/id_<host>.old.20260101T120000Z`, so a retired key is never overwritten.

## Key Server Integration

`ssh-key-mgr` can push public keys to a [credfeto-ssh-key-server](https://github.com/credfeto/credfeto-ssh-key-server) instance. Set the `KEYS_SERVER_URL` environment variable to enable this:

```sh
export KEYS_SERVER_URL=https://keys.markridgwell.com
```

The `upload` subcommand uses a challenge-response mechanism to prove possession of the private key before the server accepts the public key. It requires `curl` and `jq`.

The key server's challenge names the namespace the challenge is signed in. `ssh-key-mgr` only signs in the `ssh-key-server-v1` namespace, or in the namespace given by the `KEYS_SERVER_NAMESPACE` environment variable when it is set, so a server cannot obtain a signature that is valid for another purpose (for example a git commit signature). An upload with any other namespace fails, and a revoke or rotate does not sign the server removal, saves the key ID for `retry-removal` and exits non-zero.

Once the key server is running and `KEYS_SERVER_URL` is set, `sshd` on each managed host can be configured to fetch authorised keys directly from the server:

```text
AuthorizedKeysCommand /usr/bin/curl -sf https://keys.markridgwell.com/keys/%H/%u
AuthorizedKeysCommandUser nobody
```

## Key Algorithm

New keys use the first of these that gives an algorithm:

1. `--algorithm <algorithm>` on `create` or `rotate`.
2. The first matching line in `~/.ssh/key-mgr.conf`.
3. The `SSH_KEY_ALGORITHM` environment variable.
4. The strongest post-quantum hybrid that the local OpenSSH lists in `ssh -Q key`: `mldsa87-p384` (OpenSSH 10.7+), then `mldsa44-ed25519` (OpenSSH 10.6+). If it has neither, `ecdsa-p384` is used and a warning is printed. Ed25519 is never picked silently.

| Algorithm | `ssh-keygen` arguments | Public key type |
| --- | --- | --- |
| `mldsa87-p384` | `-t mldsa87-p384` | `ssh-mldsa87-p384` |
| `mldsa44-ed25519` | `-t mldsa44-ed25519` | `ssh-mldsa44-ed25519` |
| `ecdsa-p384` | `-t ecdsa -b 384` | `ecdsa-sha2-nistp384` |
| `ecdsa-p521` | `-t ecdsa -b 521` | `ecdsa-sha2-nistp521` |
| `ed25519` | `-t ed25519` | `ssh-ed25519` |

`~/.ssh/key-mgr.conf` sets the algorithm per host, for hosts that cannot use post-quantum keys yet. Each line is a host glob and an algorithm; blank lines and `#` comments are ignored, and the first matching line wins:

```text
# MikroTik RouterOS and GitHub only take Ed25519 today
*.mikrotik.lan ed25519
github.com     ed25519
```

A post-quantum algorithm the local OpenSSH does not support is refused. Every key is written in the OpenSSH format with **1500 bcrypt KDF rounds** for passphrase-protected keys.

## Changelog

View [changelog](CHANGELOG.md)

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md)

## Security

See [SECURITY.md](SECURITY.md)

## Contributors

<!-- ALL-CONTRIBUTORS-LIST:START - Do not remove or modify this section -->
<!-- prettier-ignore-start -->
<!-- markdownlint-disable -->

<!-- markdownlint-restore -->
<!-- prettier-ignore-end -->

<!-- ALL-CONTRIBUTORS-LIST:END -->
