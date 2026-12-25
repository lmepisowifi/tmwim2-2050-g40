# Tests

GitHub runs these before each release. When one fails, there is no release, and no router gets anything.

| Folder | What it checks |
|---|---|
| `static/` | Scripts and pages can be read, nothing uses a command that a router lacks, no passwords in the repository |
| `hotspot/` | Coins, time, data, vouchers, pause, expiry, income |
| `updates/` | A router with the release before gets the new one and keeps its settings, channels, rollback, `release.sh` |
| `admin/` | Login, the regular user, WiFi, LAN, WAN, reboot schedule |
| `pages/` | The admin pages in Chrome |

## A release did not come out

1. GitHub > **Actions** > the red run > the red group. The name of the test and the lines with **FAIL** say what is wrong.
2. Repair it and run `./release.sh "message"` again. It makes the next version number. The missing number does not matter.
3. Only in an emergency, for example when GitHub itself has a problem: `./release.sh --skip-checks "message"`. Then nothing is tested. It still goes to Dev only.

Two things to avoid:

- **Do not press "Re-run" on an older release.** It would put its old packages and version numbers in place again. The newer releases refuse that, the ones made before this rule do not.
- **Wait until Actions is empty** before the next `./release.sh` or `./release.sh promote`. GitHub keeps only one waiting job and drops the one before it.

## On your own computer

Linux with root, git, gcc, make, python3 and node. For `pages/` and `admin/` also Go 1.24, Chrome and `pip install playwright`.

    sudo tests/run.sh                                  # everything
    sudo tests/run.sh hotspot                          # one group
    sudo tests/run.sh hotspot/coins.test.sh            # one test

The first run builds the routers' two shells from the public busybox source (about 2 minutes).

## Adding a test

A file `GROUP/name.test.sh` or `GROUP/name.test.py`. `lib/env.sh` gives a script an empty router of its own, `lib/page.py` opens an admin page with a stand-in router. The first lines of both files say how. A line `# timeout: 300` at the top allows more than 180 seconds.

These tests cannot check real hardware: WiFi, fiber, the coin slot, the lights. Test a coin on a spare before `./release.sh promote stable`.

This folder is the same in both repositories and is not sent to the routers.
