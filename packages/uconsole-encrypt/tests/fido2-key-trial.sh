#!/bin/bash
#
# Tries a FIDO2 security key against a scratch LUKS2 volume, with the tools
# that would unlock the uConsole's disk with it: systemd-cryptenroll enrolls
# the key, cryptsetup opens the volume through systemd's FIDO2 token
# plugin, with the key's PIN and a touch, and fido2-assert asks the key
# whether it holds a credential, which tells the key that is plugged in
# from the others.
#
# The volume is a 64 MiB file that this script makes and removes; no disk
# and no partition is touched. Nothing is stored on the key: the credential
# it makes for the volume is not a resident one. The PIN is typed at the
# prompts and is written nowhere.
#
# A key locks its FIDO2 function for good after 8 wrong PINs in a row; only
# a reset that erases every FIDO2 credential on it unlocks it again. So the
# script reads the key's count of PIN tries left before every step that
# sends a PIN, and sends none below MIN_RETRIES.
#
# What happened goes to a report next to this script,
# fido2-key-trial-report.txt, without the PIN or any passphrase.
#
# Usage: sudo bash fido2-key-trial.sh

set -u

TOKEN_TYPE=systemd-fido2
PLUGIN_NAME="libcryptsetup-token-$TOKEN_TYPE.so"
# The cipher and key size of a disk that uconsole-encrypt encrypted.
CIPHER="${TRIAL_CIPHER:-xchacha12,aes-adiantum-plain64}"
KEY_SIZE="${TRIAL_KEY_SIZE:-256}"
# The PIN tries of a key that has had no wrong PIN since the last correct
# one, and the fewest it may have left for a step to send a PIN.
FULL_RETRIES=8
MIN_RETRIES=5
# Sent as the wrong PIN, and where cryptsetup reads a PIN that reaches no
# key.
WRONG_PIN=00000000
# Opens the volume with the key, without mapping it.
OPEN=(cryptsetup -v open --test-passphrase --token-only --token-type "$TOKEN_TYPE")

REPORT="$(dirname "$(readlink -f "$0")")/fido2-key-trial-report.txt"
WORK=""
LOOP=""
PIN=""
PASSED=0
FAILED=0
RC=0
TOOK=0
SAID=""

# Says a line on the terminal and in the report.
say() {
	printf '%s\n' "$*"
	printf '%s\n' "$*" >>"$REPORT"
}

# Writes a line to the report only.
note() {
	printf '%s\n' "$*" >>"$REPORT"
}

check() { # <what> <expected> <actual>
	if [ "$2" = "$3" ]; then
		PASSED=$((PASSED + 1))
		say "PASS  $1: $3"
	else
		FAILED=$((FAILED + 1))
		say "FAIL  $1: expected $2, got ${3:-nothing}"
	fi
}

ask_yes() { # <question>: true when the answer is yes
	local answer
	read -r -p "$1 Type yes: " answer || return 1
	[ "$answer" = yes ]
}

seconds_since() { # <start, as date +%s.%N gives it>
	awk -v a="$1" -v b="$(date +%s.%N)" 'BEGIN { printf "%.1f", b - a }'
}

# Runs a command with its output on the terminal and in the report, and
# the terminal as its standard input. Sets RC to its exit code and TOOK to
# the seconds it took.
run() {
	local start
	note "\$ $*"
	start="$(date +%s.%N)"
	"$@" 2>&1 | tee -a "$REPORT"
	RC="${PIPESTATUS[0]}"
	TOOK="$(seconds_since "$start")"
	note "exit code $RC, $TOOK s"
}

# The same, with one line on the command's standard input; the line goes
# through a pipe only, and not to the report.
run_with_input() { # <line> <command>...
	local line="$1" start
	shift
	note "\$ $* (a line on its standard input)"
	start="$(date +%s.%N)"
	printf '%s\n' "$line" | "$@" 2>&1 | tee -a "$REPORT"
	RC="${PIPESTATUS[1]}"
	TOOK="$(seconds_since "$start")"
	note "exit code $RC, $TOOK s"
}

# The same, with a file as the command's standard input.
run_from_file() { # <file> <command>...
	local file="$1" start
	shift
	note "\$ $* <$file"
	start="$(date +%s.%N)"
	"$@" <"$file" 2>&1 | tee -a "$REPORT"
	RC="${PIPESTATUS[0]}"
	TOOK="$(seconds_since "$start")"
	note "exit code $RC, $TOOK s"
}

# Asks the key whether it holds a credential, given in base64: for an
# assertion without the person's presence ("up" false), with a client data
# hash of 32 zero bytes, as systemd's plugin asks before it sends a PIN.
# Sets RC to fido2-assert's exit code, SAID to the last line that it says
# besides the assertion, which goes nowhere, and TOOK to the seconds it
# took.
ask_key() { # <relying party> <credential>
	local start
	note "\$ fido2-assert -G -t up=false $(key_device) (the client data hash, the relying party and a credential on its standard input)"
	start="$(date +%s.%N)"
	SAID="$(printf '%s\n%s\n%s\n' "$(head -c 32 /dev/zero | base64 -w0)" "$1" "$2" |
		fido2-assert -G -t up=false "$(key_device)" 2>&1 >/dev/null)"
	RC=$?
	TOOK="$(seconds_since "$start")"
	SAID="$(printf '%s\n' "$SAID" | tail -n 1)"
	note "exit code $RC, $TOOK s${SAID:+: $SAID}"
}

# The FIDO2 keys plugged in, as fido2-token lists them:
# "<device>: vendor=0x1050, product=0x0407 (<maker> <name>)".
keys() {
	fido2-token -L 2>/dev/null | grep '^/dev/'
}

key_count() {
	keys | wc -l
}

key_device() {
	keys | head -n 1 | cut -d: -f1
}

# The PIN tries the key has left; nothing when the key does not tell.
pin_retries() {
	local device
	device="$(key_device)"
	[ -n "$device" ] || return 0
	fido2-token -I "$device" 2>/dev/null | sed -n 's/^pin retries: \([0-9][0-9]*\)$/\1/p'
}

# Whether a step may send a PIN: only while the key has MIN_RETRIES tries
# left, or more.
pin_allowed() {
	local left
	left="$(pin_retries)"
	if [ -z "$left" ]; then
		say "The key does not tell how many PIN tries it has left: no PIN is sent."
		return 1
	fi
	if [ "$left" -lt "$MIN_RETRIES" ]; then
		say "The key has $left PIN tries left, fewer than $MIN_RETRIES: no PIN is sent."
		say "A correct PIN, typed in YubiKey Manager for one, sets them back to $FULL_RETRIES."
		return 1
	fi
	return 0
}

has() { # <word> <comma separated list>: yes or no
	if printf '%s\n' "$2" | tr ',' '\n' | sed 's/^ *//; s/ *$//' | grep -q -x -- "$1"; then
		echo yes
	else
		echo no
	fi
}

# A field of the volume's systemd-fido2 tokens, one line per token.
token_field() { # <field>
	cryptsetup luksDump --dump-json-metadata "$LOOP" 2>/dev/null | python3 -c '
import json
import sys

for token in json.load(sys.stdin).get("tokens", {}).values():
    if token.get("type") == sys.argv[1]:
        value = token.get(sys.argv[2])
        print(value if isinstance(value, str) else json.dumps(value))
' "$TOKEN_TYPE" "$1"
}

# Waits until that many keys are plugged in, asking for it with the
# request; a key takes a moment to show up after it is plugged in. Fails
# when the answer is q.
wait_for_keys() { # <count> <request>
	local answer tries
	[ "$(key_count)" -eq "$1" ] && return 0
	while :; do
		read -r -p "$2 Then press Enter (q gives up): " answer || answer=q
		[ "$answer" = q ] && return 1
		tries=0
		while [ "$tries" -lt 10 ]; do
			[ "$(key_count)" -eq "$1" ] && return 0
			sleep 1
			tries=$((tries + 1))
		done
	done
}

# The USB devices the kernel found, with the time since the start at which
# it found each, and the hidraw devices it made for them.
usb_report() {
	if command -v lsusb >/dev/null 2>&1; then
		note "lsusb:"
		lsusb >>"$REPORT" 2>&1
	fi
	note "Kernel messages about USB devices and hidraw devices:"
	dmesg 2>/dev/null | grep -E 'New USB device found|Product:|Manufacturer:|hidraw' | tail -n 40 >>"$REPORT"
}

cleanup() {
	PIN=""
	if [ -n "$LOOP" ]; then
		losetup -d "$LOOP" 2>/dev/null
	fi
	if [ -n "$WORK" ]; then
		rm -rf "$WORK"
	fi
}

finish() {
	say ""
	say "== Summary =="
	say "$PASSED checks passed, $FAILED failed."
	say "PIN tries left on the key: $(pin_retries)"
	sync
	echo "The report: $REPORT"
	if [ "$FAILED" -eq 0 ]; then
		exit 0
	fi
	exit 1
}

if [ "$(id -u)" -ne 0 ]; then
	echo "Run it as root: sudo bash $0" >&2
	exit 1
fi
MISSING=""
for tool in cryptsetup losetup systemd-cryptenroll fido2-token fido2-assert python3; do
	command -v "$tool" >/dev/null 2>&1 || MISSING="$MISSING $tool"
done
if [ -n "$MISSING" ]; then
	echo "These commands are missing:$MISSING" >&2
	echo "Install them with: sudo apt install systemd-cryptsetup fido2-tools" >&2
	exit 1
fi
PLUGIN_DIR="$(cryptsetup --help | sed -n 's/^LUKS2 external token plugin path: \(.*\)\.$/\1/p')"
if [ -z "$PLUGIN_DIR" ] || [ ! -f "$PLUGIN_DIR/$PLUGIN_NAME" ]; then
	echo "cryptsetup's FIDO2 token plugin is missing: ${PLUGIN_DIR:-no plugin folder}/$PLUGIN_NAME" >&2
	echo "Install it with: sudo apt install systemd-cryptsetup" >&2
	exit 1
fi
if ! : 2>/dev/null >"$REPORT"; then
	REPORT="$PWD/fido2-key-trial-report.txt"
	: >"$REPORT" || exit 1
fi
trap cleanup EXIT
trap 'exit 130' INT TERM

say "== The system =="
say "Kernel: $(uname -r)"
say "$(cryptsetup --version)"
say "$(systemd-cryptenroll --version | head -n 1)"
say "Packages: $(dpkg-query -W -f '${Package} ${Version}  ' systemd-cryptsetup fido2-tools libfido2-1 cryptsetup-bin 2>/dev/null)"
say "Token plugin: $PLUGIN_DIR/$PLUGIN_NAME"
say "Root filesystem: $(findmnt -n -o SOURCE,FSTYPE / 2>/dev/null)"

say ""
say "== The key =="
if ! wait_for_keys 1 "Plug in the FIDO2 key, and only one; a USB-C key fits the USB-A port with an adapter."; then
	say "FIDO2 keys visible: $(key_count). Stopped before the trial."
	usb_report
	FAILED=$((FAILED + 1))
	finish
fi
say "$(keys)"
usb_report
INFO="$(fido2-token -I "$(key_device)" 2>&1)"
note "$INFO"
EXTENSIONS="$(printf '%s\n' "$INFO" | sed -n 's/^extension strings: //p')"
OPTIONS="$(printf '%s\n' "$INFO" | sed -n 's/^options: //p')"
say "Extensions: $EXTENSIONS"
say "Options: $OPTIONS"
say "PIN tries left: $(pin_retries)"
check "The key has the hmac-secret extension" yes "$(has hmac-secret "$EXTENSIONS")"
check "The key has a PIN set (clientPin)" yes "$(has clientPin "$OPTIONS")"
say "The key always asks for user verification (alwaysUv): $(has alwaysUv "$OPTIONS")"
[ "$FAILED" -eq 0 ] || finish
pin_allowed || finish
LEFT="$(pin_retries)"
if [ "$LEFT" -lt "$FULL_RETRIES" ]; then
	echo "The key has $LEFT of $FULL_RETRIES PIN tries left: a wrong PIN was typed since the last correct one."
	if ! ask_yes "Go on all the same?"; then
		say "Stopped: the key has $LEFT PIN tries left."
		finish
	fi
fi

cat <<EOF

This trial enrolls the key for a scratch volume, a 64 MiB file, opens the
volume with the key in the ways the uConsole's start would, and removes the
key from it again. No disk is touched and nothing stays on the key.

It asks for the key's PIN three times, and for a touch whenever the key
blinks. It asks before the one step that sends a wrong PIN on purpose.

EOF
if ! ask_yes "Start the trial?"; then
	say "Not started."
	finish
fi

say ""
say "== The scratch volume =="
WORK="$(mktemp -d /var/tmp/fido2-key-trial.XXXXXX)" || finish
truncate -s 64M "$WORK/volume.img"
(umask 077 && head -c 24 /dev/urandom | base64 | tr -d '\n' >"$WORK/passphrase")
LOOP="$(losetup -f --show "$WORK/volume.img")"
if [ -z "$LOOP" ]; then
	check "A loop device for the scratch volume" made "not made"
	finish
fi
run cryptsetup luksFormat --batch-mode --type luks2 --cipher "$CIPHER" --key-size "$KEY_SIZE" \
	--pbkdf pbkdf2 --pbkdf-force-iterations 1000 --key-file "$WORK/passphrase" "$LOOP"
check "The scratch volume is made (cryptsetup luksFormat's exit code)" 0 "$RC"
[ "$RC" -eq 0 ] || finish

say ""
say "== Enrolling the key =="
echo "systemd-cryptenroll asks for the key's PIN, then for a touch when the key blinks, possibly twice."
run systemd-cryptenroll --unlock-key-file="$WORK/passphrase" --fido2-device=auto \
	--fido2-with-client-pin=yes --fido2-with-user-presence=yes "$LOOP"
check "The key is enrolled (systemd-cryptenroll's exit code)" 0 "$RC"
TOKENS="$(token_field type | wc -l)"
check "Tokens of the type $TOKEN_TYPE in the volume's header" 1 "$TOKENS"
if [ "$RC" -ne 0 ] || [ "$TOKENS" -ne 1 ]; then
	finish
fi
check "The token asks for the PIN" true "$(token_field fido2-clientPin-required)"
check "The token asks for a touch" true "$(token_field fido2-up-required)"
say "The token asks for user verification on the key itself: $(token_field fido2-uv-required)"
say "The token's key slot: $(token_field keyslots)"
check "PIN tries left after enrolling" "$FULL_RETRIES" "$(pin_retries)"

say ""
say "== Asking the key whether it holds a credential, without its PIN =="
# A key answers the question without a PIN and without a touch: with an
# assertion for a credential of its own, and with FIDO_ERR_NO_CREDENTIALS
# for any other. The other credential here is the volume's with its last
# byte changed: one that this key did not make, as the credential of
# another key is.
RP="$(token_field fido2-rp)"
CREDENTIAL="$(token_field fido2-credential)"
OTHER="$(printf '%s' "$CREDENTIAL" | python3 -c '
import base64
import sys

credential = bytearray(base64.b64decode(sys.stdin.read()))
credential[-1] ^= 1
print(base64.b64encode(bytes(credential)).decode())
')"
BEFORE="$(pin_retries)"
echo "Do not touch the key: it answers by itself."
ask_key "$RP" "$CREDENTIAL"
check "The key tells that it holds the volume's credential (fido2-assert's exit code)" 0 "$RC"
say "The answer took $TOOK s."
ask_key "$RP" "$OTHER"
check "The key tells that it holds no such credential as another key's (fido2-assert's last line)" \
	"fido2-assert: fido_dev_get_assert: FIDO_ERR_NO_CREDENTIALS" "$SAID"
say "The answer took $TOOK s."
check "PIN tries left after the two questions" "$BEFORE" "$(pin_retries)"

say ""
say "== Opening with the PIN typed at cryptsetup's own prompt =="
if pin_allowed; then
	echo "cryptsetup asks for the key's PIN (Enter token PIN); then touch the key when it blinks."
	run "${OPEN[@]}" -T1 "$LOOP"
	check "The key opens the volume (cryptsetup's exit code)" 0 "$RC"
	say "PIN tries left: $(pin_retries)"
fi

say ""
say "== Opening with the PIN handed to cryptsetup on its standard input =="
PIN_WORKS=0
if pin_allowed; then
	read -r -s -p "PIN of the security key (it is not shown): " PIN || PIN=""
	echo
	if [ -n "$PIN" ]; then
		echo "Touch the key when it blinks."
		run_with_input "$PIN" "${OPEN[@]}" "$LOOP"
		check "The key opens the volume (cryptsetup's exit code)" 0 "$RC"
		if [ "$RC" -eq 0 ]; then
			PIN_WORKS=1
			check "PIN tries left after a correct PIN" "$FULL_RETRIES" "$(pin_retries)"
		else
			PIN=""
			say "PIN tries left: $(pin_retries)"
		fi
	else
		say "Skipped: no PIN typed."
	fi
fi

say ""
say "== A wrong PIN on purpose =="
if [ "$PIN_WORKS" -eq 1 ] && [ "$(pin_retries)" = "$FULL_RETRIES" ]; then
	cat <<EOF
This step sends the wrong PIN $WRONG_PIN to the key once, to see what
cryptsetup says then and that it tries the PIN exactly once. It costs one of
the key's $FULL_RETRIES PIN tries; the correct PIN, sent right after it,
sets them back to $FULL_RETRIES.
EOF
	if ask_yes "Send one wrong PIN?"; then
		run_with_input "$WRONG_PIN" "${OPEN[@]}" "$LOOP"
		check "A wrong PIN leaves the volume closed (cryptsetup's exit code)" 1 "$RC"
		check "PIN tries left after one wrong PIN" "$((FULL_RETRIES - 1))" "$(pin_retries)"
		if pin_allowed; then
			echo "The correct PIN follows; touch the key when it blinks."
			run_with_input "$PIN" "${OPEN[@]}" "$LOOP"
			check "The correct PIN opens the volume afterwards (cryptsetup's exit code)" 0 "$RC"
			check "PIN tries left after the correct PIN" "$FULL_RETRIES" "$(pin_retries)"
		fi
	else
		say "Skipped: not asked for."
	fi
else
	say "Skipped: it needs a PIN that opened the volume in the step before, and $FULL_RETRIES PIN tries left."
fi
PIN=""

say ""
say "== Opening without the key =="
BEFORE="$(pin_retries)"
if wait_for_keys 0 "Unplug the key."; then
	run_with_input "$WRONG_PIN" "${OPEN[@]}" "$LOOP"
	check "Without the key the volume stays closed (cryptsetup's exit code)" 1 "$RC"
	say "It took $TOOK s."
	note "The same, with systemd's debug messages asked for:"
	SYSTEMD_LOG_LEVEL=debug run_with_input "$WRONG_PIN" "${OPEN[@]}" "$LOOP"
	if wait_for_keys 1 "Plug the key in again."; then
		check "PIN tries left after the runs without the key" "$BEFORE" "$(pin_retries)"
	else
		say "The key was not plugged in again: the steps left are skipped."
		finish
	fi
else
	say "Skipped: the key stayed plugged in."
fi

say ""
say "== Opening with the passphrase while the key is enrolled and plugged in =="
run_from_file "$WORK/passphrase" cryptsetup -v -T1 --type luks --key-file=- open --test-passphrase "$LOOP"
check "The passphrase opens the volume (cryptsetup's exit code)" 0 "$RC"
say "It took $TOOK s; the key should not have blinked."

say ""
say "== Removing the key from the volume =="
run_from_file /dev/null systemd-cryptenroll --wipe-slot=fido2 "$LOOP"
check "The key is removed without a question (systemd-cryptenroll's exit code)" 0 "$RC"
check "Tokens of the type $TOKEN_TYPE left in the volume's header" 0 "$(token_field type | wc -l)"
run_from_file /dev/null "${OPEN[@]}" "$LOOP"
check "With the key removed the volume stays closed (cryptsetup's exit code)" 1 "$RC"
run_from_file "$WORK/passphrase" cryptsetup -v -T1 --type luks --key-file=- open --test-passphrase "$LOOP"
check "The passphrase still opens the volume (cryptsetup's exit code)" 0 "$RC"
finish
