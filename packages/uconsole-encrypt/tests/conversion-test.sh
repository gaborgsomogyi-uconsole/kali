#!/bin/bash
#
# Tests uconsole-encrypt's initramfs script with cryptsetup on loop
# devices: encrypting a filesystem in place, resuming after an interrupted
# and after a killed encryption, opening the encrypted device, with the
# passphrase and with a security key, and leaving alone what it must not
# touch. Every case checks the files on the filesystem against their
# SHA-256 from before.
#
# No security key can be plugged into the container. key-plugin.c stands
# in for systemd's cryptsetup plugin for security keys and for the keys
# themselves, and a script for fido2-token; cryptsetup, the LUKS2 header
# with its key slots and tokens, and the script are the real ones.
#
# Runs as root in a privileged container with cryptsetup and its headers,
# gcc, e2fsprogs, util-linux, fdisk, faketime and busybox, whose sh runs
# the script, as in the initramfs: conversion-test.sh <local-top script>
# The script runs with the clock at the start of 1970, as in the uConsole's
# initramfs, which has no clock, on filesystems last checked before their
# last mount, as a system that has been running is.
# CIPHER and KEY_SIZE choose the cipher, as the container's kernel may lack
# Adiantum; the steps do not depend on the cipher.
set -euo pipefail

SCRIPT="$(readlink -f "$1")"
TESTS="$(dirname "$(readlink -f "$0")")"
CIPHER="${CIPHER:-aes-xts-plain64}"
KEY_SIZE="${KEY_SIZE:-512}"
WORK=/tmp/uconsole-encrypt-test
NAME=uetest_crypt
rm -rf "$WORK"
mkdir -p "$WORK"
LOOP=""
CLONE=""

fail() {
	echo "FAIL: $*"
	exit 1
}
cleanup() {
	umount "$WORK/mnt" 2>/dev/null || true
	cryptsetup close "$NAME" 2>/dev/null || true
	dmsetup remove uetest_holder 2>/dev/null || true
	[ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null || true
	[ -n "$CLONE" ] && losetup -d "$CLONE" 2>/dev/null || true
	CLONE=""
}
trap cleanup EXIT

# The initramfs functions the script uses, as initramfs-tools defines them.
cat >"$WORK/functions" <<'EOF'
resolve_device() {
	DEV="$1"
	case "$DEV" in
	LABEL=* | UUID=* | PARTLABEL=* | PARTUUID=*)
		DEV="$(blkid -l -t "$DEV" -o device)" || return 1
		;;
	esac
	[ -e "$DEV" ] && echo "$DEV"
}
wait_for_udev() { :; }
EOF
# askpass: answers each prompt with the next line of $WORK/answers, and
# notes the device it asks for and the prompt in $WORK/prompts. As
# cryptsetup's askpass does on a console, it shows the prompt on standard
# error without ending the line, and ends the line when it has the answer
# (console_prepare and console_finish in Debian's askpass.c). While
# $WORK/plug-at-question names a security key, the key is plugged in at
# the next question. A question that the case has no answer for ends the
# script, which would ask on and on.
cat >"$WORK/askpass" <<EOF
#!/bin/sh
echo "\$CRYPTTAB_NAME \$CRYPTTAB_SOURCE: \$1" >>"$WORK/prompts"
printf '%s' "\$1" >&2
if [ ! -s "$WORK/answers" ]; then
	echo "no answer left" >>"$WORK/prompts"
	pkill -f "busybox sh $SCRIPT"
	exit 1
fi
if [ -e "$WORK/plug-at-question" ]; then
	: >"$WORK/keys/\$(cat "$WORK/plug-at-question")/plugged"
	rm -f "$WORK/plug-at-question"
fi
answer="\$(head -n 1 "$WORK/answers")"
sed -i 1d "$WORK/answers"
echo >&2
printf '%s' "\$answer"
EOF
chmod +x "$WORK/askpass"
# cryptsetup, but "open" fails once while $WORK/fail-open exists, and
# "open" and "luksDump" take their token plugins from $WORK/plugins: the
# stand-in for systemd's plugin for security keys, with its keys under
# $WORK/keys.
mkdir -p "$WORK/bin" "$WORK/plugins" "$WORK/keys"
gcc -Wall -Wextra -Werror -shared -fPIC -Wl,--version-script="$TESTS/key-plugin.sym" \
	-o "$WORK/plugins/libcryptsetup-token-systemd-fido2.so" "$TESTS/key-plugin.c"
cat >"$WORK/bin/cryptsetup" <<EOF
#!/bin/sh
if [ "\$1" = open ] && [ -e "$WORK/fail-open" ]; then
	rm -f "$WORK/fail-open"
	exit 2
fi
case "\$1" in
open | luksDump)
	action="\$1"
	shift
	UETEST_KEYS="$WORK/keys" exec $(command -v cryptsetup) "\$action" --external-tokens-path "$WORK/plugins" "\$@"
	;;
esac
exec $(command -v cryptsetup) "\$@"
EOF
chmod +x "$WORK/bin/cryptsetup"
# fido2-token of fido2-tools 1.17.0 for the keys under $WORK/keys: -L
# lists those that are plugged in, and -I prints what it reads from one,
# a YubiKey 5 FIPS with a PIN, with the PIN tries that the key has left.
cat >"$WORK/fido2-token" <<'EOF'
#!/bin/sh
keys="${0%/bin/fido2-token}/keys"
case "$1" in
-L)
	for key in "$keys"/*/; do
		[ -e "${key}plugged" ] || continue
		echo "$(cat "${key}device"): vendor=0x1050, product=0x0407 (Yubico YubiKey OTP+FIDO+CCID)"
	done
	;;
-I)
	for key in "$keys"/*/; do
		[ -e "${key}plugged" ] && [ "$(cat "${key}device")" = "$2" ] || continue
		cat <<INFO
proto: 0x02
major: 0x05
minor: 0x04
build: 0x03
caps: 0x05 (wink, cbor, msg)
version strings: U2F_V2, FIDO_2_0, FIDO_2_1_PRE
extension strings: credProtect, hmac-secret
transport strings: nfc, usb
algorithms: es256 (public-key), eddsa (public-key)
aaguid: c1f9a0bc1dd2404ab27f8e29047a43fd
options: rk, up, noplat, clientPin, credentialMgmtPreview
certifications: FIPS-CMVP-2 2, FIPS-CMVP-2-PHY 3
fwversion: 0x50403
maxmsgsiz: 1200
maxcredcntlst: 8
maxcredlen: 128
maxcredblob: 0
maxlargeblob: 0
minpinlen: 6
pin protocols: 2, 1
pin retries: $(cat "${key}tries")
pin change required: false
uv retries: undefined
long touch for reset: false
INFO
		exit 0
	done
	exit 1
	;;
*)
	exit 1
	;;
esac
EOF
chmod +x "$WORK/fido2-token"
cp "$WORK/fido2-token" "$WORK/bin/fido2-token"

make_disk() { # <size MiB> [<block size>] [<mkfs options>] [<MiB of files>] [<sectors of the second partition>]: a disk with a small first partition and an ext4 second one, with files
	cleanup
	rm -f "$WORK/disk.img"
	truncate -s "${1}M" "$WORK/disk.img"
	printf 'label: dos\n,16M,c\n,%s,83\n' "${5:-}" | sfdisk -q "$WORK/disk.img"
	LOOP="$(losetup -f --show -P "$WORK/disk.img")"
	local p dev
	for p in 1 2; do
		dev="${LOOP}p$p"
		[ -b "$dev" ] || mknod "$dev" b $(tr ':' ' ' <"/sys/class/block/${LOOP##*/}p$p/dev")
	done
	PART="${LOOP}p2"
	mkfs.ext4 -q -F -b "${2:-4096}" ${3:-} "$PART"
	tune2fs -T 20000101 "$PART" >/dev/null
	mkdir -p "$WORK/mnt"
	mount "$PART" "$WORK/mnt"
	for p in $(seq 1 "${4:-40}"); do
		head -c $((1024 * 1024)) /dev/urandom >"$WORK/mnt/file$p"
	done
	(cd "$WORK/mnt" && sha256sum file*) >"$WORK/sums"
	umount "$WORK/mnt"
	FS_UUID="$(blkid -p -o value -s UUID "$PART")"
	PARTUUID="$(blkid -p -o value -s PART_ENTRY_UUID "$PART")"
}

write_request() { # [<filesystem UUID>]
	cat >"$WORK/request" <<EOF
DEVICE=$PART
SOURCE=PARTUUID=$PARTUUID
FS_UUID=${1:-$FS_UUID}
NAME=$NAME
CIPHER=$CIPHER
KEY_SIZE=$KEY_SIZE
SECTOR_SIZE=4096
EOF
}

# What initramfs-tools has written on the console's line when a local-top
# script starts: the two messages that init and local_top begin before the
# scripts and end after them (log_begin_msg in its scripts/functions).
BEGUN="Begin: Mounting root file system ... Begin: Running /scripts/local-top ... "

# The script starts in a directory it cannot write to, which it has to
# leave: cryptsetup writes a temporary file in the working directory.
# Its standard input stands for the console: $STDIN, Enter by default.
# $WORK/out is what the console shows: the messages that initramfs-tools
# has begun, and then what the script writes. With QUIET=y the script runs
# as with "quiet" on the kernel command line, where initramfs-tools writes
# no such message and init passes quiet=y on.
start_script() {
	rm -f "$WORK/log"
	[ -n "${STDIN:-}" ] || printf '\n' >"$WORK/enter"
	: >"$WORK/out"
	[ "${QUIET:-n}" = y ] || printf '%s' "$BEGUN" >"$WORK/out"
	(cd /proc && PATH="$WORK/bin:$PATH" quiet="${QUIET:-n}" UCONSOLE_ENCRYPT_REQUEST="$WORK/request" \
		UCONSOLE_ENCRYPT_FUNCTIONS="$WORK/functions" UCONSOLE_ENCRYPT_ASKPASS="$WORK/askpass" \
		UCONSOLE_ENCRYPT_CRYPTTAB="$WORK/crypttab" UCONSOLE_ENCRYPT_LOG="$WORK/log" \
		UCONSOLE_ENCRYPT_KEY="$WORK/key" \
		UCONSOLE_ENCRYPT_ANSWER_SECONDS="${ANSWER_SECONDS:-300}" FAKETIME_DONT_FAKE_MONOTONIC=1 \
		timeout --foreground 600 faketime -f '@1970-01-01 00:02:00' busybox sh "$SCRIPT" \
		>>"$WORK/out" 2>&1 <"${STDIN:-$WORK/enter}")
}

result_line() { # the script's last result in its log
	grep '^result: ' "$WORK/log" 2>/dev/null | tail -n 1
}

no_secrets_logged() {
	if grep -q -F -e secret -e wrong "$WORK/log" 2>/dev/null; then
		fail "a passphrase is in the log: $(cat "$WORK/log")"
	fi
}

run_script() { # <answers>...: runs the script; its output goes to $WORK/out
	printf '%s\n' "$@" >"$WORK/answers"
	: >"$WORK/prompts"
	start_script || true
}

expect() { # <what> <expected> <actual>
	[ "$2" = "$3" ] || fail "$1: expected [$2], got [$3]; output: $(cat "$WORK/out" 2>/dev/null)"
}

fs_type() {
	blkid -p -o value -s TYPE "$PART" || true
}

check_files() { # <device>: the files on it are those of make_disk
	mount -o ro "$1" "$WORK/mnt" || fail "$1 does not mount; output: $(cat "$WORK/out")"
	(cd "$WORK/mnt" && sha256sum --quiet -c "$WORK/sums") || fail "files differ on $1"
	expect "the filesystem's UUID" "$FS_UUID" "$(blkid -p -o value -s UUID "$1")"
	umount "$WORK/mnt"
}

check_encrypted() { # [<sector size>]: the partition holds a finished LUKS2 encryption, open as $NAME
	expect "the partition's type" crypto_LUKS "$(fs_type)"
	local dump
	dump="$(cryptsetup luksDump "$PART")"
	grep -q 'online-reencrypt' <<<"$dump" && fail "the encryption is not finished; output: $(cat "$WORK/out")"
	expect "the cipher" "$CIPHER" "$(sed -n 's/^\s*cipher:\s*//p' <<<"$dump" | head -n 1)"
	expect "the sector size" "${1:-4096}" "$(sed -n 's/^\s*sector:\s*\([0-9]*\).*/\1/p' <<<"$dump" | head -n 1)"
	[ -b "/dev/mapper/$NAME" ] || fail "$NAME is not open; output: $(cat "$WORK/out")"
	check_files "/dev/mapper/$NAME"
}

# cryptsetup's progress in the script's output: the note before it, which
# follows the escape sequence that keeps the console lit, its lines, which
# it rewrites with a carriage return, and its last line.
check_progress() {
	local lines
	lines="$(tr '\r' '\n' <"$WORK/out")"
	expect "notes before the progress" 1 \
		"$(grep -c -F 'Progress follows; its first estimate of the time left is far off, the next ones are right.' <<<"$lines")"
	grep -q -E '^Progress: +[0-9]+\.[0-9]%, ETA [^,]+, +[0-9]+ [KMGT]iB written, speed +[0-9]+\.[0-9] ([KMG]i)?B/s' <<<"$lines" ||
		fail "no progress lines; output: $(cat "$WORK/out")"
	expect "last progress lines" 1 \
		"$(grep -c -E '^Finished, time [0-9]+m[0-9]+s, +[0-9]+ [KMGT]iB written, speed +[0-9]+\.[0-9] ([KMG]i)?B/s$' <<<"$lines")"
}

prompts() {
	wc -l <"$WORK/prompts" | tr -d ' '
}

echo "== encrypting in place"
# Large enough that the encryption lasts several of the half-second
# intervals at which cryptsetup draws its progress, also on a fast disk.
make_disk 2048
write_request
: >"$WORK/crypttab"
run_script "first secret" "first secret"
check_encrypted
expect "questions asked" 2 "$(prompts)"
expect "the result" "result: encrypted: encrypted, and opened as $NAME." "$(result_line)"
expect "the console's first lines" "$(printf '%s\n' "$BEGUN" "" \
	"The uConsole's system is encrypted now, as \"uconsole-encrypt --start\" set up.")" "$(head -n 3 "$WORK/out")"
grep -q 'shrinks by 32 MiB' "$WORK/log" || fail "the log does not tell the shrinking: $(cat "$WORK/log")"
grep -q -F "$(printf '\033[9;0]')" "$WORK/out" || fail "the console is not kept lit while encrypting"
check_progress
no_secrets_logged
expect "the device askpass is told about" "2" "$(grep -c "^$NAME $PART: " "$WORK/prompts")"
echo "PASS"

echo "== opening while the initramfs's crypttab has no entry for it, after a wrong passphrase"
cryptsetup close "$NAME"
run_script "wrong" "first secret"
[ -b "/dev/mapper/$NAME" ] || fail "not opened; output: $(cat "$WORK/out")"
expect "questions asked" 2 "$(prompts)"
expect "the result" "result: opened: $PART is open as $NAME." "$(result_line)"
no_secrets_logged
echo "PASS"

echo "== nothing to do when cryptroot has an entry for it"
cryptsetup close "$NAME"
printf '%s\tPARTUUID=%s\tnone\tluks\n' "$NAME" "$PARTUUID" >"$WORK/crypttab"
run_script "first secret"
[ -b "/dev/mapper/$NAME" ] && fail "opened although cryptroot has an entry for it"
expect "questions asked" 0 "$(prompts)"
expect "the result" "" "$(result_line)"
: >"$WORK/crypttab"
echo "PASS"

echo "== a device that cryptsetup cannot open for another reason than the passphrase is not asked for again"
dmsetup create uetest_holder --table "0 $(blockdev --getsz "$PART") linear $PART 0"
run_script "first secret" "first secret"
dmsetup remove uetest_holder
[ -b "/dev/mapper/$NAME" ] && fail "opened although the device is in use"
expect "questions asked" 1 "$(prompts)"
expect "the result" "result: failed: cryptsetup could not open $PART as $NAME; its message is above." "$(result_line)"
grep -q 'in use' "$WORK/log" || fail "cryptsetup's message is not in the log: $(cat "$WORK/log")"
echo "PASS"

echo "== a failed opening after the encryption asks for the passphrase"
make_disk 300
write_request
: >"$WORK/fail-open"
run_script "fourth secret" "fourth secret" "wrong" "fourth secret"
check_encrypted
expect "questions asked" 4 "$(prompts)"
expect "the result" "result: encrypted: encrypted, and opened as $NAME after asking for the passphrase." "$(result_line)"
no_secrets_logged
cryptsetup close "$NAME"
echo "PASS"

echo "== without an answer in time the uConsole starts without encrypting"
make_disk 300
write_request
printf '%s\n' secret secret >"$WORK/answers"
: >"$WORK/prompts"
rm -f "$WORK/console"
mkfifo "$WORK/console"
(sleep 30 >"$WORK/console") &
KEEP_OPEN=$!
STDIN="$WORK/console" ANSWER_SECONDS=2 start_script || true
kill "$KEEP_OPEN" 2>/dev/null || true
expect "the partition's type" ext4 "$(fs_type)"
expect "questions asked" 0 "$(prompts)"
expect "the result" "result: skipped: no answer in time: the uConsole starts without encrypting, and asks again at the next start." "$(result_line)"
echo "PASS"

echo "== an empty passphrase leaves the filesystem as it is"
make_disk 300
write_request
run_script ""
expect "the partition's type" ext4 "$(fs_type)"
expect "questions asked" 1 "$(prompts)"
expect "the result" "result: skipped: no passphrase given: the uConsole starts without encrypting, and asks again at the next start." "$(result_line)"
check_files "$PART"
echo "PASS"

echo "== differing passphrases are asked again"
run_script "one" "two" "second secret" "second secret"
check_encrypted
expect "questions asked" 4 "$(prompts)"
cryptsetup close "$NAME"
printf 'second secret' | cryptsetup open --test-passphrase --key-file=- "$PART" || fail "the second passphrase does not open it"
echo "PASS"

echo "== a filesystem of 1 KiB blocks gets 1 KiB encryption sectors"
make_disk 300 1024
write_request
run_script "secret" "secret"
check_encrypted 1024
echo "PASS"

echo "== a cipher the kernel lacks leaves the filesystem unencrypted"
make_disk 300
write_request
sed -i 's/^CIPHER=.*/CIPHER=no-such-cipher-plain64/' "$WORK/request"
run_script "secret" "secret"
expect "the partition's type" ext4 "$(fs_type)"
expect "the result" "result: failed: the encryption did not start; nothing encrypted." "$(result_line)"
grep -q '^device-mapper: ' "$WORK/log" || fail "cryptsetup's message is not in the log: $(cat "$WORK/log")"
check_files "$PART"
echo "PASS"

echo "== another filesystem than the one asked for is left alone"
make_disk 300
write_request 00000000-0000-0000-0000-000000000000
run_script "secret" "secret"
expect "the partition's type" ext4 "$(fs_type)"
expect "questions asked" 0 "$(prompts)"
expect "the result" "result: untouched: $PART holds the filesystem $FS_UUID, not 00000000-0000-0000-0000-000000000000, which was to be encrypted; nothing changed." "$(result_line)"
check_files "$PART"
echo "PASS"

interrupt() { # <signal>: starts an encryption, stops cryptsetup with the signal, then resumes it
	make_disk 2048
	write_request
	printf '%s\n' "third secret" "third secret" >"$WORK/answers"
	: >"$WORK/prompts"
	rm -f "$WORK/out"
	start_script &
	local pid=$! waited=0
	# The signal goes after cryptsetup's first progress line, which comes
	# from the running encryption. Before it, while cryptsetup sets the
	# encryption up, a SIGINT is lost: cryptsetup installs its handler
	# again before it starts encrypting, which clears a signal received
	# until then (set_int_handler in its utils_tools.c).
	until grep -q 'Progress: ' "$WORK/out" 2>/dev/null; do
		sleep 0.02
		waited=$((waited + 1))
		[ "$waited" -lt 3000 ] || fail "the encryption did not start; output: $(cat "$WORK/out")"
	done
	pkill "-$1" -x cryptsetup || fail "no cryptsetup to stop"
	wait "$pid" || true
	cryptsetup luksDump "$PART" | grep -q 'online-reencrypt' || fail "the encryption finished before the $1"
	run_script "wrong" "third secret"
	expect "the console's first lines" "$(printf '%s\n' "$BEGUN" \
		"uconsole-encrypt: the encryption of $PART was interrupted, and continues now.")" "$(head -n 2 "$WORK/out")"
	check_progress
	check_encrypted
	expect "questions asked when resuming" 2 "$(prompts)"
	expect "the result" "result: resumed: the encryption finished; $PART is open as $NAME." "$(result_line)"
	no_secrets_logged
}

echo "== a partition whose size is not a multiple of 4 KiB gets 512-byte encryption sectors"
make_disk 300 4096 "" 40 560001
write_request
run_script "secret" "secret"
check_encrypted 512
grep -q 'in sectors of 512 bytes' "$WORK/log" || fail "the log does not tell the sector size: $(cat "$WORK/log")"
cryptsetup close "$NAME"
echo "PASS"

echo "== a bigalloc filesystem is not shrunk"
make_disk 300 4096 "-O bigalloc -C 16384"
write_request
run_script "secret" "secret"
expect "the partition's type" ext4 "$(fs_type)"
case "$(result_line)" in
"result: failed: the filesystem has "*bigalloc*"; nothing encrypted.") ;;
*) fail "the result: $(result_line)" ;;
esac
check_files "$PART"
echo "PASS"

echo "== a filesystem too full to shrink by 32 MiB is left as it is"
make_disk 300 4096 "" 240
write_request
run_script "secret" "secret"
expect "the partition's type" ext4 "$(fs_type)"
case "$(result_line)" in
"result: failed: the filesystem cannot shrink to "*" blocks (its minimum: "*"); nothing encrypted.") ;;
*) fail "the result: $(result_line)" ;;
esac
check_files "$PART"
echo "PASS"

echo "== another card written from the same image, with the same identifiers, is left alone"
make_disk 300
cp "$WORK/disk.img" "$WORK/clone.img"
CLONE="$(losetup -f --show -P "$WORK/clone.img")"
[ -b "${CLONE}p2" ] || mknod "${CLONE}p2" b $(tr ':' ' ' <"/sys/class/block/${CLONE##*/}p2/dev")
expect "the clone's partition UUID" "$PARTUUID" "$(blkid -p -o value -s PART_ENTRY_UUID "${CLONE}p2")"
# The request names the partition that a search by PARTUUID does not
# find first, so taking the first match would encrypt the wrong one.
FIRST="$(readlink -f "$(blkid -l -t "PARTUUID=$PARTUUID" -o device)")"
OTHER="${CLONE}p2"
[ "$FIRST" = "$OTHER" ] && OTHER="${LOOP}p2"
PART="$OTHER"
write_request
run_script "secret" "secret"
check_encrypted
expect "the type of the partition found first" ext4 "$(blkid -p -o value -s TYPE "$FIRST")"
cryptsetup close "$NAME"
echo "PASS"

echo "== a request naming a device that holds another partition changes nothing"
make_disk 300
write_request
sed -i "s|^DEVICE=.*|DEVICE=${LOOP}p1|" "$WORK/request"
run_script "secret" "secret"
expect "the partition's type" ext4 "$(fs_type)"
expect "questions asked" 0 "$(prompts)"
expect "the console" "$(printf '%s\n' "$BEGUN" "uconsole-encrypt: ${LOOP}p1 is not the partition PARTUUID=$PARTUUID." \
	"uconsole-encrypt: the partition PARTUUID=$PARTUUID was not found; nothing done.")" "$(cat "$WORK/out")"
echo "PASS"

echo "== an encryption stopped with SIGINT continues at the next start"
interrupt INT
echo "PASS"

echo "== an encryption killed as by a power cut continues at the next start"
interrupt KILL
echo "PASS"

# The volume of the security key cases: encrypted with the passphrase
# "first secret", closed, without a request, and with what the hook puts
# into the initramfs of a system with a security key. No key is added.
make_key_volume() {
	make_disk 300
	write_request
	: >"$WORK/crypttab"
	run_script "first secret" "first secret"
	check_encrypted
	cryptsetup close "$NAME"
	rm -f "$WORK/request"
	rm -rf "$WORK/keys"
	mkdir "$WORK/keys"
	printf 'DEVICE=%s\nSOURCE=PARTUUID=%s\nNAME=%s\n' "$PART" "$PARTUUID" "$NAME" >"$WORK/key"
}

# Adds a security key to the volume as systemd-cryptenroll does: with a
# key slot that opens with what the key gives, and a token that names the
# slot and a credential on the key and asks for the PIN and a touch. A key
# that is there already is added once more, with one more credential.
add_key() { # <name> <device> <PIN>
	local dir="$WORK/keys/$1" slot credential
	slot="$(($(cryptsetup luksDump "$PART" | grep -c '^ *[0-9]*: luks2$')))"
	mkdir -p "$dir"
	echo "$2" >"$dir/device"
	printf '%s' "$3" >"$dir/pin"
	credential="$(printf 'the credential of key slot %s, on the key %s' "$slot" "$1" | base64 -w0)"
	echo "$credential" >>"$dir/credential"
	printf 'what the key %s gives for this volume' "$1" | base64 -w0 >"$dir/secret"
	printf 'first secret' | cryptsetup luksAddKey --batch-mode --pbkdf pbkdf2 --pbkdf-force-iterations 1000 \
		--key-file=- --new-key-slot "$slot" "$PART" "$dir/secret"
	printf '{"type":"systemd-fido2","keyslots":["%s"],"fido2-credential":"%s","fido2-salt":"MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=","fido2-rp":"io.systemd.cryptsetup","fido2-clientPin-required":true,"fido2-up-required":true,"fido2-uv-required":false}' \
		"$slot" "$credential" | cryptsetup token import --json-file - "$PART"
}

# Before a case: the device is closed, and every key is plugged in, is
# touched when asked, has 8 PIN tries and has received no PIN.
reset_keys() {
	local dir
	cryptsetup close "$NAME" 2>/dev/null || true
	for dir in "$WORK"/keys/*/; do
		[ -d "$dir" ] || continue
		echo 8 >"${dir}tries"
		: >"${dir}plugged"
		: >"${dir}touched"
		: >"${dir}attempts"
	done
	rm -f "$WORK/plug-at-question"
	cp "$WORK/fido2-token" "$WORK/bin/fido2-token"
}

attempts() { # <key>: the PINs that reached the key
	wc -l <"$WORK/keys/$1/attempts" | tr -d ' '
}
tries() { # <key>
	cat "$WORK/keys/$1/tries"
}
question() { # <n>: the n-th question of the run
	sed -n "${1}p" "$WORK/prompts"
}
pin_question() { # <tries>
	echo "$NAME $PART: PIN of the security key ($1 tries left): "
}
passphrase_question() {
	echo "$NAME $PART: Passphrase of the uConsole's disk ($NAME): "
}
# What the console shows of a start that the key opens at the first try,
# and of one that the passphrase opens with no key plugged in.
shown_with_key() {
	printf '%s\n' "Leave the PIN empty to type the passphrase instead." "PIN of the security key (8 tries left): " \
		"Touch the security key when it blinks." "uconsole-encrypt: $PART is open as $NAME, with the security key."
}
shown_with_passphrase() {
	printf '%s\n' "Leave the passphrase empty to use the security key." "Passphrase of the uConsole's disk ($NAME): " \
		"uconsole-encrypt: $PART is open as $NAME."
}
said() { # <text>: the script's output has the text
	grep -q -F -- "$1" "$WORK/out" || fail "the output lacks [$1]: $(cat "$WORK/out")"
}
not_said() { # <text>
	! grep -q -F -- "$1" "$WORK/out" || fail "the output has [$1]: $(cat "$WORK/out")"
}
opened_with_key="result: opened: %s is open as $NAME, with the security key."
opened_with_passphrase="result: opened: %s is open as $NAME."
check_opened() { # <result line format>: the device is open with its files, and the result says how
	[ -b "/dev/mapper/$NAME" ] || fail "not opened; output: $(cat "$WORK/out")"
	check_files "/dev/mapper/$NAME"
	# shellcheck disable=SC2059
	expect "the result" "$(printf "$1" "$PART")" "$(result_line)"
	no_secrets_logged
}
check_closed() {
	[ ! -b "/dev/mapper/$NAME" ] || fail "opened; output: $(cat "$WORK/out")"
}

echo "== a device without a security key's token is left to cryptroot"
make_key_volume
run_script "first secret"
check_closed
expect "questions asked" 0 "$(prompts)"
expect "the result" "" "$(result_line)"
echo "PASS"

echo "== a security key opens the device with its PIN and a touch"
add_key a /dev/hidraw2 "pin-secret-1"
reset_keys
run_script "pin-secret-1"
check_opened "$opened_with_key"
expect "questions asked" 1 "$(prompts)"
expect "the question" "$(pin_question 8)" "$(question 1)"
expect "PINs that reached the key" 1 "$(attempts a)"
expect "the key's PIN tries" 8 "$(tries a)"
said "Touch the security key when it blinks."
not_said "Asking FIDO2 token for authentication."
grep -q -E '^[0-9]+\.[0-9]+ s after the kernel started, security keys plugged in: 1, with 8 PIN tries left$' "$WORK/log" ||
	fail "the log does not tell the key it found: $(cat "$WORK/log")"
echo "PASS"

echo "== what the script shows starts on a line of its own, after the messages that initramfs-tools has begun"
reset_keys
run_script "pin-secret-1"
check_opened "$opened_with_key"
expect "the console" "$(printf '%s\n' "$BEGUN" "$(shown_with_key)")" "$(cat "$WORK/out")"
echo "PASS"

echo "== with \"quiet\" on the kernel command line no line is open, and the script adds none"
reset_keys
QUIET=y run_script "pin-secret-1"
check_opened "$opened_with_key"
expect "the console" "$(shown_with_key)" "$(cat "$WORK/out")"
echo "PASS"

echo "== a device that is open already is left as it is"
run_script "pin-secret-1"
[ -b "/dev/mapper/$NAME" ] || fail "closed; output: $(cat "$WORK/out")"
expect "questions asked" 0 "$(prompts)"
expect "the result" "" "$(result_line)"
expect "PINs that reached the key" 1 "$(attempts a)"
echo "PASS"

echo "== a PIN that is not the key's costs the key one try, and the PIN is asked for again"
reset_keys
run_script "wrong-pin" "pin-secret-1"
check_opened "$opened_with_key"
expect "questions asked" 2 "$(prompts)"
expect "the first question" "$(pin_question 8)" "$(question 1)"
expect "the second question" "$(pin_question 7)" "$(question 2)"
expect "PINs that reached the key" 2 "$(attempts a)"
expect "the key's PIN tries after the right PIN" 8 "$(tries a)"
said "uconsole-encrypt: that PIN is not the key's; the key has 7 PIN tries left."
not_said "PIN of security token incorrect."
expect "the log, without the times" "$(printf '%s\n' \
	"s after the kernel started, security keys plugged in: 1, with 8 PIN tries left" \
	"Asking FIDO2 token for authentication." \
	"Please confirm presence on security token to unlock." \
	"PIN of security token incorrect." \
	"that PIN is not the key's; the key has 7 PIN tries left." \
	"s after the kernel started, security keys plugged in: 1, with 7 PIN tries left" \
	"result: opened: $PART is open as $NAME, with the security key.")" \
	"$(sed -E 's/^[0-9]+\.[0-9]+ s after/s after/' "$WORK/log")"
echo "PASS"

echo "== without the key the passphrase opens the device"
reset_keys
rm "$WORK/keys/a/plugged"
run_script "first secret"
check_opened "$opened_with_passphrase"
expect "questions asked" 1 "$(prompts)"
expect "the question" "$(passphrase_question)" "$(question 1)"
expect "PINs that reached the key" 0 "$(attempts a)"
not_said "no security key is plugged in"
expect "the console" "$(printf '%s\n' "$BEGUN" "$(shown_with_passphrase)")" "$(cat "$WORK/out")"
echo "PASS"

echo "== a key that comes up a moment after the script starts gets the first question"
reset_keys
rm "$WORK/keys/a/plugged"
(sleep 0.3 && : >"$WORK/keys/a/plugged") &
run_script "pin-secret-1"
wait
check_opened "$opened_with_key"
expect "questions asked" 1 "$(prompts)"
expect "the question" "$(pin_question 8)" "$(question 1)"
echo "PASS"

echo "== a passphrase that does not open the device is asked for again"
reset_keys
rm "$WORK/keys/a/plugged"
run_script "wrong" "first secret"
check_opened "$opened_with_passphrase"
expect "questions asked" 2 "$(prompts)"
expect "the second question" "$(passphrase_question)" "$(question 2)"
said "uconsole-encrypt: that passphrase does not open $PART."
echo "PASS"

echo "== an empty answer changes from the key's PIN to the passphrase"
reset_keys
run_script "" "first secret"
check_opened "$opened_with_passphrase"
expect "questions asked" 2 "$(prompts)"
expect "the first question" "$(pin_question 8)" "$(question 1)"
expect "the second question" "$(passphrase_question)" "$(question 2)"
expect "PINs that reached the key" 0 "$(attempts a)"
expect "the key's PIN tries" 8 "$(tries a)"
echo "PASS"

echo "== an empty answer changes from the passphrase to a key that was plugged in meanwhile"
reset_keys
rm "$WORK/keys/a/plugged"
echo a >"$WORK/plug-at-question"
run_script "" "pin-secret-1"
check_opened "$opened_with_key"
expect "questions asked" 2 "$(prompts)"
expect "the first question" "$(passphrase_question)" "$(question 1)"
expect "the second question" "$(pin_question 8)" "$(question 2)"
expect "PINs that reached the key" 1 "$(attempts a)"
echo "PASS"

echo "== an empty answer without a key plugged in asks for the passphrase again"
reset_keys
rm "$WORK/keys/a/plugged"
run_script "" "first secret"
check_opened "$opened_with_passphrase"
expect "questions asked" 2 "$(prompts)"
expect "the second question" "$(passphrase_question)" "$(question 2)"
said "uconsole-encrypt: no security key is plugged in."
echo "PASS"

echo "== a key with 2 PIN tries left is not asked for its PIN"
reset_keys
echo 2 >"$WORK/keys/a/tries"
run_script "first secret"
check_opened "$opened_with_passphrase"
expect "questions asked" 1 "$(prompts)"
expect "the question" "$(passphrase_question)" "$(question 1)"
expect "PINs that reached the key" 0 "$(attempts a)"
expect "the key's PIN tries" 2 "$(tries a)"
said "uconsole-encrypt: the security key has 2 PIN tries left, too few to risk one here: its PIN is not asked for. On the started system, \"sudo uconsole-encrypt --test-key\" sets the tries back with the right PIN."
echo "PASS"

echo "== a key with 3 PIN tries left is asked for its PIN"
reset_keys
echo 3 >"$WORK/keys/a/tries"
run_script "pin-secret-1"
check_opened "$opened_with_key"
expect "questions asked" 1 "$(prompts)"
expect "the question" "$(pin_question 3)" "$(question 1)"
expect "the key's PIN tries" 8 "$(tries a)"
echo "PASS"

echo "== a key that does not say its PIN tries is not asked for its PIN"
reset_keys
echo undefined >"$WORK/keys/a/tries"
run_script "first secret"
check_opened "$opened_with_passphrase"
expect "questions asked" 1 "$(prompts)"
expect "PINs that reached the key" 0 "$(attempts a)"
said "uconsole-encrypt: the security key does not say how many PIN tries it has left; its PIN is not asked for."
echo "PASS"

echo "== a key that is not touched does not open the device, and keeps its PIN tries"
reset_keys
rm "$WORK/keys/a/touched"
run_script "pin-secret-1" "" "first secret"
check_opened "$opened_with_passphrase"
expect "questions asked" 3 "$(prompts)"
expect "the second question" "$(pin_question 8)" "$(question 2)"
expect "PINs that reached the key" 1 "$(attempts a)"
expect "the key's PIN tries" 8 "$(tries a)"
said "Token action timeout. (User didn't interact with token quickly enough.)"
said "uconsole-encrypt: the security key did not open $PART."
not_said "that PIN is not the key's"
echo "PASS"

echo "== without fido2-token the device is left to cryptroot"
reset_keys
rm "$WORK/bin/fido2-token"
run_script "pin-secret-1"
check_closed
expect "questions asked" 0 "$(prompts)"
expect "the result" "" "$(result_line)"
echo "PASS"

echo "== a device that cryptsetup cannot open for another reason is left to cryptroot"
reset_keys
dmsetup create uetest_holder --table "0 $(blockdev --getsz "$PART") linear $PART 0"
run_script "pin-secret-1" "" "first secret"
dmsetup remove uetest_holder
check_closed
expect "questions asked" 3 "$(prompts)"
expect "PINs that reached the key" 1 "$(attempts a)"
expect "the key's PIN tries" 8 "$(tries a)"
said "uconsole-encrypt: the security key did not open $PART."
expect "the result" "result: failed: cryptsetup could not open $PART as $NAME (exit code 5); its message is above." "$(result_line)"
grep -q 'in use' "$WORK/log" || fail "cryptsetup's message is not in the log: $(cat "$WORK/log")"
echo "PASS"

echo "== of two keys added, the one plugged in opens the device, and its PIN reaches no other"
add_key b /dev/hidraw4 "pin-secret-2"
reset_keys
rm "$WORK/keys/a/plugged"
run_script "wrong-pin" "pin-secret-2"
check_opened "$opened_with_key"
expect "questions asked" 2 "$(prompts)"
expect "the second question" "$(pin_question 7)" "$(question 2)"
expect "PINs that reached the key plugged in" 2 "$(attempts b)"
expect "PINs that reached the other key" 0 "$(attempts a)"
expect "the other key's PIN tries" 8 "$(tries a)"
echo "PASS"

echo "== a key that is added twice loses one try to a PIN that is not its own"
add_key b /dev/hidraw4 "pin-secret-2"
reset_keys
rm "$WORK/keys/a/plugged"
run_script "wrong-pin" "pin-secret-2"
check_opened "$opened_with_key"
expect "questions asked" 2 "$(prompts)"
expect "the second question" "$(pin_question 7)" "$(question 2)"
expect "PINs that reached the key, one of them its own" 2 "$(attempts b)"
expect "PINs that reached the other key" 0 "$(attempts a)"
echo "PASS"

echo "== with two keys plugged in no PIN is asked for"
reset_keys
run_script "first secret"
check_opened "$opened_with_passphrase"
expect "questions asked" 1 "$(prompts)"
expect "the question" "$(passphrase_question)" "$(question 1)"
expect "PINs that reached the first key" 0 "$(attempts a)"
expect "PINs that reached the second key" 0 "$(attempts b)"
said "uconsole-encrypt: 2 security keys are plugged in; the PIN is asked for with one of them alone."
echo "PASS"

echo "== while cryptroot has no entry for the device, a security key opens it as well"
reset_keys
rm "$WORK/keys/b/plugged"
write_request
: >"$WORK/crypttab"
run_script "pin-secret-1"
check_opened "$opened_with_key"
expect "questions asked" 1 "$(prompts)"
expect "the question" "$(pin_question 8)" "$(question 1)"
echo "PASS"

echo "== and without the key, the passphrase, asked for once"
reset_keys
rm "$WORK/keys/a/plugged" "$WORK/keys/b/plugged"
run_script "first secret"
check_opened "$opened_with_passphrase"
expect "questions asked" 1 "$(prompts)"
expect "the question" "$(passphrase_question)" "$(question 1)"
rm -f "$WORK/request"
echo "PASS"

echo "== with a token removed from between two others, the key of the token after the gap opens the device"
printf 'first secret' | cryptsetup luksKillSlot --batch-mode --key-file=- "$PART" 2 ||
	fail "cryptsetup could not remove the key slot 2"
cryptsetup token remove --token-id 1 "$PART" || fail "cryptsetup could not remove the token 1"
expect "the tokens of security keys that are left" "0 2" \
	"$(cryptsetup luksDump "$PART" | sed -n 's/^ *\([0-9][0-9]*\): systemd-fido2$/\1/p' | tr '\n' ' ' | sed 's/ $//')"
reset_keys
rm "$WORK/keys/a/plugged"
run_script "pin-secret-2"
check_opened "$opened_with_key"
expect "questions asked" 1 "$(prompts)"
expect "the question" "$(pin_question 8)" "$(question 1)"
expect "PINs that reached the key plugged in" 1 "$(attempts b)"
expect "PINs that reached the other key" 0 "$(attempts a)"
echo "PASS"

echo "== a security key's setup for a partition that holds an unencrypted filesystem changes nothing"
make_disk 300
rm -f "$WORK/request"
printf 'DEVICE=%s\nSOURCE=PARTUUID=%s\nNAME=%s\n' "$PART" "$PARTUUID" "$NAME" >"$WORK/key"
run_script "pin-secret-1" "first secret"
expect "the partition's type" ext4 "$(fs_type)"
expect "questions asked" 0 "$(prompts)"
expect "the result" "" "$(result_line)"
check_files "$PART"
echo "PASS"

echo "== without a request and without a security key's setup the script does nothing"
reset_keys
rm "$WORK/key"
run_script "pin-secret-1"
check_closed
expect "questions asked" 0 "$(prompts)"
[ ! -e "$WORK/log" ] || fail "the script wrote a log: $(cat "$WORK/log")"
echo "PASS"

echo "All conversion tests passed."
