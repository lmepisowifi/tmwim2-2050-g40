// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The lmepisowifi Project
//
// The doomgeneric "platform" of the Doom module: no screen, no keyboard, no sound. The picture goes to standard output, which
// is the answer of www2/cgi-bin/doom.cgi to the browser, and the keys come from a FIFO that the same CGI writes to.
//
// Stream: 'P' + 768 bytes (the palette, RGB), whenever it changes.
//         'F' + 4 bytes length (little endian) + runs of changed pixels: 2 bytes skipped, 2 bytes count, count bytes.
//         'S' + 3 bytes, once a second: pictures drawn in that second, CPU use of the router in percent, the game's part of it
//         (all cores together are 100; 255: not known). It also shows whether the browser is still there.
// Keys:   one line each, "d 173" (down) or "u 173" (up). The number is a Doom key code.
// It ends when the browser is gone (write fails or hangs for 20 s) or after 10 minutes without a key.

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "doomgeneric.h"
#include "i_video.h"

#define W DOOMGENERIC_RESX
#define H DOOMGENERIC_RESY
#define N (W * H)
#define IDLE_MS (10 * 60 * 1000u)
#define FRAME_MS 50u              // at most 20 pictures a second
#define KEYS 64

static int out_fd = -1, key_fd = -1;
static uint8_t shown[N];          // what the browser has
static uint8_t msg[5 + N + N / 2];
static struct { uint8_t down, key; } queue[KEYS];
static unsigned q_in, q_out;
static uint32_t last_frame, last_key;

uint32_t DG_GetTicksMs(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint32_t)(t.tv_sec * 1000u + t.tv_nsec / 1000000u);
}

void DG_SleepMs(uint32_t ms) { usleep(ms * 1000); }
void DG_SetWindowTitle(const char *title) { (void)title; }
void DG_Init(void) { last_key = DG_GetTicksMs(); }

static void send_all(const uint8_t *p, size_t n)
{
    while (n) {
        alarm(20);                // a browser that vanished without closing: SIGALRM ends the game
        ssize_t w = write(out_fd, p, n);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) exit(0);
        p += w;
        n -= (size_t)w;
    }
    alarm(0);
}

static void send_palette(void)
{
    uint8_t p[1 + 768];
    int i;
    p[0] = 'P';
    for (i = 0; i < 256; i++) {
        p[1 + 3 * i] = colors[i].r;
        p[2 + 3 * i] = colors[i].g;
        p[3 + 3 * i] = colors[i].b;
    }
    send_all(p, sizeof p);
}

static size_t put16(uint8_t *p, unsigned v) { p[0] = v & 255; p[1] = v >> 8; return 2; }

// Time of all cores so far and the part of it that was not idle, and the time of this game, all in the same ticks.
static int cpu_times(unsigned long long *all, unsigned long long *busy, unsigned long long *own)
{
    unsigned long long v[8] = {0}, sum = 0;
    unsigned long user, sys;
    char line[512];
    const char *p;
    FILE *f;
    int i, n;

    if (!(f = fopen("/proc/stat", "r"))) return 0;
    n = fscanf(f, "cpu %llu %llu %llu %llu %llu %llu %llu %llu", v, v + 1, v + 2, v + 3, v + 4, v + 5, v + 6, v + 7);
    fclose(f);
    if (n < 4) return 0;
    for (i = 0; i < 8; i++) sum += v[i];
    *all = sum;
    *busy = sum - v[3] - v[4];    // without idle and waiting for the disk

    if (!(f = fopen("/proc/self/stat", "r"))) return 0;
    p = fgets(line, sizeof line, f) ? strrchr(line, ')') : NULL;
    fclose(f);
    if (!p || sscanf(p + 1, " %*c %*d %*d %*d %*d %*d %*u %*u %*u %*u %*u %lu %lu", &user, &sys) != 2) return 0;
    *own = (unsigned long long)user + sys;
    return 1;
}

static uint8_t percent(unsigned long long part, unsigned long long all)
{
    unsigned long long p = (part * 100 + all / 2) / all;
    return p > 100 ? 100 : (uint8_t)p;
}

static void send_stats(uint32_t t)
{
    static unsigned long long all0, busy0, own0;
    static uint32_t since;
    static unsigned pictures;
    static int have;
    unsigned long long all, busy, own;
    uint8_t s[4] = { 'S', 0, 255, 255 };
    unsigned fps;
    int ok;

    if (!since) {                 // the first picture: only remember where the counting starts
        since = t;
        have = cpu_times(&all0, &busy0, &own0);
        return;
    }
    pictures++;
    if (t - since < 1000) return;
    fps = (pictures * 1000u + (t - since) / 2) / (t - since);
    s[1] = fps > 255 ? 255 : (uint8_t)fps;
    ok = cpu_times(&all, &busy, &own);
    if (ok && have && all > all0) {
        s[2] = percent(busy - busy0, all - all0);
        s[3] = percent(own - own0, all - all0);
    }
    if (ok) { all0 = all; busy0 = busy; own0 = own; }
    have = ok;
    since = t;
    pictures = 0;
    send_all(s, sizeof s);
}

void DG_DrawFrame(void)
{
    static int first = 1;
    const uint8_t *now = (const uint8_t *)DG_ScreenBuffer;
    uint32_t t = DG_GetTicksMs();
    size_t len = 0, i = 0, done = 0;

    if (t - last_key > IDLE_MS) exit(0);
    if (!first && t - last_frame < FRAME_MS) return;
    last_frame = t;
    send_stats(t);

    if (first) {
        memset(shown, 0, N);      // the browser starts with a picture of zeros too
        send_palette();
        palette_changed = false;
        first = 0;
    } else if (palette_changed) {
        send_palette();
        palette_changed = false;
    }

    while (i < N) {
        size_t start, end, same;
        while (i < N && now[i] == shown[i]) i++;
        if (i == N) break;
        start = i;
        end = i + 1;
        // a few unchanged pixels cost less than the 4 bytes of a new run
        for (same = 0, i++; i < N && same < 4 && i - start < 65000; i++) {
            if (now[i] == shown[i]) same++;
            else { same = 0; end = i + 1; }
        }
        i = end;
        while (start - done > 65535) {          // a long unchanged stretch: empty runs
            len += put16(msg + 5 + len, 65535);
            len += put16(msg + 5 + len, 0);
            done += 65535;
        }
        len += put16(msg + 5 + len, (unsigned)(start - done));
        len += put16(msg + 5 + len, (unsigned)(end - start));
        memcpy(msg + 5 + len, now + start, end - start);
        memcpy(shown + start, now + start, end - start);
        len += end - start;
        done = end;
    }

    if (!len) return;             // nothing new
    msg[0] = 'F';
    put16(msg + 1, len & 0xffff);
    put16(msg + 3, (unsigned)(len >> 16));
    send_all(msg, 5 + len);
}

static void read_keys(void)
{
    static char line[16];
    static unsigned have;
    char buf[128];
    ssize_t n, i;

    if (key_fd < 0) return;
    while ((n = read(key_fd, buf, sizeof buf)) > 0) {
        for (i = 0; i < n; i++) {
            if (buf[i] != '\n') {
                if (have < sizeof line - 1) line[have++] = buf[i];
                continue;
            }
            line[have] = 0;
            have = 0;
            if ((line[0] == 'd' || line[0] == 'u') && line[1] == ' ') {
                int k = atoi(line + 2);
                if (k > 0 && k < 256 && q_in - q_out < KEYS) {
                    queue[q_in % KEYS].down = line[0] == 'd';
                    queue[q_in % KEYS].key = (uint8_t)k;
                    q_in++;
                    last_key = DG_GetTicksMs();
                }
            }
        }
    }
}

int DG_GetKey(int *pressed, unsigned char *key)
{
    static uint8_t held[256];     // a key that went down in this look goes up in a later one, or a short tap is never seen
    static uint32_t since[256];

    read_keys();
    if (q_out == q_in) return 0;
    uint8_t down = queue[q_out % KEYS].down, k = queue[q_out % KEYS].key;
    if (!down && held[k] && DG_GetTicksMs() - since[k] < 60) return 0;
    held[k] = down;
    since[k] = DG_GetTicksMs();
    *pressed = down;
    *key = k;
    q_out++;
    return 1;
}

int main(int argc, char **argv)
{
    const char *fifo = getenv("DOOM_KEYS");

    signal(SIGPIPE, SIG_DFL);     // httpd ignores it, and a child inherits that
    signal(SIGALRM, SIG_DFL);
    out_fd = dup(1);              // the game prints messages: they must not end up in the picture
    if (out_fd < 0 || dup2(2, 1) < 0) return 1;
    if (fifo) key_fd = open(fifo, O_RDWR | O_NONBLOCK);   // read and write: no end of file between two writers

    doomgeneric_Create(argc, argv);
    for (;;) doomgeneric_Tick();
}
