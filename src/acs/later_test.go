// lmepisowifi - https://github.com/lmepisowifi/tmwim2-2050-g40
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 The lmepisowifi Project - see AUTHORS

package main

import (
	"strconv"
	"strings"
	"testing"
	"time"
)

func itoa(n int64) string { return strconv.FormatInt(n, 10) }

// What happens later or on the device itself: a firmware that does not arrive, a profile deleted there, a factory reset, a network that restarts.

func TestFirmwareThatFails(t *testing.T) {
	for code, want := range map[string]string{"9010": "failed", "0": "done"} {
		h := newHarness(t)
		s := h.sim("FW"+code, nil)
		_ = s.Session()
		dev := s.DeviceSlug()
		h.waitDiscovered(dev)
		h.mustDo(dev, "download", map[string]any{"url": "http://192.0.2.1/fw.bin", "confirm": true, "connect": true})
		var key string
		for _, x := range h.tasks(dev) {
			if strings.Contains(strings.ToLower(x.Title), "firmware") {
				key = itoa(x.ID)
			}
		}
		s.First("<cwmp:TransferComplete><CommandKey>acs-task-" + key + "</CommandKey><FaultStruct><FaultCode>" + code + "</FaultCode><FaultString>File transfer failure</FaultString></FaultStruct></cwmp:TransferComplete>")
		if err := s.Session(); err != nil {
			t.Fatal(err)
		}
		for _, x := range h.tasks(dev) {
			if itoa(x.ID) == key && x.State != want {
				t.Fatalf("code %s: %s %q", code, x.State, x.Error)
			}
		}
	}
}

func TestProfileDeletedOnTheDevice(t *testing.T) {
	h := newHarness(t)
	s := h.sim("GONE", nil)
	_ = s.Session()
	dev := s.DeviceSlug()
	h.waitDiscovered(dev)
	was := len(h.view(dev, "wan").Instances)
	h.mustDo(dev, "wan/create", map[string]any{"type": "dhcp", "name": "iptv", "connect": true})
	for _, i := range h.view(dev, "wan").Instances {
		if f, _ := h.view(dev, "wan").field(i.Path, "Name"); f.Value == "iptv" {
			s.QuietDel(i.Path)
		}
	}
	h.mustDo(dev, "discover", map[string]any{"connect": true})
	if n := len(h.view(dev, "wan").Instances); n != was {
		t.Fatalf("%d WAN profiles are shown, the device has %d", n, was)
	}
	if n := len(h.view(dev, "wifi").Instances); n == 0 {
		t.Fatal("the WiFis are gone too")
	}
}

func TestFactoryReset(t *testing.T) {
	for _, restarted := range []bool{false, true} {
		h := newHarness(t)
		h.eng.cfg.Provision = true
		s := h.sim("RESET", nil)
		_ = s.Session()
		dev := s.DeviceSlug()
		h.waitDiscovered(dev)
		h.mustDo(dev, "wifi/security", map[string]any{"path": wl1, "mode": "wpa2", "password": "old password", "connect": true})
		h.st.Flush()
		if restarted { // only what is in the flash
			st, err := OpenStore(h.dir)
			if err != nil {
				t.Fatal(err)
			}
			h.st, h.eng.st, h.apiSrv.Config.Handler.(*API).st = st, st, st
		}
		s.QuietReset()
		_ = s.Session()
		h.waitDiscovered(dev)
		_ = s.Session()
		u, _ := s.Get(R098 + "ManagementServer.ConnectionRequestUsername")
		i, _ := s.Get(R098 + "ManagementServer.PeriodicInformInterval")
		if u != "acs" || i != "300" {
			t.Fatalf("server restarted before %v: login %q, reports every %s s", restarted, u, i)
		}
		if f, _ := h.view(dev, "wifi").field(wl1, "PreSharedKey.1.KeyPassphrase"); f.Value == "old password" {
			t.Fatal("the password from before the reset is shown")
		}
	}
}

func TestNetworkRestartsAfterAChange(t *testing.T) {
	h := newHarness(t)
	s := h.sim("DROP", nil)
	_ = s.Session()
	dev := s.DeviceSlug()
	h.waitDiscovered(dev)
	s.Drop(true)
	n := s.Sets
	h.call("POST", "devices/"+dev+"/set", map[string]any{"params": map[string]string{wl1 + "SSID": "New name"}}, nil)
	for i := 0; i < 3; i++ {
		_ = s.Session()
	}
	if x := h.tasks(dev)[0]; x.State != "done" || s.Sets-n != 1 {
		t.Fatalf("%s %q, told %d times", x.State, x.Error, s.Sets-n)
	}
}

func TestOnlyReadingLeft(t *testing.T) {
	set, get, add, boot := Op{Kind: "set"}, Op{Kind: "getprefix"}, Op{Kind: "add"}, Op{Kind: "reboot"}
	for _, c := range []struct {
		ops  []Op
		idx  int
		want bool
	}{{[]Op{set, get}, 1, true}, {[]Op{set, get}, 0, false}, {[]Op{add, set, get}, 2, true}, {[]Op{add, set, get}, 1, false}, {[]Op{get, get}, 1, false}, {[]Op{set, get, boot}, 1, false}} {
		if got := onlyReadingLeft(&Task{Ops: c.ops, Idx: c.idx}); got != c.want {
			t.Fatalf("%v at %d: %v", c.ops, c.idx, got)
		}
	}
}

func TestAgeOfAReportWithoutAClock(t *testing.T) {
	d := &Device{ID: "x", LastInform: 65, seen: time.Now().Add(-10 * time.Second), Params: map[string]*Param{}} // reported in 1970, the clock was set since
	if a := summarize(d).Ago; a < 9 || a > 12 {
		t.Fatalf("%d s", a)
	}
	if a := summarize(&Device{Params: map[string]*Param{}}).Ago; a != -1 {
		t.Fatalf("never: %d", a)
	}
}
