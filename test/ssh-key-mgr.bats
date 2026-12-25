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
}

teardown() {
    true
}

# Puts a stub curl first on PATH and points the script at a fake key server.
# The stub only reads stdin when told to with `--data-binary @-`, and records
# whether stdin was a pipe, so a body sent any other way is not recorded.
# Challenge requests and the upload/delete request are recorded separately.
use_stub_key_server() {
    export STUB_DIR="$BATS_TEST_TMPDIR/stub"
    mkdir -p "$STUB_DIR/bin"
    cat > "$STUB_DIR/bin/curl" <<'STUB'
#!/bin/sh
KIND=request
PREVIOUS=
READ_STDIN=0
for ARG in "$@"; do
    case "$ARG" in
        http*challenge) KIND=challenge ;;
    esac
    [ "$PREVIOUS" = "--data-binary" ] && [ "$ARG" = "@-" ] && READ_STDIN=1
    PREVIOUS=$ARG
done
printf '%s\n' "$@" > "$STUB_DIR/$KIND.args"
if [ "$READ_STDIN" -eq 1 ]; then
    [ -p /dev/stdin ] && touch "$STUB_DIR/$KIND.piped"
    cat > "$STUB_DIR/$KIND.stdin"
fi
if [ -f "$STUB_DIR/$KIND.exit" ]; then
    printf '\n000'
    exit "$(cat "$STUB_DIR/$KIND.exit")"
fi
cat "$STUB_DIR/$KIND.response"
printf '\n%s' "$(cat "$STUB_DIR/$KIND.status")"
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
    echo "key-123" > "$KEY_ID_FILE"
    use_stub_key_server
}

assert_revoked_locally_only() {
    [ -f "$KEY_ID_FILE" ]
    [ ! -f "$HOME/.ssh/id_rm.example.com" ]
    [ -f "$HOME/.ssh/old/id_rm.example.com.revoked" ]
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
}

@test "revoke still revokes locally when the server rejects the removal" {
    create_uploaded_key
    echo 500 > "$STUB_DIR/request.status"
    echo "server broke" > "$STUB_DIR/request.response"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -eq 0 ]
    [[ "$output" == *"(HTTP 500): server broke"* ]]
    assert_revoked_locally_only
}

@test "revoke still revokes locally when the removal request fails in curl" {
    create_uploaded_key
    echo 26 > "$STUB_DIR/request.exit"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -eq 0 ]
    [[ "$output" == *"to remove key for rm.example.com failed (curl exit code 26)"* ]]
    assert_revoked_locally_only
}

@test "revoke still revokes locally when the challenge request fails in curl" {
    create_uploaded_key
    echo 7 > "$STUB_DIR/challenge.exit"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -eq 0 ]
    [[ "$output" == *"curl request to http://keyserver.invalid failed (curl exit code 7)"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
    assert_revoked_locally_only
}

# Takes the namespace as a JSON value, so null can be told apart from "null"
assert_revoke_skips_removal_for_namespace() {
    create_uploaded_key
    jq -n --arg challenge "$CHALLENGE" --argjson namespace "$1" \
        '{"challenge":$challenge,"namespace":$namespace}' > "$STUB_DIR/challenge.response"
    run "$SCRIPT" revoke --host rm.example.com --user testuser
    [ "$status" -eq 0 ]
    [[ "$output" == *"Warning: key server returned an invalid namespace in the delete challenge; skipping server removal"* ]]
    [[ "$output" != *"Signing delete challenge"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
    assert_revoked_locally_only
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
    [ "$status" -eq 0 ]
    [[ "$output" == *"Warning: key server returned an unexpected namespace in the delete challenge; skipping server removal"* ]]
    [[ "$output" != *"Signing delete challenge"* ]]
    [ ! -f "$STUB_DIR/request.args" ]
    assert_revoked_locally_only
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
