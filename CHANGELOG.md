# Changelog
All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

<!--
Please ADD ALL Changes to the UNRELEASED SECTION and not a specific release
-->

## [Unreleased]
### Security
- Pin GitHub Actions uses: references to commit SHA instead of tag (#41)
- Restrict key server upload and removal signing to the expected namespace and challenge format
### Added
- Default to post-quantum keys, with --algorithm and per-host overrides in key-mgr.conf
- PKGBUILD for Arch Linux packaging via makepkg
- upload subcommand to push an existing key to the key server with challenge-response authentication
- Auto-upload new key to credfeto-ssh-key-server on create
- Remove old key from credfeto-ssh-key-server on rotate or revoke
- Add --user flag to rotate and revoke subcommands for key server integration
- Bats unit tests covering all subcommands
- CI workflow to run bats tests on every push and pull request
- GitHub Actions workflow to build Arch Linux package using makepkg in an archlinux:latest container
- Automated PKGBUILD version and sha256sums update in CI via update-pkgbuild composite action
- install script to symlink the ssh-key-mgr binary into /usr/local/bin
### Fixed
- Corrected broken #output-helpers cross-reference in github-workflows.instructions.md
- open_port_for_private_networks example no longer reloads firewall-cmd; callers must reload
- die() now correctly writes to stderr so error messages are not captured by stdout pipelines
- removed spurious debug echo in create that printed the ssh-keygen command line to stdout
- IFS='\\n' no-op assignments in alias and revoke subcommands replaced with correct IFS handling
- removed unused BASEDIR variable
- import subcommand was copying the public key to the private key path
- audit subcommand incorrectly exited non-zero when no default SSH key files existed
- upload/rotate/revoke errors now include the key server's HTTP status code and response body
- upload and remove pass the request body via a temp file, so HTTP_STATUS/HTTP_BODY are not stale
- Auto-generated key comments use `hostnamectl --static` for the hostname, failing if unavailable
- Set persist-credentials: false on checkout steps in own workflows (#71)
- upload and server key removal work when curl cannot read the temp directory (#75)
- curl failures report curl's exit code instead of saying the server could not be reached (#75)
- revoke and rotate warn and skip server removal when the delete challenge has no namespace (#78)
- a failed signing during upload no longer leaves a signature temp file behind (#79)
- Challenge temp files are removed when the passphrase prompt is interrupted
- rotate/revoke exit non-zero, keeping the key id for retry-removal, if server removal fails (#81)
- Keys are passwordless by default for create and rotate; --password prompts (#77)
### Changed
- die() must output to stderr so error messages are not swallowed by stdout pipelines
- Replaced bare echo/printf calls with die/success/info output helpers for consistent output
- Key server warnings are now written to stderr instead of stdout
### Deprecated
### Removed
### Deployment Changes

<!--
Releases that have at least been deployed to staging, BUT NOT necessarily released to live.  Changes should be moved from [Unreleased] into here as they are merged into the appropriate release branch
-->

## [0.0.0] - Project created