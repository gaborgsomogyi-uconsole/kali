/*
 * Runs brcmf_c_preinit_dcmds(), the driver's function that sets the Wi-Fi
 * firmware up each time it was loaded, against a stand-in for the
 * firmware, and prints the radio measurements that the firmware offers an
 * access point afterwards. The stand-in starts with what the firmware
 * 7.45.206 of a uConsole offers by itself; a second one has no radio
 * measurements and refuses to set them.
 *
 * build-packages.sh takes the function (preinit.c) and the driver's
 * definitions that it needs (definitions.h) from the packaged source.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef uint8_t u8;
typedef int8_t s8;
typedef uint32_t u32;
typedef int32_t s32;
typedef uint32_t __le32;

#include "definitions.h"

#define ETH_ALEN 6
#define BRCMF_EVENTING_MASK_LEN 27
#define BRCMF_E_IF 54
#define le32_to_cpu(value) (value)
#define setbit(bits, n) ((bits)[(n) / 8] |= 1 << (n) % 8)
#define strscpy(to, from, size) snprintf((char *)(to), size, "%s", from)
#define strreplace(text, from, to) ((void)(text))
#define bphy_err(drvr, ...) ((void)(drvr), printf(__VA_ARGS__))
#define brcmf_info(...) ((void)0)
#define brcmf_dbg(...) ((void)0)

struct wiphy { u8 perm_addr[ETH_ALEN]; };
struct brcmf_bus { u32 chip, chiprev; };
struct brcmf_pub {
	struct wiphy *wiphy;
	struct brcmf_bus *bus_if;
	struct brcmf_rev_info revinfo;
	u8 mac[ETH_ALEN];
	char fwver[32];
	u8 clmver[BRCMF_DCMD_SMLEN];
};
struct brcmf_if { struct brcmf_pub *drvr; u8 mac_addr[ETH_ALEN]; };

/* What the firmware offers: the five octets of the element that it sends
 * to an access point (IEEE 802.11, RM Enabled Capabilities). */
static u8 offered[5];
static int has_measurements;

static s32 brcmf_fil_iovar_data_set(struct brcmf_if *ifp, char *name, const void *data, u32 len)
{
	if (strcmp(name, "rrm"))
		return 0;
	if (!has_measurements || len != sizeof(offered))
		return -EBADE;
	memcpy(offered, data, len);
	return 0;
}

static s32 brcmf_fil_iovar_data_get(struct brcmf_if *ifp, char *name, void *data, u32 len)
{
	memset(data, 0xa5, len);
	if (!strcmp(name, "ver") || !strcmp(name, "clmver"))
		strscpy(data, "wl0: version 7.45.206 FWID 01-88ee44ea\n", len);
	return 0;
}

static s32 brcmf_fil_cmd_data_get(struct brcmf_if *ifp, u32 cmd, void *data, u32 len)
{
	memset(data, 0, len);
	return 0;
}

static s32 brcmf_fil_iovar_int_set(struct brcmf_if *ifp, char *name, u32 value) { return 0; }
static s32 brcmf_fil_cmd_int_set(struct brcmf_if *ifp, u32 cmd, u32 value) { return 0; }
static int brcmf_c_process_clm_blob(struct brcmf_if *ifp) { return 0; }
static void brcmf_c_set_joinpref_default(struct brcmf_if *ifp) { }
static char *brcmf_chip_name(u32 chip, u32 rev, char *name, u32 len) { return name; }

#include "preinit.c"

int main(void)
{
	static const u8 by_itself[5] = { 0x32, 0x48, 0x01, 0x00, 0x00 };
	static struct wiphy wiphy;
	static struct brcmf_bus bus;
	static struct brcmf_pub drvr = { .wiphy = &wiphy, .bus_if = &bus };
	struct brcmf_if ifp = { .drvr = &drvr };
	int err;

	memcpy(offered, by_itself, sizeof(offered));
	has_measurements = 1;
	err = brcmf_c_preinit_dcmds(&ifp);
	printf("with measurements: result %d, offers %02x %02x %02x %02x %02x\n", err,
	       offered[0], offered[1], offered[2], offered[3], offered[4]);
	has_measurements = 0;
	err = brcmf_c_preinit_dcmds(&ifp);
	printf("without measurements: result %d\n", err);
	return 0;
}
