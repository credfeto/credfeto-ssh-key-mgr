#!/usr/bin/env bats

# Tests for ssh-key-mgr; uses a temporary directory as $HOME so
# the real ~/.ssh is never touched.

# bats `run` sets status/output in the test's own scope; shellcheck misreads the @test blocks as subshells
# shellcheck disable=SC2030,SC2031

bats_require_minimum_version 1.5.0

SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/ssh-key-mgr"

setup() {
    # Redirect HOME to a temporary directory so the script initialises
    # its own fresh ~/.ssh tree without touching the real one.
    export HOME="$BATS_TEST_TMPDIR/home"
    mkdir -p "$HOME"
    unset KEYS_SERVER_URL
    unset SSH_AUTH_SOCK
    # Ed25519 keys are quick to make and work with every OpenSSH; the key
    # algorithm tests unset this to exercise the detected default
    export SSH_KEY_ALGORITHM=ed25519
}

# Puts a stub ssh first on PATH whose `ssh -Q key` lists only the given key
# types, so the detected default can be tested on any OpenSSH
use_stub_ssh_key_types() {
    mkdir -p "$BATS_TEST_TMPDIR/ssh-stub"
    printf '%s\n' "$@" > "$BATS_TEST_TMPDIR/ssh-stub/types"
    cat > "$BATS_TEST_TMPDIR/ssh-stub/ssh" <<STUB
#!/bin/sh
[ "\$1" = "-Q" ] && [ "\$2" = "key" ] && cat "$BATS_TEST_TMPDIR/ssh-stub/types" && exit 0
exit 1
STUB
    chmod +x "$BATS_TEST_TMPDIR/ssh-stub/ssh"
    export PATH="$BATS_TEST_TMPDIR/ssh-stub:$PATH"
}

# Skips the test unless the real OpenSSH supports the key type
require_key_type() {
    ssh -Q key 2>/dev/null | grep -qx "$1" || skip "this OpenSSH does not support $1"
}

key_type_of() {
    cut -d' ' -f1 "$HOME/.ssh/id_$1.pub"
}

teardown() {
    true
}

# Puts a stub curl first on PATH and points the script at a fake key server.
# The stub only reads stdin when told to with `--data-binary @-`, and records
# whether stdin was a pipe, so a body sent any other way is not recorded.
# Challenge requests and the upload/delete request are recorded separately.
# A <kind>.<method>.{status,response,exit} file, such as request.DELETE.status,
# overrides <kind>.<file> for that HTTP method only, and each request's args,
# body and URLs are also recorded under <kind>.<method>.
use_stub_key_server() {
    export STUB_DIR="$BATS_TEST_TMPDIR/stub"
    mkdir -p "$STUB_DIR/bin"
    cat > "$STUB_DIR/bin/curl" <<'STUB'
#!/bin/sh
KIND=request
METHOD=GET
PREVIOUS=
READ_STDIN=0
for ARG in "$@"; do
    case "$ARG" in
        http*challenge) KIND=challenge ;;
    esac
    [ "$PREVIOUS" = "-X" ] && METHOD=$ARG
    [ "$PREVIOUS" = "--data-binary" ] && [ "$ARG" = "@-" ] && READ_STDIN=1
    PREVIOUS=$ARG
done
stub_file() {
    if [ -f "$STUB_DIR/$KIND.$METHOD.$1" ]; then
        printf '%s' "$STUB_DIR/$KIND.$METHOD.$1"
    else
        printf '%s' "$STUB_DIR/$KIND.$1"
    fi
}
printf '%s\n' "$@" > "$STUB_DIR/$KIND.args"
cp "$STUB_DIR/$KIND.args" "$STUB_DIR/$KIND.$METHOD.args"
printf '%s\n' "$@" | grep '^http' >> "$STUB_DIR/$KIND.$METHOD.urls"
if [ "$READ_STDIN" -eq 1 ]; then
    [ -p /dev/stdin ] && touch "$STUB_DIR/$KIND.piped"
    cat > "$STUB_DIR/$KIND.stdin"
    cp "$STUB_DIR/$KIND.stdin" "$STUB_DIR/$KIND.$METHOD.stdin"
fi
if [ -f "$(stub_file exit)" ]; then
    printf '\n000'
    exit "$(cat "$(stub_file exit)")"
fi
cat "$(stub_file response)"
printf '\n%s' "$(cat "$(stub_file status)")"
STUB
    chmod +x "$STUB_DIR/bin/curl"
    export PATH="$STUB_DIR/bin:$PATH"

    # Characters that a shell, printf or JSON could mangle
    CHALLENGE='100%s "quoted" \n * challenge'
    jq -n --arg challenge "$CHALLENGE" \
        '{"challenge":$challenge,"namespace":"ssh-key-server-v1"}' > "$STUB_DIR/challenge.response"
    echo 200 > "$STUB_DIR/challenge.status"
    echo '{"keyId":"key-123"}' > "$STUB_DIR/request.response"
    echo 200 > "$STUB_DIR/request.status"
    export KEYS_SERVER_URL="http://keyserver.invalid"
}

assert_request_pipes_signed_challenge() {
    [ -f "$STUB_DIR/request.piped" ]
    grep -qx "Content-Type: application/json" "$STUB_DIR/request.args"
    [ "$(grep '^@' "$STUB_DIR/request.args")" = "@-" ]
    run ! grep -q "signature" "$STUB_DIR/request.args"
    [ "$(jq -r '.challenge' "$STUB_DIR/request.stdin")" = "$CHALLENGE" ]
    jq -j '.signature' "$STUB_DIR/request.stdin" > "$STUB_DIR/signature"
    printf '%s' "$CHALLENGE" | ssh-keygen -Y check-novalidate -n ssh-key-server-v1 -s "$STUB_DIR/signature"
}

# ---------------------------------------------------------------------------
# Dispatcher: no action / help
# ---------------------------------------------------------------------------

@test "no arguments prints error and exits non-zero" {
    run "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "No action specified" ]]
}

@test "help action prints usage" {
    run "$SCRIPT" help
    [ "$status" -eq 0 ]
    [[ "$output" =~ "SSH Key manager" ]]
}

@test "--help flag prints usage" {
    run "$SCRIPT" --help
    [ "$status" -eq 0 ]
    [[ "$output" =~ "SSH Key manager" ]]
}

@test "--? flag prints usage" {
    run "$SCRIPT" --?
    [ "$status" -eq 0 ]
    [[ "$output" =~ "SSH Key manager" ]]
}

@test "unknown action exits non-zero" {
    run "$SCRIPT" unknownaction
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Unknown action" ]]
}

# ---------------------------------------------------------------------------
# create
# ---------------------------------------------------------------------------

@test "create without --host exits non-zero" {
    run "$SCRIPT" create --comment "Test"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--host not specified" ]]
}

@test "create with valid host creates key files and config entry" {
    run "$SCRIPT" create --host testhost.example.com --comment "Test key"
    [ "$status" -eq 0 ]
    [ -f "$HOME/.ssh/id_testhost.example.com" ]
    [ -f "$HOME/.ssh/id_testhost.example.com.pub" ]
    grep -q "Host testhost.example.com" "$HOME/.ssh/config"
}

# Puts a stub ssh-keygen first on PATH that records its arguments, so the passphrase handling can be tested
use_recording_ssh_keygen() {
    REAL_KEYGEN=$(command -v ssh-keygen)
    mkdir -p "$BATS_TEST_TMPDIR/keygen-stub"
    cat > "$BATS_TEST_TMPDIR/keygen-stub/ssh-keygen" <<STUB
#!/bin/sh
printf '%s\\n' "\$*" >> "$BATS_TEST_TMPDIR/keygen-args"
exec "$REAL_KEYGEN" "\$@"
STUB
    chmod +x "$BATS_TEST_TMPDIR/keygen-stub/ssh-keygen"
    export PATH="$BATS_TEST_TMPDIR/keygen-stub:$PATH"
}

@test "create makes a key without a passphrase by default" {
    run "$SCRIPT" create --host nopass.example.com --comment "Default"
    [ "$status" -eq 0 ]
    run ssh-keygen -y -P "" -f "$HOME/.ssh/id_nopass.example.com"
    [ "$status" -eq 0 ]
}

@test "create --no-password makes a key without a passphrase" {
    run "$SCRIPT" create --host nopass2.example.com --comment "Explicit" --no-password
    [ "$status" -eq 0 ]
    run ssh-keygen -y -P "" -f "$HOME/.ssh/id_nopass2.example.com"
    [ "$status" -eq 0 ]
}

@test "create --password does not pass an empty passphrase to ssh-keygen" {
    use_recording_ssh_keygen
    run "$SCRIPT" create --host withpass.example.com --comment "Prompt" --password </dev/null
    [ -f "$BATS_TEST_TMPDIR/keygen-args" ]
    run grep -c -e '-P ' "$BATS_TEST_TMPDIR/keygen-args"
    [ "$output" = "0" ]
}

@test "create without --password passes an empty passphrase to ssh-keygen" {
    use_recording_ssh_keygen
    run "$SCRIPT" create --host defpass.example.com --comment "Default"
    [ "$status" -eq 0 ]
    grep -q -e '-P ' "$BATS_TEST_TMPDIR/keygen-args"
}

@test "rotate makes a key without a passphrase by default" {
    "$SCRIPT" create --host rotnopass.example.com --comment "Original"
    run "$SCRIPT" rotate --host rotnopass.example.com --comment "Rotated"
    [ "$status" -eq 0 ]
    run ssh-keygen -y -P "" -f "$HOME/.ssh/id_rotnopass.example.com"
    [ "$status" -eq 0 ]
}

@test "rotate --password does not pass an empty passphrase to ssh-keygen" {
    "$SCRIPT" create --host rotpass.example.com --comment "Original"
    use_recording_ssh_keygen
    run "$SCRIPT" rotate --host rotpass.example.com --comment "Rotated" --password </dev/null
    [ -f "$BATS_TEST_TMPDIR/keygen-args" ]
    run grep -c -e '-P ' "$BATS_TEST_TMPDIR/keygen-args"
    [ "$output" = "0" ]
}

@test "create for existing host exits non-zero" {
    "$SCRIPT" create --host dup.example.com --comment "First key"
    run "$SCRIPT" create --host dup.example.com --comment "Duplicate key"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Host already has key" ]]
}

@test "create skips key server upload when KEYS_SERVER_URL is unset" {
    run "$SCRIPT" create --host noserver.example.com --comment "No server"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "KEYS_SERVER_URL not set" ]]
}

# ---------------------------------------------------------------------------
# show
# ---------------------------------------------------------------------------

@test "show without --host exits non-zero" {
    run "$SCRIPT" show
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--host not specified" ]]
}

@test "show for unknown host exits non-zero" {
    run "$SCRIPT" show --host unknown.example.com
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Could not find host key" ]]
}

@test "show for existing host prints public key" {
    "$SCRIPT" create --host showhost.example.com --comment "Show test"
    run "$SCRIPT" show --host showhost.example.com
    [ "$status" -eq 0 ]
    [[ "$output" =~ "ssh-ed25519" ]]
}

# ---------------------------------------------------------------------------
# revoke
# ---------------------------------------------------------------------------

@test "revoke without --host exits non-zero" {
    run "$SCRIPT" revoke
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--host not specified" ]]
}

@test "revoke for unknown host exits non-zero" {
    run "$SCRIPT" revoke --host unknown.example.com
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Could not find host key" ]]
}

@test "revoke moves key files to old directory and removes config entry" {
    "$SCRIPT" create --host revoke.example.com --comment "Revoke test"
    run "$SCRIPT" revoke --host revoke.example.com
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/.ssh/id_revoke.example.com" ]
    [ ! -f "$HOME/.ssh/id_revoke.example.com.pub" ]
    [ -f "$HOME/.ssh/old/id_revoke.example.com.revoked" ]
    [ -f "$HOME/.ssh/old/id_revoke.example.com.revoked.pub" ]
    run ! grep -q "Host revoke.example.com" "$HOME/.ssh/config"
}

# ---------------------------------------------------------------------------
# rotate
# ---------------------------------------------------------------------------

@test "rotate without --host exits non-zero" {
    run "$SCRIPT" rotate --comment "Test"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--host not specified" ]]
}

@test "rotate without --comment exits non-zero" {
    run "$SCRIPT" rotate --host rotate.example.com
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--comment not specified" ]]
}

@test "rotate for unknown host exits non-zero" {
    run "$SCRIPT" rotate --host unknown.example.com --comment "Rotate test"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Could not find host key" ]]
}

@test "rotate creates new key and backs up old key" {
    "$SCRIPT" create --host rotatehost.example.com --comment "Original key"
    OLD_KEY_CONTENT=$(cat "$HOME/.ssh/id_rotatehost.example.com.pub")
    run "$SCRIPT" rotate --host rotatehost.example.com --comment "Rotated key" --no-password
    [ "$status" -eq 0 ]
    [ -f "$HOME/.ssh/id_rotatehost.example.com" ]
    [ -f "$HOME/.ssh/id_rotatehost.example.com.pub" ]
    [ -f "$HOME/.ssh/old/id_rotatehost.example.com.old" ]
    [ -f "$HOME/.ssh/old/id_rotatehost.example.com.old.pub" ]
    # New key must differ from old key
    NEW_KEY_CONTENT=$(cat "$HOME/.ssh/id_rotatehost.example.com.pub")
    [ "$NEW_KEY_CONTENT" != "$OLD_KEY_CONTENT" ]
}

@test "rotate skips key server when KEYS_SERVER_URL is unset" {
    "$SCRIPT" create --host rotateskip.example.com --comment "Original"
    run "$SCRIPT" rotate --host rotateskip.example.com --comment "Rotated" --no-password
    [ "$status" -eq 0 ]
    [[ "$output" =~ "KEYS_SERVER_URL not set" ]]
}

# ---------------------------------------------------------------------------
# alias
# ---------------------------------------------------------------------------

@test "alias without --host exits non-zero" {
    run "$SCRIPT" alias --additional-host alias.example.com
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--host not specified" ]]
}

@test "alias without --additional-host exits non-zero" {
    run "$SCRIPT" alias --host main.example.com
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--additional-host not specified" ]]
}

@test "alias for unknown host exits non-zero" {
    run "$SCRIPT" alias --host unknown.example.com --additional-host alias.example.com
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Could not find host key" ]]
}

@test "alias adds new hostname to existing host entry" {
    "$SCRIPT" create --host aliasbase.example.com --comment "Alias base"
    run "$SCRIPT" alias --host aliasbase.example.com --additional-host aliasname.example.com
    [ "$status" -eq 0 ]
    grep -q "aliasname.example.com" "$HOME/.ssh/config"
}

@test "alias for already-aliased host exits non-zero" {
    "$SCRIPT" create --host dupaliasbase.example.com --comment "Dup alias base"
    "$SCRIPT" alias --host dupaliasbase.example.com --additional-host dupaliasname.example.com
    run "$SCRIPT" alias --host dupaliasbase.example.com --additional-host dupaliasname.example.com
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Alias already in host" ]]
}

# ---------------------------------------------------------------------------
# import
# ---------------------------------------------------------------------------

@test "import without --host exits non-zero" {
    run "$SCRIPT" import --source /tmp/somekey
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--host not specified" ]]
}

@test "import without --source exits non-zero" {
    run "$SCRIPT" import --host importhost.example.com
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--source not specified" ]]
}

@test "import with missing source file exits non-zero" {
    run "$SCRIPT" import --host importhost.example.com --source /nonexistent/key
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Source private key does not exist" ]]
}

@test "import copies private and public key to ssh dir and adds config entry" {
    # Generate a temporary key pair to use as import source
    SOURCE_DIR="$BATS_TEST_TMPDIR/source"
    mkdir -p "$SOURCE_DIR"
    ssh-keygen -t ed25519 -C "import test" -P "" -f "$SOURCE_DIR/testkey" -q
    run "$SCRIPT" import --host imported.example.com --source "$SOURCE_DIR/testkey"
    [ "$status" -eq 0 ]
    [ -f "$HOME/.ssh/id_imported.example.com" ]
    [ -f "$HOME/.ssh/id_imported.example.com.pub" ]
    grep -q "Host imported.example.com" "$HOME/.ssh/config"
    # Verify the public key destination contains public key content
    grep -q "ssh-ed25519" "$HOME/.ssh/id_imported.example.com.pub"
}

@test "import for host already in config exits non-zero" {
    "$SCRIPT" create --host existingimport.example.com --comment "Existing"
    SOURCE_DIR="$BATS_TEST_TMPDIR/source2"
    mkdir -p "$SOURCE_DIR"
    ssh-keygen -t ed25519 -C "dup import" -P "" -f "$SOURCE_DIR/testkey" -q
    run "$SCRIPT" import --host existingimport.example.com --source "$SOURCE_DIR/testkey"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Host already in the SSH config" ]]
}

# ---------------------------------------------------------------------------
# use
# ---------------------------------------------------------------------------

@test "use without --host exits non-zero" {
    run "$SCRIPT" use
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--host not specified" ]]
}

@test "use without SSH_AUTH_SOCK exits non-zero" {
    "$SCRIPT" create --host usehost.example.com --comment "Use test"
    unset SSH_AUTH_SOCK
    run "$SCRIPT" use --host usehost.example.com
    [ "$status" -ne 0 ]
    [[ "$output" =~ "SSH_AUTH_SOCK not defined" ]]
}

@test "use for unknown host exits non-zero" {
    export SSH_AUTH_SOCK=/tmp/fake-agent.sock
    run "$SCRIPT" use --host unknown.example.com
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Could not find host key" ]]
}

# ---------------------------------------------------------------------------
# upload
# ---------------------------------------------------------------------------

@test "upload without --host exits non-zero" {
    run "$SCRIPT" upload
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--host not specified" ]]
}

@test "upload for unknown host exits non-zero" {
    export KEYS_SERVER_URL="http://localhost:9999"
    run "$SCRIPT" upload --host unknown.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Could not find host key" ]]
}

@test "upload without KEYS_SERVER_URL exits non-zero" {
    "$SCRIPT" create --host uploadhost.example.com --comment "Upload test"
    unset KEYS_SERVER_URL
    run "$SCRIPT" upload --host uploadhost.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" =~ "KEYS_SERVER_URL is not set" ]]
}

@test "upload pipes the signed key to curl and stores the returned key id" {
    "$SCRIPT" create --host up.example.com --comment 'Upload 100%s "quoted" \n test'
    use_stub_key_server
    run "$SCRIPT" upload --host up.example.com --user testuser
    [ "$status" -eq 0 ]
    [ "$(jq -r '.key' "$STUB_DIR/request.stdin")" = "$(cat "$HOME/.ssh/id_up.example.com.pub")" ]
    [ "$(jq -c 'keys' "$STUB_DIR/request.stdin")" = '["challenge","key","signature"]' ]
    assert_request_pipes_signed_challenge
    [ "$(cat "$HOME/.ssh/id_up.example.com.keyserver-id")" = "key-123" ]
}

@test "upload posts to the user's key URL" {
    "$SCRIPT" create --host up.example.com --comment "Upload test"
    use_stub_key_server
    run "$SCRIPT" upload --host up.example.com --user testuser
    [ "$status" -eq 0 ]
    grep -qx "POST" "$STUB_DIR/request.args"
    grep -qx "http://keyserver.invalid/keys/up.example.com/testuser" "$STUB_DIR/request.args"
}

@test "upload reports the status and body of a rejected request" {
    "$SCRIPT" create --host up.example.com --comment "Upload test"
    use_stub_key_server
    echo 403 > "$STUB_DIR/request.status"
    echo "signature rejected" > "$STUB_DIR/request.response"
    run "$SCRIPT" upload --host up.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"(HTTP 403): signature rejected"* ]]
    [ ! -f "$HOME/.ssh/id_up.example.com.keyserver-id" ]
}

@test "upload reports curl's exit code when the upload request fails" {
    "$SCRIPT" create --host up.example.com --comment "Upload test"
    use_stub_key_server
    echo 26 > "$STUB_DIR/request.exit"
    run "$SCRIPT" upload --host up.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"to upload key for up.example.com failed (curl exit code 26)"* ]]
    [ ! -f "$HOME/.ssh/id_up.example.com.keyserver-id" ]
}

@test "upload reports curl's exit code when the challenge request fails" {
    "$SCRIPT" create --host up.example.com --comment "Upload test"
    use_stub_key_server
    echo 7 > "$STUB_DIR/challenge.exit"
    run "$SCRIPT" upload --host up.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"curl request to http://keyserver.invalid failed (curl exit code 7)"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
}

@test "upload refuses to sign when the challenge namespace is not the key server namespace" {
    "$SCRIPT" create --host up.example.com --comment "Upload test"
    use_stub_key_server
    jq -n --arg challenge "$CHALLENGE" \
        '{"challenge":$challenge,"namespace":"git"}' > "$STUB_DIR/challenge.response"
    run "$SCRIPT" upload --host up.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"Key server returned an unexpected namespace"* ]]
    [[ "$output" != *"Signing challenge"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
}

@test "upload leaves no temp files when signing fails after writing a partial signature" {
    "$SCRIPT" create --host up.example.com --comment "Upload test"
    use_stub_key_server
    # Signs nothing: leaves a partial signature beside the file to sign, which
    # is the last argument, and records its path to show where it was written
    cat > "$STUB_DIR/bin/ssh-keygen" <<'STUB'
#!/bin/sh
for ARG in "$@"; do
    SIGN_FILE=$ARG
done
echo "partial" > "$SIGN_FILE.sig"
echo "$SIGN_FILE.sig" > "$STUB_DIR/partial-signature.path"
exit 1
STUB
    chmod +x "$STUB_DIR/bin/ssh-keygen"
    export TMPDIR="$BATS_TEST_TMPDIR/tmp"
    mkdir -p "$TMPDIR"
    run "$SCRIPT" upload --host up.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"ssh-keygen sign failed for up.example.com"* ]]
    [[ "$(cat "$STUB_DIR/partial-signature.path")" == "$TMPDIR/"* ]]
    [ -z "$(ls -A "$TMPDIR")" ]
    [ ! -f "$STUB_DIR/request.args" ]
}

# ---------------------------------------------------------------------------
# key server removal (through revoke)
# ---------------------------------------------------------------------------

create_uploaded_key() {
    "$SCRIPT" create --host rm.example.com --comment "Removal test"
    KEY_ID_FILE="$HOME/.ssh/id_rm.example.com.keyserver-id"
    REVOKED_KEY_ID_FILE="$HOME/.ssh/old/id_rm.example.com.revoked.keyserver-id"
    ROTATED_KEY_ID_FILE="$HOME/.ssh/old/id_rm.example.com.old.keyserver-id"
    echo "key-123" > "$KEY_ID_FILE"
    use_stub_key_server
    # The replacement key gets a different id, so the two ids can be told apart
    echo '{"keyId":"key-456"}' > "$STUB_DIR/request.POST.response"
}

RETRY_COMMAND="retry with: ssh-key-mgr retry-removal --host rm.example.com --user testuser"

# Checks the last DELETE request was signed by the private key matching the
# given public key, not just by some key
assert_delete_signed_by() {
    jq -j '.signature' "$STUB_DIR/request.DELETE.stdin" > "$STUB_DIR/delete.sig"
    printf 'signer %s\n' "$(cut -d' ' -f1,2 "$1")" > "$STUB_DIR/allowed_signers"
    printf '%s' "$CHALLENGE" | ssh-keygen -Y verify -f "$STUB_DIR/allowed_signers" \
        -I signer -n ssh-key-server-v1 -s "$STUB_DIR/delete.sig"
}

assert_revoked_with_key_id_kept() {
    [[ "$output" == *"Retired key for rm.example.com is still on the key server (key id saved in $REVOKED_KEY_ID_FILE)"* ]]
    [[ "$output" == *"$RETRY_COMMAND"* ]]
    [ ! -f "$KEY_ID_FILE" ]
    [ "$(cat "$REVOKED_KEY_ID_FILE")" = "key-123" ]
    [ ! -f "$HOME/.ssh/id_rm.example.com" ]
    [ -f "$HOME/.ssh/old/id_rm.example.com.revoked" ]
    run ! grep -q "Host rm.example.com" "$HOME/.ssh/config"
}

@test "revoke pipes the signed delete request to curl and removes the key id" {
    create_uploaded_key
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -eq 0 ]
    [ "$(jq -c 'keys' "$STUB_DIR/request.stdin")" = '["challenge","signature"]' ]
    assert_request_pipes_signed_challenge
    grep -qx "DELETE" "$STUB_DIR/request.args"
    grep -qx "http://keyserver.invalid/keys/rm.example.com/testuser/key-123" "$STUB_DIR/request.args"
    [ ! -f "$KEY_ID_FILE" ]
    [ ! -f "$REVOKED_KEY_ID_FILE" ]
}

@test "revoke without a stored key id skips the server removal and exits zero" {
    "$SCRIPT" create --host rm.example.com --comment "Removal test"
    use_stub_key_server
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -eq 0 ]
    [[ "$output" == *"no keyId stored for rm.example.com; skipping server removal"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
    [ -z "$(find "$HOME/.ssh/old" -name '*.keyserver-id')" ]
}

@test "revoke exits non-zero and keeps the key id when the server rejects the removal" {
    create_uploaded_key
    echo 500 > "$STUB_DIR/request.status"
    echo "server broke" > "$STUB_DIR/request.response"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"(HTTP 500): server broke"* ]]
    assert_revoked_with_key_id_kept
}

@test "revoke exits non-zero and keeps the key id when the removal request fails in curl" {
    create_uploaded_key
    echo 26 > "$STUB_DIR/request.exit"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"to remove key for rm.example.com failed (curl exit code 26)"* ]]
    assert_revoked_with_key_id_kept
}

@test "revoke exits non-zero and keeps the key id when the challenge request fails in curl" {
    create_uploaded_key
    echo 7 > "$STUB_DIR/challenge.exit"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"curl request to http://keyserver.invalid failed (curl exit code 7)"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
    assert_revoked_with_key_id_kept
}

@test "revoke exits non-zero and keeps the key id when the delete challenge is rejected" {
    create_uploaded_key
    echo 404 > "$STUB_DIR/challenge.status"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"failed to fetch delete challenge (HTTP 404)"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
    assert_revoked_with_key_id_kept
}

@test "revoke exits non-zero and keeps the key id when the delete challenge is missing" {
    create_uploaded_key
    echo '{"namespace":"ssh-key-server-v1"}' > "$STUB_DIR/challenge.response"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"key server returned invalid delete challenge"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
    assert_revoked_with_key_id_kept
}

@test "revoke exits non-zero and keeps the key id when signing the delete challenge fails" {
    create_uploaded_key
    printf '#!/bin/sh\nexit 1\n' > "$STUB_DIR/bin/ssh-keygen"
    chmod +x "$STUB_DIR/bin/ssh-keygen"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"ssh-keygen sign failed for rm.example.com"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
    assert_revoked_with_key_id_kept
}

@test "revoke exits non-zero and keeps the key id when signing produces an empty signature" {
    create_uploaded_key
    # Signs nothing: writes an empty signature beside the file to sign, which is the last argument
    cat > "$STUB_DIR/bin/ssh-keygen" <<'STUB'
#!/bin/sh
for ARG in "$@"; do
    SIGN_FILE=$ARG
done
: > "$SIGN_FILE.sig"
exit 0
STUB
    chmod +x "$STUB_DIR/bin/ssh-keygen"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"ssh-keygen produced empty signature for rm.example.com"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
    assert_revoked_with_key_id_kept
}

# Takes the namespace as a JSON value, so null can be told apart from "null"
assert_revoke_skips_removal_for_namespace() {
    create_uploaded_key
    jq -n --arg challenge "$CHALLENGE" --argjson namespace "$1" \
        '{"challenge":$challenge,"namespace":$namespace}' > "$STUB_DIR/challenge.response"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"Warning: key server returned an invalid namespace in the delete challenge; skipping server removal"* ]]
    [[ "$output" != *"Signing delete challenge"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
    assert_revoked_with_key_id_kept
}

@test "revoke skips the server removal when the challenge namespace is empty" {
    assert_revoke_skips_removal_for_namespace '""'
}

@test "revoke skips the server removal when the challenge namespace is null" {
    assert_revoke_skips_removal_for_namespace 'null'
}

@test "revoke skips the server removal when the challenge namespace is not the key server namespace" {
    create_uploaded_key
    jq -n --arg challenge "$CHALLENGE" \
        '{"challenge":$challenge,"namespace":"git"}' > "$STUB_DIR/challenge.response"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"Warning: key server returned an unexpected namespace in the delete challenge; skipping server removal"* ]]
    [[ "$output" != *"Signing delete challenge"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
    assert_revoked_with_key_id_kept
}

@test "revoke of a second key for the same host keeps the first revoked key and its key id" {
    create_uploaded_key
    echo 500 > "$STUB_DIR/request.DELETE.status"
    FIRST_KEY=$(cat "$HOME/.ssh/id_rm.example.com.pub")
    "$SCRIPT" revoke --host rm.example.com --user testuser || true
    "$SCRIPT" create --host rm.example.com --comment "Second key"
    echo "key-789" > "$KEY_ID_FILE"
    SECOND_KEY=$(cat "$HOME/.ssh/id_rm.example.com.pub")
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [ "$(cat "$HOME/.ssh/old/id_rm.example.com.revoked.pub")" = "$FIRST_KEY" ]
    [ "$(cat "$REVOKED_KEY_ID_FILE")" = "key-123" ]
    SECOND_ID_FILE=$(find "$HOME/.ssh/old" -name 'id_rm.example.com.revoked.2*.keyserver-id')
    [ "$(cat "$SECOND_ID_FILE")" = "key-789" ]
    [ "$(cat "${SECOND_ID_FILE%.keyserver-id}.pub")" = "$SECOND_KEY" ]
}

# ---------------------------------------------------------------------------
# key server removal (through rotate)
# ---------------------------------------------------------------------------

rotate_uploaded_key() {
    "$SCRIPT" rotate --host rm.example.com --comment "Rotated" --no-password --user testuser
}

@test "rotate removes the old key with its own signature and stores the new key id" {
    create_uploaded_key
    OLD_KEY=$(cat "$HOME/.ssh/id_rm.example.com.pub")
    run rotate_uploaded_key
    [ "$status" -eq 0 ]
    [ "$(cat "$STUB_DIR/request.DELETE.urls")" = "http://keyserver.invalid/keys/rm.example.com/testuser/key-123" ]
    [ "$(cat "$HOME/.ssh/old/id_rm.example.com.old.pub")" = "$OLD_KEY" ]
    assert_delete_signed_by "$HOME/.ssh/old/id_rm.example.com.old.pub"
    [ "$(cat "$KEY_ID_FILE")" = "key-456" ]
    [ ! -f "$ROTATED_KEY_ID_FILE" ]
}

@test "rotate exits non-zero and keeps the old key id apart from the new one when removal fails" {
    create_uploaded_key
    OLD_KEY=$(cat "$HOME/.ssh/id_rm.example.com.pub")
    echo 500 > "$STUB_DIR/request.DELETE.status"
    run rotate_uploaded_key
    [ "$status" -ne 0 ]
    [[ "$output" == *"Retired key for rm.example.com is still on the key server (key id saved in $ROTATED_KEY_ID_FILE)"* ]]
    [[ "$output" == *"$RETRY_COMMAND"* ]]
    [ "$(cat "$ROTATED_KEY_ID_FILE")" = "key-123" ]
    [ "$(cat "$HOME/.ssh/old/id_rm.example.com.old.pub")" = "$OLD_KEY" ]
    [ "$(cat "$KEY_ID_FILE")" = "key-456" ]
    [ "$(cat "$HOME/.ssh/id_rm.example.com.pub")" != "$OLD_KEY" ]
}

@test "rotate exits zero without KEYS_SERVER_URL and saves no key id" {
    "$SCRIPT" create --host rm.example.com --comment "Removal test"
    run rotate_uploaded_key
    [ "$status" -eq 0 ]
    [ -z "$(find "$HOME/.ssh/old" -name '*.keyserver-id')" ]
}

@test "rotate twice with failed removals keeps each retired key paired with its key id" {
    create_uploaded_key
    FIRST_KEY=$(cat "$HOME/.ssh/id_rm.example.com.pub")
    echo 500 > "$STUB_DIR/request.DELETE.status"
    rotate_uploaded_key || true
    SECOND_KEY=$(cat "$HOME/.ssh/id_rm.example.com.pub")
    run rotate_uploaded_key
    [ "$status" -ne 0 ]
    [ "$(cat "$ROTATED_KEY_ID_FILE")" = "key-123" ]
    [ "$(cat "$HOME/.ssh/old/id_rm.example.com.old.pub")" = "$FIRST_KEY" ]
    SECOND_ID_FILE=$(find "$HOME/.ssh/old" -name 'id_rm.example.com.old.2*.keyserver-id')
    [ "$(cat "$SECOND_ID_FILE")" = "key-456" ]
    [ "$(cat "${SECOND_ID_FILE%.keyserver-id}.pub")" = "$SECOND_KEY" ]
    [ -f "${SECOND_ID_FILE%.keyserver-id}" ]
}

@test "rotate three times in the same second with failed removals numbers the third retired key" {
    create_uploaded_key
    # Fixes only the retired key stamp; bats' own date calls still reach the real date
    cat > "$STUB_DIR/bin/date" <<'STUB'
#!/bin/sh
if [ "$#" -eq 2 ] && [ "$1" = "-u" ] && [ "$2" = "+%Y%m%dT%H%M%SZ" ]; then
    echo 20260101T120000Z
    exit 0
fi
exec /bin/date "$@"
STUB
    chmod +x "$STUB_DIR/bin/date"
    echo 500 > "$STUB_DIR/request.DELETE.status"
    rotate_uploaded_key || true
    rotate_uploaded_key || true
    THIRD_KEY=$(cat "$HOME/.ssh/id_rm.example.com.pub")
    run rotate_uploaded_key
    [ "$status" -ne 0 ]
    THIRD_STEM="$HOME/.ssh/old/id_rm.example.com.old.20260101T120000Z-2"
    [ -f "$HOME/.ssh/old/id_rm.example.com.old.20260101T120000Z.keyserver-id" ]
    [ -f "$THIRD_STEM" ]
    [ "$(cat "$THIRD_STEM.pub")" = "$THIRD_KEY" ]
    [ "$(cat "$THIRD_STEM.keyserver-id")" = "key-456" ]
    rm "$STUB_DIR/request.DELETE.status" "$STUB_DIR/request.DELETE.urls"
    run "$SCRIPT" retry-removal --host rm.example.com --user testuser
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$STUB_DIR/request.DELETE.urls")" -eq 3 ]
    [ -z "$(find "$HOME/.ssh/old" -name '*.keyserver-id')" ]
}

@test "rotate after a failed removal removes the current key and leaves the saved key id alone" {
    create_uploaded_key
    FIRST_KEY=$(cat "$HOME/.ssh/id_rm.example.com.pub")
    echo 500 > "$STUB_DIR/request.DELETE.status"
    rotate_uploaded_key || true
    rm "$STUB_DIR/request.DELETE.status" "$STUB_DIR/request.DELETE.urls"
    run rotate_uploaded_key
    [ "$status" -eq 0 ]
    [ "$(cat "$STUB_DIR/request.DELETE.urls")" = "http://keyserver.invalid/keys/rm.example.com/testuser/key-456" ]
    [ "$(cat "$ROTATED_KEY_ID_FILE")" = "key-123" ]
    [ "$(cat "$HOME/.ssh/old/id_rm.example.com.old.pub")" = "$FIRST_KEY" ]
}

# ---------------------------------------------------------------------------
# retry-removal
# ---------------------------------------------------------------------------

@test "retry-removal removes a revoked key with the revoked key's signature" {
    create_uploaded_key
    echo 500 > "$STUB_DIR/request.DELETE.status"
    "$SCRIPT" revoke --host rm.example.com --user testuser || true
    rm "$STUB_DIR/request.DELETE.status" "$STUB_DIR/request.DELETE.urls"
    run "$SCRIPT" retry-removal --host rm.example.com --user testuser
    [ "$status" -eq 0 ]
    [[ "$output" == *"Removed every retired key for rm.example.com from the key server"* ]]
    [ "$(cat "$STUB_DIR/request.DELETE.urls")" = "http://keyserver.invalid/keys/rm.example.com/testuser/key-123" ]
    assert_delete_signed_by "$HOME/.ssh/old/id_rm.example.com.revoked.pub"
    [ ! -f "$REVOKED_KEY_ID_FILE" ]
}

@test "retry-removal removes a rotated key with the retired key's signature, not the current key's" {
    create_uploaded_key
    echo 500 > "$STUB_DIR/request.DELETE.status"
    rotate_uploaded_key || true
    rm "$STUB_DIR/request.DELETE.status" "$STUB_DIR/request.DELETE.urls"
    run "$SCRIPT" retry-removal --host rm.example.com --user testuser
    [ "$status" -eq 0 ]
    [ "$(cat "$STUB_DIR/request.DELETE.urls")" = "http://keyserver.invalid/keys/rm.example.com/testuser/key-123" ]
    assert_delete_signed_by "$HOME/.ssh/old/id_rm.example.com.old.pub"
    run ! assert_delete_signed_by "$HOME/.ssh/id_rm.example.com.pub"
    [ ! -f "$ROTATED_KEY_ID_FILE" ]
    [ "$(cat "$KEY_ID_FILE")" = "key-456" ]
}

@test "retry-removal removes every saved key id for the host" {
    create_uploaded_key
    echo 500 > "$STUB_DIR/request.DELETE.status"
    rotate_uploaded_key || true
    rotate_uploaded_key || true
    rm "$STUB_DIR/request.DELETE.status" "$STUB_DIR/request.DELETE.urls"
    run "$SCRIPT" retry-removal --host rm.example.com --user testuser
    [ "$status" -eq 0 ]
    [ "$(sort "$STUB_DIR/request.DELETE.urls")" = "$(printf '%s\n' \
        "http://keyserver.invalid/keys/rm.example.com/testuser/key-123" \
        "http://keyserver.invalid/keys/rm.example.com/testuser/key-456")" ]
    [ -z "$(find "$HOME/.ssh/old" -name '*.keyserver-id')" ]
}

@test "retry-removal exits non-zero and keeps the key id when the removal fails again" {
    create_uploaded_key
    echo 500 > "$STUB_DIR/request.DELETE.status"
    "$SCRIPT" revoke --host rm.example.com --user testuser || true
    run "$SCRIPT" retry-removal --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"A retired key for rm.example.com is still on the key server; $RETRY_COMMAND"* ]]
    [ "$(cat "$REVOKED_KEY_ID_FILE")" = "key-123" ]
}

@test "retry-removal exits non-zero when the retired private key is missing" {
    use_stub_key_server
    mkdir -p "$HOME/.ssh/old"
    echo "key-123" > "$HOME/.ssh/old/id_rm.example.com.old.keyserver-id"
    run "$SCRIPT" retry-removal --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"retired private key does not exist: $HOME/.ssh/old/id_rm.example.com.old"* ]]
    [ ! -f "$STUB_DIR/challenge.args" ]
    [ -f "$HOME/.ssh/old/id_rm.example.com.old.keyserver-id" ]
}

@test "retry-removal exits non-zero when no key id is waiting for the host" {
    use_stub_key_server
    run "$SCRIPT" retry-removal --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"No retired key for rm.example.com is waiting for key server removal"* ]]
}

@test "retry-removal ignores key ids saved for a host whose name starts with the given host" {
    use_stub_key_server
    mkdir -p "$HOME/.ssh/old"
    for STEM in id_a.b.old id_a.old.b.old id_a.revoked.b.revoked; do
        touch "$HOME/.ssh/old/$STEM"
        echo "key-123" > "$HOME/.ssh/old/$STEM.keyserver-id"
    done
    run "$SCRIPT" retry-removal --host a --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"No retired key for a is waiting for key server removal"* ]]
    [ ! -f "$STUB_DIR/challenge.args" ]
}

@test "retry-removal without --host exits non-zero" {
    use_stub_key_server
    run "$SCRIPT" retry-removal --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--host not specified" ]]
}

@test "retry-removal with an empty --host exits non-zero" {
    use_stub_key_server
    run "$SCRIPT" retry-removal --host "" --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--host not specified" ]]
}

@test "retry-removal without KEYS_SERVER_URL exits non-zero" {
    run "$SCRIPT" retry-removal --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" =~ "KEYS_SERVER_URL is not set" ]]
}

@test "retry-removal rejects a host containing a slash" {
    use_stub_key_server
    run "$SCRIPT" retry-removal --host "../rm.example.com" --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"Invalid host: ../rm.example.com"* ]]
    [ ! -f "$STUB_DIR/challenge.args" ]
}

# A saved key id for rm.example.com must never match these hosts
assert_retry_removal_finds_nothing_for_host() {
    create_uploaded_key
    echo 500 > "$STUB_DIR/request.DELETE.status"
    "$SCRIPT" revoke --host rm.example.com --user testuser || true
    rm -f "$STUB_DIR/challenge.args"
    run "$SCRIPT" retry-removal --host "$1" --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"No retired key for $1 is waiting for key server removal"* ]]
    [ ! -f "$STUB_DIR/challenge.args" ]
    [ -f "$REVOKED_KEY_ID_FILE" ]
}

@test "retry-removal treats a glob host literally" {
    assert_retry_removal_finds_nothing_for_host '*'
}

@test "retry-removal treats a bracket glob host literally" {
    assert_retry_removal_finds_nothing_for_host 'rm.example.co[m]'
}

@test "retry-removal handles a host with spaces" {
    assert_retry_removal_finds_nothing_for_host 'rm example com'
}

@test "retry-removal handles a host with a leading dash" {
    assert_retry_removal_finds_nothing_for_host '-rm.example.com'
}

@test "retry-removal skips an unknown argument without consuming the next one" {
    use_stub_key_server
    run "$SCRIPT" retry-removal --unknown --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"No retired key for rm.example.com is waiting for key server removal"* ]]
}

@test "retry-removal without --user exits non-zero when USER is not set" {
    use_stub_key_server
    run env -u USER "$SCRIPT" retry-removal --host rm.example.com
    [ "$status" -ne 0 ]
    [[ "$output" == *"--user not specified and \$USER is not set"* ]]
    [ ! -f "$STUB_DIR/challenge.args" ]
}

# A PATH holding only the commands the script runs before its key server tool checks, plus the given extra commands
make_limited_path() {
    LIMITED_BIN="$BATS_TEST_TMPDIR/limited-bin"
    mkdir -p "$LIMITED_BIN"
    # Sort order: alphabetical, ascending, case-insensitive
    for COMMAND in basename chmod mkdir readlink; do
        ln -s "$(command -v "$COMMAND")" "$LIMITED_BIN/$COMMAND"
    done
    for COMMAND in "$@"; do
        printf '#!/bin/sh\nexit 0\n' > "$LIMITED_BIN/$COMMAND"
        chmod +x "$LIMITED_BIN/$COMMAND"
    done
}

@test "retry-removal exits non-zero when curl is not installed" {
    export KEYS_SERVER_URL="http://keyserver.invalid"
    make_limited_path jq
    run env PATH="$LIMITED_BIN" "$SCRIPT" retry-removal --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"curl not found; install curl to use key server integration"* ]]
}

@test "retry-removal exits non-zero when jq is not installed" {
    export KEYS_SERVER_URL="http://keyserver.invalid"
    make_limited_path curl
    run env PATH="$LIMITED_BIN" "$SCRIPT" retry-removal --host rm.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"jq not found; install jq to use key server integration"* ]]
}

@test "help lists retry-removal" {
    run "$SCRIPT" help
    [ "$status" -eq 0 ]
    [[ "$output" == *"retry-removal --host <host> [--user <user>]"* ]]
}

# ---------------------------------------------------------------------------
# audit
# ---------------------------------------------------------------------------

@test "audit with no keys exits zero" {
    run "$SCRIPT" audit
    [ "$status" -eq 0 ]
}

@test "audit lists key details for installed keys" {
    "$SCRIPT" create --host audithost.example.com --comment "Audit test"
    run "$SCRIPT" audit
    [ "$status" -eq 0 ]
    [[ "$output" =~ id_audithost.example.com ]]
}

@test "audit warns when default id_ed25519 key exists" {
    mkdir -p "$HOME/.ssh"
    touch "$HOME/.ssh/id_ed25519"
    touch "$HOME/.ssh/id_ed25519.pub"
    run "$SCRIPT" audit
    [[ "$output" =~ "Warning: default id_ed25519 key files exist" ]]
}

# ---------------------------------------------------------------------------
# key algorithm
# ---------------------------------------------------------------------------

@test "create with no options makes an ML-DSA-44/Ed25519 key when that is the best supported" {
    require_key_type ssh-mldsa44-ed25519
    unset SSH_KEY_ALGORITHM
    use_stub_ssh_key_types ssh-ed25519 ssh-mldsa44-ed25519 ecdsa-sha2-nistp384
    run "$SCRIPT" create --host pq.example.com --comment "PQ test"
    [ "$status" -eq 0 ]
    [ "$(key_type_of pq.example.com)" = "ssh-mldsa44-ed25519" ]
}

@test "create with no options prefers ML-DSA-87/P-384 when supported" {
    require_key_type ssh-mldsa87-p384
    unset SSH_KEY_ALGORITHM
    run "$SCRIPT" create --host pq87.example.com --comment "PQ test"
    [ "$status" -eq 0 ]
    [ "$(key_type_of pq87.example.com)" = "ssh-mldsa87-p384" ]
}

@test "create with no options falls back to P-384 with a warning when no post-quantum type is supported" {
    unset SSH_KEY_ALGORITHM
    use_stub_ssh_key_types ssh-ed25519 ecdsa-sha2-nistp384 ecdsa-sha2-nistp521
    run "$SCRIPT" create --host classic.example.com --comment "Fallback test"
    [ "$status" -eq 0 ]
    [ "$(key_type_of classic.example.com)" = "ecdsa-sha2-nistp384" ]
    [[ "$output" == *"no post-quantum key type"* ]]
}

@test "create --algorithm ed25519 makes an Ed25519 key" {
    unset SSH_KEY_ALGORITHM
    run "$SCRIPT" create --host ed.example.com --comment "Ed25519 test" --algorithm ed25519
    [ "$status" -eq 0 ]
    [ "$(key_type_of ed.example.com)" = "ssh-ed25519" ]
}

@test "create --algorithm ecdsa-p521 makes a P-521 key" {
    run "$SCRIPT" create --host p521.example.com --comment "P-521 test" --algorithm ecdsa-p521
    [ "$status" -eq 0 ]
    [ "$(key_type_of p521.example.com)" = "ecdsa-sha2-nistp521" ]
}

@test "SSH_KEY_ALGORITHM sets the default" {
    export SSH_KEY_ALGORITHM=ecdsa-p384
    run "$SCRIPT" create --host env.example.com --comment "Env test"
    [ "$status" -eq 0 ]
    [ "$(key_type_of env.example.com)" = "ecdsa-sha2-nistp384" ]
}

@test "key-mgr.conf picks Ed25519 for a matching host and leaves other hosts on the default" {
    unset SSH_KEY_ALGORITHM
    use_stub_ssh_key_types ssh-ed25519 ecdsa-sha2-nistp384
    mkdir -p "$HOME/.ssh"
    printf '# hosts that only take Ed25519\n\n*.mikrotik.lan ed25519\n' > "$HOME/.ssh/key-mgr.conf"
    "$SCRIPT" create --host router.mikrotik.lan --comment "Router test"
    "$SCRIPT" create --host server.example.com --comment "Server test"
    [ "$(key_type_of router.mikrotik.lan)" = "ssh-ed25519" ]
    [ "$(key_type_of server.example.com)" = "ecdsa-sha2-nistp384" ]
}

@test "key-mgr.conf wins over SSH_KEY_ALGORITHM and --algorithm wins over key-mgr.conf" {
    export SSH_KEY_ALGORITHM=ecdsa-p521
    mkdir -p "$HOME/.ssh"
    printf '*.mikrotik.lan ed25519\n' > "$HOME/.ssh/key-mgr.conf"
    "$SCRIPT" create --host r1.mikrotik.lan --comment "File test"
    "$SCRIPT" create --host r2.mikrotik.lan --comment "Option test" --algorithm ecdsa-p384
    [ "$(key_type_of r1.mikrotik.lan)" = "ssh-ed25519" ]
    [ "$(key_type_of r2.mikrotik.lan)" = "ecdsa-sha2-nistp384" ]
}

@test "create with an unknown algorithm exits non-zero and lists the accepted ones" {
    run "$SCRIPT" create --host bad.example.com --comment "Bad test" --algorithm rsa
    [ "$status" -ne 0 ]
    [[ "$output" == *"Unknown key algorithm 'rsa'"* ]]
    [[ "$output" == *"mldsa44-ed25519"* ]]
    [ ! -f "$HOME/.ssh/id_bad.example.com" ]
}

@test "create with a post-quantum algorithm this OpenSSH lacks exits non-zero" {
    use_stub_ssh_key_types ssh-ed25519 ecdsa-sha2-nistp384
    run "$SCRIPT" create --host nopq.example.com --comment "No PQ test" --algorithm mldsa87-p384
    [ "$status" -ne 0 ]
    [[ "$output" == *"not supported by this OpenSSH"* ]]
    [ ! -f "$HOME/.ssh/id_nopq.example.com" ]
}

@test "rotate --algorithm makes the new key with that algorithm" {
    "$SCRIPT" create --host rot.example.com --comment "Rotate test"
    run "$SCRIPT" rotate --host rot.example.com --comment "Rotated" --no-password --algorithm ecdsa-p384
    [ "$status" -eq 0 ]
    [ "$(key_type_of rot.example.com)" = "ecdsa-sha2-nistp384" ]
}

@test "upload accepts a P-384 key" {
    "$SCRIPT" create --host up384.example.com --comment "Upload test" --algorithm ecdsa-p384
    use_stub_key_server
    run "$SCRIPT" upload --host up384.example.com --user testuser
    [ "$status" -eq 0 ]
    assert_request_pipes_signed_challenge
}

@test "upload accepts an ML-DSA-44/Ed25519 key" {
    require_key_type ssh-mldsa44-ed25519
    "$SCRIPT" create --host uppq.example.com --comment "Upload test" --algorithm mldsa44-ed25519
    use_stub_key_server
    run "$SCRIPT" upload --host uppq.example.com --user testuser
    [ "$status" -eq 0 ]
    assert_request_pipes_signed_challenge
}

@test "upload refuses a key type the key server does not accept" {
    mkdir -p "$BATS_TEST_TMPDIR/src"
    ssh-keygen -t rsa -b 3072 -C "rsa test" -P "" -f "$BATS_TEST_TMPDIR/src/testkey" -q
    "$SCRIPT" import --host rsa.example.com --source "$BATS_TEST_TMPDIR/src/testkey"
    use_stub_key_server
    run "$SCRIPT" upload --host rsa.example.com --user testuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"Key type 'ssh-rsa' is not accepted by the key server"* ]]
    [[ "$output" == *"ssh-mldsa87-p384"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
}

@test "help lists --algorithm for create and rotate" {
    run "$SCRIPT" help
    [ "$status" -eq 0 ]
    [[ "$output" == *"create --host <host> --comment <comment> [--password] [--no-password] [--user <user>] [--algorithm <algorithm>]"* ]]
    [[ "$output" == *"rotate --host <host> --comment <comment> [--password] [--no-password] [--user <user>] [--algorithm <algorithm>]"* ]]
}
