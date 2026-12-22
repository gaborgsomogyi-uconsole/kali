# Hardware check

A new image is accepted when it does everything the previous image did on
the uConsole, plus what it is meant to add. This page lists what to check
by hand and how to compare the two images objectively.

## Compare the two images

1. Boot the previous image, open a terminal and run
   `sudo ./collect.sh old.txt` (copy `collect.sh` to the uConsole first).
2. Boot the new image and run `sudo ./collect.sh new.txt`.
3. Compare: `diff -u old.txt new.txt`.

Expected differences: the kernel release and packages, file checksums,
battery and brightness readings. Anything else, especially a module that
is no longer loaded or a new kernel warning or error, needs a look.

## Check by hand

| Area | How | Expected |
|---|---|---|
| Boot | Power on | Desktop or login on the built-in screen |
| Kernel and its repository | `uname -r`; then `sudo apt update` and `apt policy linux-image-uconsole-rpi-v8` | `uname -r` prints the release in the `Kernel:` line of the image's `.info` file. apt shows the same version as installed and as candidate, from `https://gaborgsomogyi-uconsole.github.io/apt kali/main`, so later kernel versions come with `apt upgrade` |
| Screen | Look at the login screen and desktop | Picture on the built-in screen, rotated correctly |
| Backlight | `cat /sys/class/backlight/*/max_brightness`, then write a lower and a higher value to `brightness` | Screen dims and brightens |
| Keyboard | Type in a terminal, try Fn combinations | Every key works |
| Trackball and mouse buttons | Move the pointer, click | Pointer moves, clicks register |
| Battery | `grep -H . /sys/class/power_supply/*/capacity /sys/class/power_supply/*/status` | A plausible percentage; the battery status changes between Charging and Discharging when the charger is plugged in or out |
| Charger | Plug and unplug the USB-C charger | The battery status follows |
| Power off | Shut down from the menu | The uConsole switches off completely |
| Wi-Fi | Connect to a network | Connects and passes traffic |
| Wi-Fi monitor mode | `sudo airmon-ng start wlan0`, then `iw dev` | An interface of type monitor appears, and `sudo airodump-ng <that interface>` lists access points (needs the nexmon DKMS module, see `dkms status`) |
| Bluetooth | Pair a device | Pairs and works |
| GPIO lines | `sudo pinctrl get 10,11` | Two lines: GPIO 10 an input (`ip`) without pull (`pn`), GPIO 11 an output (`op`), as `uconsole-audio` sets them up |
| Speaker and headphone jack | `systemctl status uconsole-audio`; play a sound, then plug headphones in and out while it plays | The service is active (running). Without headphones the speaker plays; with headphones plugged in the headphones play and the speaker is silent, about a second after each change |
| 4G (images with 4G support) | `sudo uconsole-4g-cm4 enable`, then `mmcli -L` | `mmcli -L` lists the modem |
| Upgrade | `sudo apt update && sudo apt full-upgrade`, then reboot | Finishes without errors, raspi-firmware included, and asks nothing about `/etc/ssh/sshd_config` (note any other configuration file it asks about). After the reboot `uname -r` still ends in `-uconsole-rpi-v8`, and the screen and keyboard work |
