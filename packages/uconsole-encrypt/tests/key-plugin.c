/*
 * A stand-in for systemd's cryptsetup plugin for FIDO2 security keys
 * (libcryptsetup-token-systemd-fido2.so), for conversion-test.sh, where
 * no security key can be plugged in. cryptsetup loads it from the folder
 * that its option --external-tokens-path names, for tokens of the type
 * systemd-fido2, and calls it as it calls systemd's.
 *
 * The keys are folders under $UETEST_KEYS, one a key, with these files:
 *   plugged     the key is plugged in while this file is there
 *   credential  the credentials on the key, one a line: a token belongs
 *               to the key that holds the token's "fido2-credential"
 *   pin         the key's PIN
 *   tries       the PIN tries the key has left
 *   touched     the person touches the key while this file is there
 *   secret      what the key gives for the token: the passphrase of the
 *               token's key slot
 *   attempts    gets a line for each PIN that reached the key
 *
 * It answers cryptsetup as systemd's plugin does (systemd 262:
 * cryptsetup-token-systemd-fido2.c, luks2-fido2.c, libfido2-util.c):
 *   -ENOANO  the token wants a PIN and none came, or the PIN is not the
 *            key's, which costs the key a try
 *   -EAGAIN  no key that is plugged in holds the token's credential; a
 *            key that holds another credential gets no PIN
 *   -ENOSTR  the PIN is the key's, which sets its tries back to 8, but
 *            the key was not touched
 *   0        with the key's secret, when the PIN is the key's and the
 *            key was touched
 * and prints systemd's lines to standard error, before the PIN goes to
 * the key and when the key refuses.
 *
 * For luksDump it prints the token's credential, and sends that and all
 * that cryptsetup prints after it to standard error, as the plugin of
 * systemd 262 to 262.2 does (systemd/systemd issue 45214).
 */
#include <dirent.h>
#include <errno.h>
#include <libcryptsetup.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define PIN_TRIES 8

static const char *keys_dir(void)
{
	const char *dir = getenv("UETEST_KEYS");

	return dir ? dir : "/nonexistent";
}

/* Reads a file of a key, without a newline at its end; 0 when it is there. */
static int read_file(const char *key, const char *name, char *buffer, size_t size)
{
	char path[PATH_MAX];
	size_t length;
	FILE *f;

	snprintf(path, sizeof(path), "%s/%s/%s", keys_dir(), key, name);
	f = fopen(path, "r");
	if (!f)
		return -1;
	length = fread(buffer, 1, size - 1, f);
	fclose(f);
	while (length > 0 && buffer[length - 1] == '\n')
		length--;
	buffer[length] = '\0';
	return 0;
}

static void write_file(const char *key, const char *name, const char *mode, const char *text)
{
	char path[PATH_MAX];
	FILE *f;

	snprintf(path, sizeof(path), "%s/%s/%s", keys_dir(), key, name);
	f = fopen(path, mode);
	if (!f)
		return;
	fputs(text, f);
	fclose(f);
}

static int has_file(const char *key, const char *name)
{
	char path[PATH_MAX];

	snprintf(path, sizeof(path), "%s/%s/%s", keys_dir(), key, name);
	return access(path, F_OK) == 0;
}

/* The value of "fido2-credential" in the token's JSON. */
static int token_credential(struct crypt_device *cd, int token, char *buffer, size_t size)
{
	const char *json, *start, *end;

	if (crypt_token_json_get(cd, token, &json) < 0)
		return -1;
	start = strstr(json, "\"fido2-credential\"");
	if (!start)
		return -1;
	start = strchr(start + strlen("\"fido2-credential\""), '"');
	if (!start)
		return -1;
	start++;
	end = strchr(start, '"');
	if (!end || (size_t)(end - start) >= size)
		return -1;
	memcpy(buffer, start, end - start);
	buffer[end - start] = '\0';
	return 0;
}

/* Whether the key holds the credential. */
static int holds(const char *key, const char *wanted)
{
	char held[8192], *line, *state = NULL;

	if (read_file(key, "credential", held, sizeof(held)) < 0)
		return 0;
	for (line = strtok_r(held, "\n", &state); line; line = strtok_r(NULL, "\n", &state))
		if (strcmp(line, wanted) == 0)
			return 1;
	return 0;
}

/* Asks one key, which holds the token's credential, with the PIN. */
static int ask_key(const char *key, const char *pin, size_t pin_size, char **secret, size_t *secret_size)
{
	char own_pin[256], tries_text[32], secret_text[1024];
	int tries;

	if (read_file(key, "pin", own_pin, sizeof(own_pin)) < 0 ||
	    read_file(key, "tries", tries_text, sizeof(tries_text)) < 0)
		return -EIO;
	tries = atoi(tries_text);

	fprintf(stderr, "Asking FIDO2 token for authentication.\n");
	fprintf(stderr, "Please confirm presence on security token to unlock.\n");

	if (pin_size != strlen(own_pin) || memcmp(pin, own_pin, pin_size) != 0) {
		write_file(key, "attempts", "a", "a PIN that is not the key's\n");
		snprintf(tries_text, sizeof(tries_text), "%d\n", tries > 0 ? tries - 1 : 0);
		write_file(key, "tries", "w", tries_text);
		fprintf(stderr, "PIN of security token incorrect.\n");
		return -ENOANO;
	}
	write_file(key, "attempts", "a", "the key's PIN\n");
	snprintf(tries_text, sizeof(tries_text), "%d\n", PIN_TRIES);
	write_file(key, "tries", "w", tries_text);

	if (!has_file(key, "touched")) {
		fprintf(stderr, "Token action timeout. (User didn't interact with token quickly enough.)\n");
		return -ENOSTR;
	}
	if (read_file(key, "secret", secret_text, sizeof(secret_text)) < 0)
		return -EIO;
	*secret = strdup(secret_text);
	if (!*secret)
		return -ENOMEM;
	*secret_size = strlen(secret_text);
	return 0;
}

int cryptsetup_token_open_pin(struct crypt_device *cd, int token, const char *pin, size_t pin_size,
			      char **secret, size_t *secret_size, void *usrptr)
{
	char wanted[1024];
	struct dirent **keys;
	int count, i, result = -EAGAIN;

	(void)usrptr;
	if (token_credential(cd, token, wanted, sizeof(wanted)) < 0)
		return -EINVAL;
	/* The token wants a PIN: without one no key is asked. */
	if (!pin)
		return -ENOANO;

	count = scandir(keys_dir(), &keys, NULL, alphasort);
	for (i = 0; i < count; i++) {
		const char *key = keys[i]->d_name;

		if (result == -EAGAIN && key[0] != '.' && has_file(key, "plugged") && holds(key, wanted))
			result = ask_key(key, pin, pin_size, secret, secret_size);
		free(keys[i]);
	}
	if (count >= 0)
		free(keys);
	return result;
}

int cryptsetup_token_open(struct crypt_device *cd, int token, char **secret, size_t *secret_size, void *usrptr)
{
	return cryptsetup_token_open_pin(cd, token, NULL, 0, secret, secret_size, usrptr);
}

static void log_to_stderr(int level, const char *message, void *usrptr)
{
	(void)level;
	(void)usrptr;
	fputs(message, stderr);
}

void cryptsetup_token_dump(struct crypt_device *cd, const char *json)
{
	(void)json;
	crypt_set_log_callback(NULL, log_to_stderr, NULL);
	crypt_log(cd, CRYPT_LOG_NORMAL, "\tfido2-credential: the stand-in's\n");
}

void cryptsetup_token_buffer_free(void *buffer, size_t buffer_size)
{
	memset(buffer, 0, buffer_size);
	free(buffer);
}

const char *cryptsetup_token_version(void)
{
	return "1.0 the stand-in of uconsole-encrypt's tests";
}
