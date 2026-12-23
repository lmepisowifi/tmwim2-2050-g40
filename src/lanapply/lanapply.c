/* ---------------------------------------------------------------------------
 * lmepisowifi — SPDX-License-Identifier: AGPL-3.0-or-later
 * Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
 * ---------------------------------------------------------------------------
 *
 * lanapply - what the vendor's Bridging and Loop Detection pages do besides
 * brctl, from the vendor's own libmib.so (dlopen/dlsym, like wlanapply):
 *
 *   lanapply check        which of the functions this firmware has; changes nothing
 *   lanapply stp on|off   rtk_fc_stp_clean(), and for "on" rtk_fc_stp_setup(): the
 *                         switch chip hands spanning tree frames to the kernel.
 *                         Without it `brctl stp br0 on` hears nothing on the LAN ports.
 *   lanapply loop         setupLBD(): stop /bin/loopback, start it if LBD_ENABLE is 1
 *
 * Exit: 0 ok | 2 usage | 3 this firmware does not have it | 8 the function failed
 * Build: lanapply_build.sh
 * ------------------------------------------------------------------------- */
#define RTLD_LAZY   1
#define RTLD_GLOBAL 4
extern void *dlopen(const char *, int);
extern void *dlsym(void *, const char *);
extern int printf(const char *, ...), strcmp(const char *, const char *);

static const char *const deps[] = { "libpthread.so.0", "librt.so.1", "libvoip_manager.so", "libmd5.so", "librtk.so", 0 };

int main(int argc, char **argv)
{
    static const char *const names[] = { "rtk_fc_stp_setup", "rtk_fc_stp_clean", "setupLBD" };
    void *h, *f[3];
    int i, on;

    if (argc < 2) {
        printf("usage: lanapply check | stp on|off | loop\n");
        return 2;
    }
    for (i = 0; deps[i]; i++)       /* libmib does not name what it needs, see wlanapply.c */
        dlopen(deps[i], RTLD_LAZY | RTLD_GLOBAL);
    h = dlopen("libmib.so", RTLD_LAZY | RTLD_GLOBAL);
    if (!h)
        h = dlopen("/lib/libmib.so", RTLD_LAZY | RTLD_GLOBAL);
    for (i = 0; i < 3; i++)
        f[i] = h ? dlsym(h, names[i]) : 0;

    if (!strcmp(argv[1], "check")) {
        for (i = 0; i < 3; i++)
            printf("%s: %s\n", names[i], f[i] ? "found" : "no");
        return h ? 0 : 3;
    }
    if (!strcmp(argv[1], "stp") && argc > 2) {
        on = !strcmp(argv[2], "on");
        if (!on && strcmp(argv[2], "off"))
            return 2;
        if (!f[0] || !f[1])
            return 3;
        ((int (*)(void))f[1])();
        return on && ((int (*)(void))f[0])() != 0 ? 8 : 0;
    }
    if (!strcmp(argv[1], "loop")) {
        if (!f[2])
            return 3;
        ((void (*)(void))f[2])();
        return 0;
    }
    return 2;
}
