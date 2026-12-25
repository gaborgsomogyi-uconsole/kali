#!/bin/bash
#
# Tests uconsole-encrypt's initramfs script with cryptsetup on loop
# devices: encrypting a filesystem in place, resuming after an interrupted
# and after a killed encryption, opening the encrypted device, and leaving
# alone what it must not touch. Every case checks the files on the
# filesystem against their SHA-256 from before.
#
# Runs as root in a privileged container with cryptsetup, e2fsprogs,
# util-linux, fdisk, faketime and busybox, whose sh runs the script, as in
# the initramfs: conversion-test.sh <local-top script>
# The script runs with the clock at the start of 1970, as in the uConsole's
# initramfs, which has no clock, on filesystems last checked before their
# last mount, as a system that has been running is.
# CIPHER and KEY_SIZE choose the cipher, as the container's kernel may lack
# Adiantum; the steps do not depend on the cipher.
set -euo pipefail

SCRIPT="$(readlink -f "$1")"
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
# notes the device it asks for and the prompt in $WORK/prompts.
cat >"$WORK/askpass" <<EOF
#!/bin/sh
echo "\$CRYPTTAB_NAME \$CRYPTTAB_SOURCE: \$1" >>"$WORK/prompts"
answer="\$(head -n 1 "$WORK/answers")"
sed -i 1d "$WORK/answers"
printf '%s' "\$answer"
EOF
chmod +x "$WORK/askpass"
# cryptsetup, but "open" fails once while $WORK/fail-open exists.
mkdir -p "$WORK/bin"
cat >"$WORK/bin/cryptsetup" <<EOF
#!/bin/sh
if [ "\$1" = open ] && [ -e "$WORK/fail-open" ]; then
	rm -f "$WORK/fail-open"
	exit 2
fi
exec $(command -v cryptsetup) "\$@"
EOF
chmod +x "$WORK/bin/cryptsetup"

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

# The script starts in a directory it cannot write to, which it has to
# leave: cryptsetup writes a temporary file in the working directory.
# Its standard input stands for the console: $STDIN, Enter by default.
start_script() {
	rm -f "$WORK/log"
	[ -n "${STDIN:-}" ] || printf '\n' >"$WORK/enter"
	(cd /proc && PATH="$WORK/bin:$PATH" UCONSOLE_ENCRYPT_REQUEST="$WORK/request" \
		UCONSOLE_ENCRYPT_FUNCTIONS="$WORK/functions" UCONSOLE_ENCRYPT_ASKPASS="$WORK/askpass" \
		UCONSOLE_ENCRYPT_CRYPTTAB="$WORK/crypttab" UCONSOLE_ENCRYPT_LOG="$WORK/log" \
		UCONSOLE_ENCRYPT_ANSWER_SECONDS="${ANSWER_SECONDS:-300}" FAKETIME_DONT_FAKE_MONOTONIC=1 \
		timeout --foreground 600 faketime -f '@1970-01-01 00:02:00' busybox sh "$SCRIPT" \
		>"$WORK/out" 2>&1 <"${STDIN:-$WORK/enter}")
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
	grep -q 'was interrupted' "$WORK/out" || fail "no resume; output: $(cat "$WORK/out")"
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
grep -q "${LOOP}p1 is not the partition PARTUUID=$PARTUUID" "$WORK/out" || fail "no message; output: $(cat "$WORK/out")"
echo "PASS"

echo "== an encryption stopped with SIGINT continues at the next start"
interrupt INT
echo "PASS"

echo "== an encryption killed as by a power cut continues at the next start"
interrupt KILL
echo "PASS"

echo "All conversion tests passed."
